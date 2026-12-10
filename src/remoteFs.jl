# remoteFs.jl — thin remote filesystem agent and JSON client.
#
# The agent speaks the same tree/read/write/watch shapes as the local workspace
# layer. It is launched inside Flooty on the remote (or locally in tests); the
# client is what the workspace provider consumes.

const REMOTE_FS_AGENT_PORT = Ref(0)

function _remoteFsUnder(root::AbstractString, path::AbstractString)::Bool
    clean = String(path)
    root = String(root)
    return clean == root || startswith(clean, root * "/")
end

function _remoteFsSend(ws, lk::ReentrantLock, obj::AbstractDict)
    lock(lk) do
        HTTP.WebSockets.send(ws, JSON.json(obj))
    end
    return nothing
end


function _remoteFsSnapshot(root::AbstractString, max_depth::Integer)
    out = Dict{String,Float64}()
    function walk(node, parent)
        for child in get(node, "children", Any[])
            name = String(get(child, "name", ""))
            full = joinpath(parent, name)
            if String(get(child, "type", "")) == "folder"
                get(child, "mtime", nothing) === nothing || (out[full] = Float64(child["mtime"]))
                walk(child, full)
            elseif haskey(child, "mtime")
                out[full] = Float64(child["mtime"])
            end
        end
    end
    tree = FlootyFileSystem.read_directory_tree(String(root); max_depth = Int(max_depth),
                                                current_path = String(root))
    walk(tree, String(root))
    return out
end

function _remoteFsWatchLoop(ws, sendlock, watch_id, root::AbstractString, max_depth::Integer)
    current = _remoteFsSnapshot(root, max_depth)
    while true
        sleep(0.5)
        next = try
            _remoteFsSnapshot(root, max_depth)
        catch
            continue
        end
        for (path, mtime) in next
            if !haskey(current, path)
                _remoteFsSend(ws, sendlock, Dict("op" => "event", "watch_id" => watch_id,
                    "kind" => "added", "path" => path, "root" => String(root)))
            elseif current[path] != mtime
                _remoteFsSend(ws, sendlock, Dict("op" => "event", "watch_id" => watch_id,
                    "kind" => "modified", "path" => path, "root" => String(root)))
            end
        end
        for path in keys(current)
            haskey(next, path) || _remoteFsSend(ws, sendlock, Dict("op" => "event",
                "watch_id" => watch_id, "kind" => "deleted", "path" => path,
                "root" => String(root)))
        end
        current = next
    end
end

function _remoteFsHandle(ws, root::AbstractString)
    sendlock = ReentrantLock()
    watches = Dict{String,Any}()
    try
        for msg in ws
            req = try
                JSON.parse(msg isa String ? msg : String(msg))
            catch err
                _remoteFsSend(ws, sendlock, Dict("ok" => false, "error" => sprint(showerror, err)))
                continue
            end
            op = String(get(req, "op", ""))
            try
                if op == "ping"
                    _remoteFsSend(ws, sendlock, Dict("ok" => true, "result" => "pong"))
                elseif op == "list"
                    path = String(get(req, "path", root))
                    _remoteFsUnder(root, path) || error("path is outside the remote root")
                    isdir(path) || error("not a directory: $path")
                    max_depth = max(1, Int(get(req, "max_depth", 1)))
                    tree = FlootyFileSystem.read_directory_tree(path; max_depth = max_depth,
                                                               current_path = path)
                    _remoteFsSend(ws, sendlock, Dict("ok" => true, "result" => tree))
                elseif op == "read"
                    path = String(get(req, "path", ""))
                    _remoteFsUnder(root, path) || error("path is outside the remote root")
                    isfile(path) || error("not a file: $path")
                    max_bytes = Int(get(req, "max_bytes", 2_000_000))
                    size = filesize(path)
                    size > max_bytes && error("file too large: $size bytes")
                    _remoteFsSend(ws, sendlock, Dict("ok" => true, "result" => Dict(
                        "size" => size, "content_b64" => Base64.base64encode(read(path)))))
                elseif op == "write"
                    path = String(get(req, "path", ""))
                    _remoteFsUnder(root, path) || error("path is outside the remote root")
                    content = Base64.base64decode(String(get(req, "content_b64", "")))
                    mkpath(dirname(path))
                    write(path, content)
                    _remoteFsSend(ws, sendlock, Dict("ok" => true,
                        "result" => Dict("path" => path, "size" => length(content))))
                elseif op == "watch"
                    path = String(get(req, "path", root))
                    _remoteFsUnder(root, path) || error("path is outside the remote root")
                    isdir(path) || error("not a directory: $path")
                    max_depth = Int(get(req, "max_depth", 4))
                    watch_id = string(uuid4())
                    watch_root = abspath(path)
                    watches[watch_id] = @task _remoteFsWatchLoop(ws, sendlock, watch_id,
                                                                 watch_root, max_depth)
                    schedule(watches[watch_id])
                    _remoteFsSend(ws, sendlock, Dict("ok" => true,
                        "result" => Dict("watch_id" => watch_id)))
                else
                    _remoteFsSend(ws, sendlock, Dict("ok" => false,
                        "error" => "unknown op: $op"))
                end
            catch err
                _remoteFsSend(ws, sendlock, Dict("ok" => false, "error" => sprint(showerror, err)))
            end
        end
    finally
        for task in values(watches)
            try; schedule(task, InterruptException(); error = true); catch; end
        end
    end
    return nothing
end

"""
Start the remote filesystem agent. Returns `(server, port)`. The default port 0
asks the OS for a free port; the caller forwards or reads `port`.
"""
function run_remote_fs_agent(host::AbstractString = "127.0.0.1", port::Integer = 0;
                             root::AbstractString = pwd())
    cleanRoot = abspath(String(root))
    server = HTTP.WebSockets.listen!(String(host), Int(port)) do ws
        _remoteFsHandle(ws, cleanRoot)
    end
    bound = Int(Sockets.getsockname(server.listener.server)[2])
    REMOTE_FS_AGENT_PORT[] = bound
    return (server, bound)
end

# ---- client -----------------------------------------------------------------

mutable struct RemoteFileSystem
    host::String
    port::Int
    ws::HTTP.WebSockets.WebSocket
    lock::ReentrantLock
    responses::Channel{Dict{String,Any}}
    watch_callbacks::Dict{String,Function}
    reader::Task
    open::Bool
end

function _remoteFsReadLoop!(fs::RemoteFileSystem)
    while fs.open
        msg = try
            HTTP.WebSockets.receive(fs.ws)
        catch
            break
        end
        obj = try
            JSON.parse(msg isa String ? msg : String(msg))
        catch
            continue
        end
        if String(get(obj, "op", "")) == "event"
            id = String(get(obj, "watch_id", ""))
            cb = get(fs.watch_callbacks, id, nothing)
            if cb !== nothing
                try
                    Base.invokelatest(cb, obj)
                catch err
                    @error "remote fs watch callback failed" exception = err
                end
            end
        else
            put!(fs.responses, obj)
        end
    end
    return nothing
end

function connectRemoteFileSystem(host::AbstractString, port::Integer)
    ready = Channel{RemoteFileSystem}(1)
    opener = @async HTTP.WebSockets.open("ws://$(String(host)):$(Int(port))/") do ws
        responses = Channel{Dict{String,Any}}(Inf)
        fs = RemoteFileSystem(String(host), Int(port), ws, ReentrantLock(), responses,
                              Dict{String,Function}(), Task(() -> nothing), true)
        fs.reader = @async _remoteFsReadLoop!(fs)
        put!(ready, fs)
        while fs.open
            sleep(0.05)
        end
    end
    return take!(ready)
end

connectRemoteFileSystem(port::Integer) = connectRemoteFileSystem("127.0.0.1", port)

function remoteFsRequest(fs::RemoteFileSystem, op::AbstractString,
                         payload::AbstractDict = Dict{String,Any}(); timeout::Real = 10.0)
    fs.open || error("remote filesystem is closed")
    obj = merge(Dict("op" => String(op)), payload)
    lock(fs.lock) do
        HTTP.WebSockets.send(fs.ws, JSON.json(obj))
    end
    timedwait(() -> isready(fs.responses), Float64(timeout); pollint = 0.01)
    isready(fs.responses) || error("remote fs request timed out: $op")
    return take!(fs.responses)
end

function closeRemoteFileSystem(fs::RemoteFileSystem)
    fs.open = false
    try; wait(fs.reader); catch; end
    try; close(fs.responses); catch; end
    return nothing
end

remoteFsPing(fs::RemoteFileSystem) = remoteFsRequest(fs, "ping")

"List a remote directory as the same JSON tree as the local workspace.
Defaults to one level; deeper levels are fetched on demand."
remoteFsList(fs::RemoteFileSystem, path::AbstractString; max_depth::Integer = 1) =
    remoteFsRequest(fs, "list", Dict("path" => String(path), "max_depth" => Int(max_depth)))

"Read a remote file; returns `(ok, content_or_error)`."
function remoteFsRead(fs::RemoteFileSystem, path::AbstractString; max_bytes::Integer = 2_000_000)
    resp = remoteFsRequest(fs, "read", Dict("path" => String(path),
                                            "max_bytes" => Int(max_bytes)))
    ok = Bool(get(resp, "ok", false))
    ok || return (false, String(get(resp, "error", "remote read failed")))
    result = get(resp, "result", Dict())
    return (true, Base64.base64decode(String(get(result, "content_b64", ""))))
end

"Write a remote file; returns `(ok, info_or_error)`."
function remoteFsWrite(fs::RemoteFileSystem, path::AbstractString, content::AbstractString)
    resp = remoteFsRequest(fs, "write", Dict("path" => String(path),
        "content_b64" => Base64.base64encode(Vector{UInt8}(codeunits(String(content))))))
    ok = Bool(get(resp, "ok", false))
    ok || return (false, String(get(resp, "error", "remote write failed")))
    return (true, get(resp, "result", Dict()))
end

function remoteFsWatch(fs::RemoteFileSystem, path::AbstractString, callback::Function;
                       max_depth::Integer = 4)
    resp = remoteFsRequest(fs, "watch", Dict("path" => String(path),
                                             "max_depth" => Int(max_depth)))
    Bool(get(resp, "ok", false)) || error(String(get(resp, "error", "remote watch failed")))
    id = String(get(get(resp, "result", Dict()), "watch_id", ""))
    isempty(id) || (fs.watch_callbacks[id] = callback)
    return id
end
"""
Run the agent from the command line:
`julia --project=. -e 'using Flooty; Flooty.run_remote_fs_agent_cli()' -- --host 127.0.0.1 --port 0 --root /home/user`
"""
function run_remote_fs_agent_cli(args::Vector{String} = ARGS)
    host = "127.0.0.1"
    port = 0
    root = pwd()
    i = 1
    while i <= length(args)
        arg = args[i]
        if arg == "--host" && i + 1 <= length(args)
            host = args[i + 1]; i += 2
        elseif arg == "--port" && i + 1 <= length(args)
            port = parse(Int, args[i + 1]); i += 2
        elseif arg == "--root" && i + 1 <= length(args)
            root = args[i + 1]; i += 2
        else
            i += 1
        end
    end
    server, bound = run_remote_fs_agent(host, port; root = root)
    println("REMOTE_FS_AGENT_PORT ", bound)
    flush(stdout)
    while true
        sleep(3600)
    end
end
