# workspaceRemote.jl — direct-SSH remote workspace fallback.
#
# This is the provider behind FLOOTY_REMOTE=1: enough to list/read/write a
# remote folder without a remote install. The stronger in-Flooty remote agent
# can replace it later without changing the provider interface.

_sh_quote(s::AbstractString) = "'" * replace(String(s), "'" => "'\\''") * "'"

const REMOTE_FS_CLIENTS = Dict{String,RemoteFileSystem}()
const REMOTE_FS_CLIENTS_LOCK = ReentrantLock()

const REMOTE_LIST_CACHE = Dict{String,Tuple{Float64,Bool,Vector{Any}}}()
const REMOTE_LIST_LOCK = ReentrantLock()
const REMOTE_LIST_TTL_S = 5.0

function _remoteFsClient(provider::RemoteSSHWorkspaceProvider)
    return lock(REMOTE_FS_CLIENTS_LOCK) do
        fs = get(REMOTE_FS_CLIENTS, provider.remote, nothing)
        if fs === nothing || !fs.open
            provider.port > 0 || error("remote fs agent port is not set")
            fs = connectRemoteFileSystem("127.0.0.1", provider.port)
            REMOTE_FS_CLIENTS[provider.remote] = fs
        end
        return fs
    end
end

function _remoteFsEntries(node)
    out = NamedTuple[]
    function walk(n, parent)
        for child in get(n, "children", Any[])
            name = String(get(child, "name", ""))
            full = joinpath(parent, name)
            dir = String(get(child, "type", "")) == "folder"
            push!(out, (path = full, dir = dir))
            dir && walk(child, full)
        end
    end
    walk(node, String(get(node, "path", "")))
    return out
end

function _ssh(provider::RemoteSSHWorkspaceProvider, args::AbstractVector{<:AbstractString})
    remote = join(String.(args), " ")
    return read(`ssh -o BatchMode=yes -o ConnectTimeout=6 -o StrictHostKeyChecking=accept-new $(provider.remote) -- $remote`, String)
end

function _ssh_write(provider::RemoteSSHWorkspaceProvider,
                    args::AbstractVector{<:AbstractString}, input::AbstractString)
    remote = join(String.(args), " ")
    p = open(`ssh -o BatchMode=yes -o ConnectTimeout=6 -o StrictHostKeyChecking=accept-new $(provider.remote) -- $remote`, "w")
    try
        write(p, String(input))
    finally
        close(p)
    end
    return nothing
end

_remote_under(root::AbstractString, path::AbstractString)::Bool =
    path == root || startswith(path, String(root) * "/")

_remote_skip(name::AbstractString)::Bool =
    name in (".git", "node_modules", "__pycache__", ".cache", "target", "build", "dist") ||
    startswith(name, ".")

function _remote_list_one(provider::RemoteSSHWorkspaceProvider, root::AbstractString,
                          kind::AbstractString; maxDepth::Integer, limit::Integer)
    out = try
        _ssh(provider, ["find", _sh_quote(root), "-maxdepth", string(Int(maxDepth)),
                        "-type", kind, "-print"])
    catch err
        @debug "remote workspace find failed" root kind exception = err
        return String[]
    end
    paths = String[]
    for line in split(out, '\n')
        path = strip(line)
        isempty(path) && continue
        path == String(root) && continue
        _remote_skip(basename(path)) && continue
        push!(paths, path)
        length(paths) >= limit && break
    end
    return paths
end

"""
List a remote folder as `(path, dir)` entries. The direct-SSH fallback does not
stat every child; the provider can be swapped for the agent later.
"""
function remoteWorkspaceList(provider::RemoteSSHWorkspaceProvider, root::AbstractString;
                             maxDepth::Integer = 1, limit::Integer = 500,
                             path::AbstractString = "")
    listPath = isempty(String(path)) ? String(root) : String(path)
    cacheKey = string(provider.remote, "|", root, "|", listPath, "|", Int(maxDepth), "|", Int(limit))
    cached = lock(REMOTE_LIST_LOCK) do
        get(REMOTE_LIST_CACHE, cacheKey, nothing)
    end
    if cached !== nothing
        ts, ok, entries = cached
        (time() - ts) <= REMOTE_LIST_TTL_S && return (ok, entries)
    end
    if provider.port > 0
        resp = remoteFsList(_remoteFsClient(provider), listPath; max_depth = maxDepth)
        resp["ok"] || return (false, NamedTuple[])
        entries = _remoteFsEntries(resp["result"])
        lock(REMOTE_LIST_LOCK) do
            REMOTE_LIST_CACHE[cacheKey] = (time(), true, entries)
        end
        return (true, entries)
    end
    clean = strip(String(root))
    isempty(clean) && return (false, NamedTuple[])
    dirs = _remote_list_one(provider, listPath, "d"; maxDepth = maxDepth, limit = limit)
    files = _remote_list_one(provider, listPath, "f"; maxDepth = maxDepth, limit = limit)
    entries = NamedTuple[(path = p, dir = true) for p in dirs]
    append!(entries, [(path = p, dir = false) for p in files])
    sort!(entries; by = e -> e.path)
    lock(REMOTE_LIST_LOCK) do
        REMOTE_LIST_CACHE[cacheKey] = (time(), true, entries)
    end
    return (true, entries)
end

function _remote_tree_children(provider::RemoteSSHWorkspaceProvider, root::AbstractString,
                               parent::AbstractString, by_parent::Dict{String,Vector{String}},
                               is_dir::Dict{String,Bool}, depth::Integer,
                               maxDepth::Integer, budget::Base.RefValue{Int})
    out = NamedTuple[]
    budget[] <= 0 && return out
    for path in get(by_parent, parent, String[])
        budget[] <= 0 && break
        rel = relpath(path, root)
        entry = (name = basename(path), path = path, relative = replace(rel, '\\' => '/'),
                 type = is_dir[path] ? "directory" : "file", children = NamedTuple[])
        if is_dir[path] && depth < maxDepth
            entry = merge(entry, (; children = _remote_tree_children(provider, root, path,
                by_parent, is_dir, depth + 1, maxDepth, budget)))
        end
        push!(out, entry)
        budget[] -= 1
    end
    return out
end

"""
Nested tree for a remote folder, in the same shape as the local workspace tree.
"""
function remoteWorkspaceTree(provider::RemoteSSHWorkspaceProvider, root::AbstractString;
                             maxDepth::Integer = 1, maxEntries::Integer = 400,
                             path::AbstractString = "")
    if provider.port > 0
        resp = remoteFsList(_remoteFsClient(provider),
                            isempty(String(path)) ? String(root) : String(path);
                            max_depth = maxDepth)
        resp["ok"] || return (children = NamedTuple[], truncated = true)
        return (children = get(resp["result"], "children", NamedTuple[]), truncated = false)
    end
    ok, entries = remoteWorkspaceList(provider, root; maxDepth = maxDepth,
                                      limit = maxEntries, path = path)
    ok || return (children = NamedTuple[], truncated = true)
    by_parent = Dict{String,Vector{String}}()
    is_dir = Dict{String,Bool}()
    for entry in entries
        is_dir[entry.path] = entry.dir
        parent = dirname(entry.path)
        push!(get!(Vector{String}, by_parent, parent), entry.path)
    end
    budget = Ref(Int(maxEntries))
    children = _remote_tree_children(provider, String(root), String(root),
                                     by_parent, is_dir, 1, Int(maxDepth), budget)
    return (children = children, truncated = budget[] <= 0)
end

function remoteWorkspaceGitRoot(provider::RemoteSSHWorkspaceProvider, root::AbstractString)
    out = try
        _ssh(provider, ["git", "-C", _sh_quote(root), "rev-parse", "--show-toplevel"])
    catch
        return nothing
    end
    path = strip(out)
    return isempty(path) ? nothing : path
end

function remoteWorkspaceGitStatus(provider::RemoteSSHWorkspaceProvider, root::AbstractString)
    raw = try
        _ssh(provider, ["git", "-C", _sh_quote(root), "status", "--porcelain=v1", "--branch"])
    catch err
        return (false, NamedTuple[], sprint(showerror, err))
    end
    branch = ""
    changed = NamedTuple[]
    for line in split(raw, '\n')
        startswith(line, "## ") && (branch = strip(line[4:end]); continue)
        length(line) < 4 && continue
        startswith(line, "## ") && continue
        status = line[1:2]
        path = strip(line[4:end])
        if occursin(" -> ", path)
            path = strip(last(split(path, " -> ")))
        end
        staged = status[1] != ' ' && status != "??" && status[1] != "?"
        unstaged = status[2] != ' ' && status != "??"
        untracked = status == "??"
        push!(changed, (status = String(status), path = path, staged = Bool(staged),
                        unstaged = Bool(unstaged), untracked = Bool(untracked)))
    end
    payload = (branch = branch, changed = length(changed),
               staged = count(c -> c.staged, changed),
               unstaged = count(c -> c.unstaged, changed),
               untracked = count(c -> c.untracked, changed),
               files = changed, error = "")
    return (true, payload, "")
end

"Read a remote file through the direct-SSH fallback."
function remoteWorkspaceRead(provider::RemoteSSHWorkspaceProvider, root::AbstractString,
                             path::AbstractString; maxBytes::Integer = 2_000_000)
    if provider.port > 0
        ok, content = remoteFsRead(_remoteFsClient(provider), path; max_bytes = maxBytes)
        return ok ? (true, String(content)) : (false, String(content))
    end
    clean = strip(String(path))
    # Callers pass folder-RELATIVE paths; normalize under root before the
    # containment check (raw relative paths always failed it).
    target = abspath(isabspath(clean) ? clean : joinpath(String(root), clean))
    _remote_under(String(root), target) || return (false, "path is outside the remote folder")
    sizeOut = try
        _ssh(provider, ["sh", "-c", _sh_quote("wc -c < \"\$1\""), "sh", target])
    catch err
        return (false, sprint(showerror, err))
    end
    size = try parse(Int, strip(sizeOut)) catch; -1 end
    size >= 0 && size > maxBytes && return (false, "file too large: $size bytes")
    data = try
        _ssh(provider, ["sh", "-c", _sh_quote("head -c $(Int(maxBytes) + 1) -- \"\$1\""), "sh", target])
    catch err
        return (false, sprint(showerror, err))
    end
    length(data) > maxBytes && return (false, "file too large")
    return (true, data)
end

"Write a remote file through the direct-SSH fallback."
function remoteWorkspaceWrite(provider::RemoteSSHWorkspaceProvider, root::AbstractString,
                              path::AbstractString, content::AbstractString)
    if provider.port > 0
        ok, info = remoteFsWrite(_remoteFsClient(provider), path, content)
        return ok ? (true, relpath(String(path), String(root))) : (false, String(info))
    end
    clean = strip(String(path))
    target = abspath(isabspath(clean) ? clean : joinpath(String(root), clean))
    _remote_under(String(root), target) || return (false, "path is outside the remote folder")
    try
        _ssh(provider, ["mkdir", "-p", "--", _sh_quote(dirname(target))])
        _ssh_write(provider, ["sh", "-c", _sh_quote("cat > \"\$1\""), "sh", target], content)
    catch err
        return (false, sprint(showerror, err))
    end
    return (true, relpath(target, String(root)))
end