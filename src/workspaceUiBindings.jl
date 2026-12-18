function _workspace_ui_args(args)
    raw = args isa Tuple ? (isempty(args) ? "" : args[1]) : args
    raw isa AbstractString || return Dict{String,Any}()
    s = String(raw)
    isempty(s) && return Dict{String,Any}()
    obj = try
        JSON.parse(s)
    catch
        return Dict{String,Any}()
    end
    return obj isa JSON.Object ? obj : Dict{String,Any}()
end

_workspace_ui_str(obj, key, default = "") = begin
    v = get(obj, key, nothing)
    v isa AbstractString ? String(v) : String(default)
end

_workspace_ui_bool(obj, key, default = false) = begin
    v = get(obj, key, nothing)
    v isa Bool ? v : Bool(default)
end

StructUtils.@defaults mutable struct UiResult
    success::Bool = true
    error::String = ""
end

_workspace_ui_ok() = "{\"success\":true}"
_workspace_ui_error(message) = JSON.json(Dict("success" => false, "error" => String(message)))

"""
    _web_bind_async!(bridge, name, f)

Register a JS binding whose work runs on a worker thread. The JS promise is
resolved from that worker via `web_eval!` (which dispatches to the UI/main
thread), so slow filesystem/SSH calls never block the UI thread. `f` receives
the same `Tuple(args)` as a normal binding and returns a JSON string.
"""
function _web_bind_async!(bridge, name::AbstractString, f::Function)
    try
        FlootyAbstract.web_bind_raw!(bridge, String(name)) do seq, args
            Threads.@spawn begin
                # Never run binding work (filesystem/SSH/remote bridge waits)
                # on Julia's main/UI thread, even if the scheduler lands the
                # spawned task there.
                while Threads.threadid() == 1
                    sleep(0.001)
                end
                local s::String
                local ok = true
                try
                    s = JSON.json(f(Tuple(args)))
                catch err
                    @debug "async workspace binding failed" binding = String(name) exception = err
                    ok = false
                    s = JSON.json(sprint(showerror, err))
                end
                verb = ok ? "resolve" : "reject"
                FlootyAbstract.web_eval!(bridge,
                    "window._rpc[$seq] && (window._rpc[$seq].$(verb)($s); delete window._rpc[$seq]);")
            end
            return nothing
        end
    catch err
        # Bridges without a raw binding fall back to the sync path.
        @debug "raw binding unavailable; using sync fallback" binding = String(name) exception = err
        FlootyAbstract.web_bind!(bridge, String(name), f)
    end
    return bridge
end

function register_workspace_ui_bindings!(bridge)
    _web_bind_async!(bridge, "workspaceState", function (args)
        payload = _workspace_ui_args(args)
        tid = _workspace_ui_str(payload, :terminal_id, _workspace_ui_str(payload, "terminal_id"))
        ts = sessionForId(tid)
        detected = false
        if ts isa TerminalSession && ts.repl !== nothing && isempty(strip(ts.remote))
            detected = try detectRemoteTerminal!(ts.repl) catch err; @debug "workspace ssh detection failed" exception = err; false end
        end
        detected && ensureRemoteWorkspaceBridge!(tid, String(ts.remote))
        remote = preferLocalWorkspaceRoot(tid) ? nothing : remoteWorkspaceCall(tid, "workspaceState", payload)
        remote !== nothing && return JSON.json(remote)
        JSON.json(workspaceUIState(tid))
    end)

    _web_bind_async!(bridge, "workspaceAddFolder", function (args)
        payload = _workspace_ui_args(args)
        tid = _workspace_ui_str(payload, :terminal_id, _workspace_ui_str(payload, "terminal_id"))
        path = _workspace_ui_str(payload, :path, _workspace_ui_str(payload, "path"))
        name = _workspace_ui_str(payload, :name, _workspace_ui_str(payload, "name"))
        remote = preferLocalWorkspaceRoot(tid) ? nothing : remoteWorkspaceCall(tid, "workspaceAddFolder", payload)
        remote !== nothing && return JSON.json(remote)
        JSON.json(workspaceUIAdd(tid, path, name))
    end)

    _web_bind_async!(bridge, "workspaceAddPath", function (args)
        payload = _workspace_ui_args(args)
        tid = _workspace_ui_str(payload, :terminal_id, _workspace_ui_str(payload, "terminal_id"))
        path = _workspace_ui_str(payload, :path, _workspace_ui_str(payload, "path"))
        name = _workspace_ui_str(payload, :name, _workspace_ui_str(payload, "name"))
        JSON.json(workspaceAddRemotePathUI(tid, path, name))
    end)

    _web_bind_async!(bridge, "workspaceSshProbe", function (args)
        payload = _workspace_ui_args(args)
        tid = _workspace_ui_str(payload, :terminal_id, _workspace_ui_str(payload, "terminal_id"))
        ts = sessionForId(tid)
        entry = FlootyPTYLayer.getEntry(tid)
        JSON.json(Dict("remote" => (ts isa TerminalSession ? String(ts.remote) : ""),
                       "buffers" => Dict(String(k) => String(v) for (k, v) in SSH_INPUT_BUFFERS),
                       "hooks" => length(FlootyPTYLayer.SESSION_INPUT_HOOKS),
                       "entryId" => (entry === nothing ? "" : String(entry.id))))
    end)

    _web_bind_async!(bridge, "workspaceAddRemoteDevice", function (args)
        payload = _workspace_ui_args(args)
        tid = _workspace_ui_str(payload, :terminal_id, _workspace_ui_str(payload, "terminal_id"))
        remote = _workspace_ui_str(payload, :remote, _workspace_ui_str(payload, "remote"))
        path = _workspace_ui_str(payload, :path, _workspace_ui_str(payload, "path"))
        name = _workspace_ui_str(payload, :name, _workspace_ui_str(payload, "name"))
        JSON.json(workspaceAddRemoteDeviceUI(tid, remote, path, name))
    end)

    _web_bind_async!(bridge, "workspaceRemoveFolder", function (args)
        payload = _workspace_ui_args(args)
        tid = _workspace_ui_str(payload, :terminal_id, _workspace_ui_str(payload, "terminal_id"))
        folder = _workspace_ui_str(payload, :folder_id, _workspace_ui_str(payload, "folder_id"))
        # Provider-agnostic: operates on the local workspace folder set (the UI's
        # source of truth); remote folders are removed/pinned by id like any other.
        JSON.json(workspaceUIRemove(tid, folder))
    end)

    _web_bind_async!(bridge, "workspaceTogglePermission", function (args)
        payload = _workspace_ui_args(args)
        tid = _workspace_ui_str(payload, :terminal_id, _workspace_ui_str(payload, "terminal_id"))
        folder = _workspace_ui_str(payload, :folder_id, _workspace_ui_str(payload, "folder_id"))
        permission = _workspace_ui_str(payload, :permission, _workspace_ui_str(payload, "permission"))
        JSON.json(workspaceUIToggle(tid, folder, permission))
    end)

    _web_bind_async!(bridge, "workspacePinRoot", function (args)
        payload = _workspace_ui_args(args)
        tid = _workspace_ui_str(payload, :terminal_id, _workspace_ui_str(payload, "terminal_id"))
        folder = _workspace_ui_str(payload, :folder_id, _workspace_ui_str(payload, "folder_id"))
        pinned = _workspace_ui_bool(payload, :pinned, _workspace_ui_bool(payload, "pinned"))
        remote = preferLocalWorkspaceRoot(tid) ? nothing : remoteWorkspaceCall(tid, "workspacePinRoot", payload)
        remote !== nothing && return JSON.json(remote)
        JSON.json(workspacePinRootForUI(tid, folder, pinned))
    end)

    _web_bind_async!(bridge, "workspaceFiles", function (args)
        payload = _workspace_ui_args(args)
        tid = _workspace_ui_str(payload, :terminal_id, _workspace_ui_str(payload, "terminal_id"))
        folder = _workspace_ui_str(payload, :folder_id, _workspace_ui_str(payload, "folder_id"))
        remote = preferLocalWorkspaceRoot(tid) ? nothing : remoteWorkspaceCall(tid, "workspaceFiles", payload)
        remote !== nothing && return JSON.json(remote)
        JSON.json(workspaceFilesUIView(tid, folder))
    end)

    _web_bind_async!(bridge, "workspaceSearchFiles", function (args)
        payload = _workspace_ui_args(args)
        tid = _workspace_ui_str(payload, :terminal_id, _workspace_ui_str(payload, "terminal_id"))
        query = _workspace_ui_str(payload, :query, _workspace_ui_str(payload, "query"))
        remote = preferLocalWorkspaceRoot(tid) ? nothing : remoteWorkspaceCall(tid, "workspaceSearchFiles", payload)
        remote !== nothing && return JSON.json(remote)
        JSON.json(workspaceSearchFilesUI(tid, query))
    end)

    _web_bind_async!(bridge, "workspaceReadFile", function (args)
        payload = _workspace_ui_args(args)
        tid = _workspace_ui_str(payload, :terminal_id, _workspace_ui_str(payload, "terminal_id"))
        folder = _workspace_ui_str(payload, :folder_id, _workspace_ui_str(payload, "folder_id"))
        path = _workspace_ui_str(payload, :path, _workspace_ui_str(payload, "path"))
        remote = remoteWorkspaceCall(tid, "workspaceReadFile", payload)
        remote !== nothing && return JSON.json(remote)
        JSON.json(workspaceReadUIRemote(tid, folder, path))
    end)

    _web_bind_async!(bridge, "workspaceChanges", function (args)
        payload = _workspace_ui_args(args)
        tid = _workspace_ui_str(payload, :terminal_id, _workspace_ui_str(payload, "terminal_id"))
        remote = preferLocalWorkspaceRoot(tid) ? nothing : remoteWorkspaceCall(tid, "workspaceChanges", payload)
        remote !== nothing && return JSON.json(remote)
        JSON.json(workspaceChangeStatus(tid))
    end)

    _web_bind_async!(bridge, "flootyWorkspaceToggle", function (_)
        FlootyAbstract.web_eval!(bridge,
            "(function () { const p = document.getElementById('workspacePanel'); if (p) p.classList.toggle('is-open'); if (p) return p.classList.contains('is-open') ? '1' : '0'; return '0'; })();")
        _workspace_ui_ok()
    end)

    return bridge
end