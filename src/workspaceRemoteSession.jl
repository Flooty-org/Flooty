# workspaceRemoteSession.jl — remote folders as first-class workspace utilities.
#
# A remote folder is a pending WorkspaceFolder plus a RemoteSSHWorkspaceProvider.
# Listing is lazy: the root tree is one level; the page asks for a child path on
# expansion. The agent is optional; with FLOOTY_REMOTE_FS_PORT=0 the provider
# uses the direct-SSH fallback.

remoteWorkspacePort() = try parse(Int, strip(get(ENV, "FLOOTY_REMOTE_FS_PORT", "0"))) catch; 0 end

const REMOTE_HOME_CACHE = Dict{String,Union{Nothing,String}}()
const REMOTE_HOME_LOCK = ReentrantLock()
const SSH_INPUT_BUFFERS = Dict{String,String}()
const SSH_INPUT_TOKENS = Dict{String,Int}()
const REMOTE_TREE_CACHE = Dict{String,Any}()
const REMOTE_TREE_LOCK = ReentrantLock()
const REMOTE_TREE_INFLIGHT = Set{String}()

function _cachedRemoteTree(compute, cacheKey::AbstractString, folders;
                          notify_key::AbstractString = "", notify_folder::AbstractString = "")
    cached = lock(REMOTE_TREE_LOCK) do
        get(REMOTE_TREE_CACHE, String(cacheKey), nothing)
    end
    cached !== nothing && return (success = true, folders = folders, tree = cached, pending = false)
    scheduled = lock(REMOTE_TREE_LOCK) do
        key = String(cacheKey)
        if key in REMOTE_TREE_INFLIGHT
            false
        else
            push!(REMOTE_TREE_INFLIGHT, key)
            true
        end
    end
    if scheduled
        Threads.@spawn begin
            try
                tree = compute()
                lock(REMOTE_TREE_LOCK) do
                    REMOTE_TREE_CACHE[String(cacheKey)] = tree
                    delete!(REMOTE_TREE_INFLIGHT, String(cacheKey))
                end
                if !isempty(String(notify_folder))
                    workspace_file_change!(String(notify_key), String(notify_folder),
                                           "remote-tree", "loaded")
                end
            catch err
                @debug "remote workspace tree refresh failed" key = String(cacheKey) exception = err
                lock(REMOTE_TREE_LOCK) do
                    delete!(REMOTE_TREE_INFLIGHT, String(cacheKey))
                end
            end
        end
    end
    return (success = true, folders = folders, tree = Any[], pending = true)
end

function remoteSessionHome(remote::AbstractString)::Union{Nothing,String}
    target = strip(String(remote))
    isempty(target) && return nothing
    cached = lock(REMOTE_HOME_LOCK) do
        haskey(REMOTE_HOME_CACHE, target) ? (true, REMOTE_HOME_CACHE[target]) : (false, nothing)
    end
    cached[1] && cached[2] !== nothing && return cached[2]
    for attempt in 1:3
        out = try
            read(`ssh -o BatchMode=yes -o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new $target "printf '%s\n' \"\$HOME\""`, String)
        catch err
            @debug "remote workspace home query failed" remote = target attempt = attempt exception = err
            sleep(0.5 * attempt)
            continue
        end
        path = ""
        for line in split(out, '\n')
            candidate = strip(line)
            startswith(candidate, "/") && (path = candidate)
        end
        if !isempty(path)
            lock(REMOTE_HOME_LOCK) do; REMOTE_HOME_CACHE[target] = path; end
            return path
        end
    end
    lock(REMOTE_HOME_LOCK) do; delete!(REMOTE_HOME_CACHE, target); end
    return nothing
end

function _remoteProviderFor(sess, path::AbstractString; remote_override::AbstractString = "")
    remote = isempty(String(remote_override)) ?
             (is_ssh_transport(sess) ? String(sess.remote) : "") : String(remote_override)
    return RemoteSSHWorkspaceProvider(remote, path; port = remoteWorkspacePort())
end

function _remoteTreeChild(path::AbstractString, dir::Bool, root::AbstractString)
    return (id = String(path), name = basename(String(path)), path = String(path),
            relative = replace(relpath(String(path), String(root)), '\\' => '/'),
            type = dir ? "directory" : "file", children = NamedTuple[], remote = true)
end

function _remoteTreeForFolder(folder, root::AbstractString = folder.path)
    provider = workspaceProviderFor(folder)
    ok, entries = remoteWorkspaceList(provider, folder.path; maxDepth = 1, path = root)
    # A local directory that was mis-registered as remote (e.g. stale
    # detection): fall back to the local tree instead of returning empty.
    if !ok && isdir(String(folder.path))
        return _workspaceTreeForFolder(folder)
    end
    children = ok ? [_remoteTreeChild(e.path, e.dir, folder.path) for e in entries] : NamedTuple[]
    return (folder_id = string(folder.id), name = folder.name, path = folder.path,
            children = children, permissions = [String(p) for p in folder.permissions],
            attention = folderAttention(folder) !== nothing, truncated = false, remote = true)
end

function _workspaceFolderList(ws)
    return [(id = string(f.id), name = f.name, path = f.path,
             permissions = [String(p) for p in f.permissions], readonly = f.readonly,
             attention = folderAttention(f) !== nothing)
            for f in [get(ws.folders, id, nothing) for id in ws.folder_order] if f !== nothing]
end

function workspaceFilesUIRemote(session_id::AbstractString = "", folder_id::AbstractString = "")
    key = isempty(String(session_id)) ? _workspaceKey(ensureRootChatSession!()) : _workspaceKey(String(session_id))
    ws = ensureWorkspace!(key)
    folders = [f for f in [get(ws.folders, id, nothing) for id in ws.folder_order] if f !== nothing]

    if startswith(String(folder_id), "/")
        remoteFolder = nothing
        for f in folders
            provider = workspaceProviderFor(f)
            provider isa RemoteSSHWorkspaceProvider || continue
            (String(folder_id) == f.path || startswith(String(folder_id), f.path * "/")) || continue
            remoteFolder = f
            break
        end
        if remoteFolder !== nothing
            provider = workspaceProviderFor(remoteFolder)
            cacheKey = string(provider.remote, "|", remoteFolder.path, "|", String(folder_id))
            return _cachedRemoteTree(cacheKey, _workspaceFolderList(ws);
                                     notify_key = key, notify_folder = string(remoteFolder.id)) do
                ok, entries = remoteWorkspaceList(provider, remoteFolder.path; maxDepth = 1,
                                                  path = String(folder_id))
                if !ok && isdir(String(folder_id))
                    return [_workspaceTreeForPath(remoteFolder, String(folder_id))]
                end
                children = ok ? [_remoteTreeChild(e.path, e.dir, remoteFolder.path) for e in entries] : NamedTuple[]
                [(folder_id = String(folder_id), name = basename(String(folder_id)),
                  path = String(folder_id), children = children,
                  permissions = [String(p) for p in remoteFolder.permissions],
                  attention = false, truncated = false, remote = true)]
            end
        end
    end

    if startswith(String(folder_id), "/")
        localFolder = find_folder_for_path(ws, String(folder_id))
        localFolder !== nothing && return workspaceFilesUI(session_id, folder_id)
    end

    selected = isempty(folder_id) ? nothing : folderById(ws, folder_id)
    targets = selected !== nothing ? [selected] : folders
    trees = Any[]
    for f in targets
        provider = workspaceProviderFor(f)
        if provider isa RemoteSSHWorkspaceProvider
            cacheKey = string(provider.remote, "|", f.path, "|folder")
            result = _cachedRemoteTree(cacheKey, _workspaceFolderList(ws);
                                       notify_key = key, notify_folder = string(f.id)) do
                [_remoteTreeForFolder(f)]
            end
            append!(trees, result.tree)
        else
            push!(trees, _workspaceTreeForFolder(f))
        end
    end
    return (success = true, folders = _workspaceFolderList(ws), tree = trees)
end

function workspaceReadUIRemote(session_id::AbstractString, folder_id::AbstractString, path::AbstractString)
    key = isempty(String(session_id)) ? _workspaceKey(ensureRootChatSession!()) : _workspaceKey(String(session_id))
    ws = ensureWorkspace!(key)
    # Any-folder resolution: preferred folder first, then every other folder
    # in workspace order (SSH providers read over the tunnel, local folders
    # via readWorkspaceFile). Bare-name search is local-only (see
    # readWorkspaceFileAnyFolder); exact joins cover the remote case.
    ordered = Any[]
    preferred = folderById(ws, folder_id)
    preferred !== nothing && push!(ordered, preferred)
    for id in ws.folder_order
        f = get(ws.folders, id, nothing)
        f === nothing && continue
        any(o -> o === f, ordered) || push!(ordered, f)
    end
    lastErr = ""
    for folder in ordered
        hasFolderPermission(folder, :read) || continue
        provider = workspaceProviderFor(folder)
        joined = isabspath(path) ? abspath(String(path)) :
                 joinpath(String(folder.path), String(path))
        if provider isa RemoteSSHWorkspaceProvider
            ok, content = remoteWorkspaceRead(provider, folder.path, path; maxBytes = 2_000_000)
            if ok
                return (success = true, path = joined, name = basename(String(path)),
                        content = String(content))
            end
            lastErr = String(content)
        else
            ok, content = readWorkspaceFile(key, string(folder.id), String(path);
                                            maxBytes = 2_000_000)
            if ok
                return (success = true, path = joined, name = basename(String(path)),
                        content = String(content))
            end
            lastErr = String(content)
        end
    end
    return (success = false,
            error = isempty(lastErr) ? "file not found in any workspace folder: $path" : lastErr)
end

"Parse the most recent COMPLETED `cd …` command line out of a terminal tail.

The trailing line is ignored when the tail does not end in a newline: that line
is the command still being typed (e.g. `cd .ju`), and matching it would update
the workspace root on every keystroke. Only a submitted line (followed by `\\n`
or `\\r`) can match."
function cwdPathFromTail(tail::AbstractString)::String
    s = String(tail)
    lines = split(s, '\n')
    if !endswith(s, "\n") && !endswith(s, "\r") && !isempty(lines)
        pop!(lines)
    end
    for rawLine in reverse(lines)
        line = replace(rawLine, r"\x1b\[[0-9;?]*[A-Za-z]" => "", "\b" => "", "\a" => "", "\r" => "")
        line = strip(line)
        m = match(r"(?:^|[\s$%>])cd\s+(.+?)\s*$", line)
        m === nothing && continue
        candidate = strip(String(m.captures[1]))
        (isempty(candidate) || candidate == "-") && continue
        return String(candidate)
    end
    return ""
end

function detectCwdCommand!(sess::ReplSession)
    id = try FlootyPTYLayer.sessionIdFor(sess) catch; "" end
    isempty(id) && return false
    ts = sessionForId(id)
    tail = try
        FlootyPTYLayer.tailTextFrom(sess.tail,
            max(0, FlootyPTYLayer.tailEnd(sess.tail) - 32_768))
    catch
        ""
    end
    path = cwdPathFromTail(tail)
    isempty(path) && return false
    key = _workspaceKey(ts === nothing ? sess : ts)
    transport = terminal_transport(ts)
    remote = transport isa SSHTerminalTransport ? String(ts.remote) : ""
    if startswith(path, "~")
        if transport isa SSHTerminalTransport
            home = remoteSessionHome(remote)
            home === nothing && return false
            path = path == "~" ? home : joinpath(home, path[3:end])
        else
            path = expanduser(path)
        end
    end
    if transport isa SSHTerminalTransport
        return _apply_remote_cd!(ts, path)
    end
    _validWorkspacePath(path) || return false
    if !isabspath(path)
        root = _workspaceRoot(key)
        base = root !== nothing ? root.path : (sess.cwd != "" ? sess.cwd : pwd())
        path = normpath(joinpath(base, path))
    end
    updateTerminalWorkspaceRoot!(sess, path)
    return true
end

const REMOTE_CD_INPUT_BUFFERS = Dict{String,String}()
const REMOTE_CWD = Dict{String,String}()
const REMOTE_LAST_CD = Dict{String,String}()

# True when the user has `cd`'d in this session (a local remote-cwd is known).
# The remote workspace bridge is a separate process that does NOT track the
# shell's cwd, so once a cd is detected the bridge's workspaceState/files would
# report the stale (home) root and mask the change. In that case the UI bindings
# serve LOCAL state, which reflects the cd and reads the remote folder directly.
function preferLocalWorkspaceRoot(session_id::AbstractString)::Bool
    ts = sessionForId(String(session_id))
    ts === nothing && return false
    return haskey(REMOTE_CWD, _workspaceKey(ts))
end

function _remote_cd_target(line::AbstractString)::String
    clean = replace(String(line), r"\x1b\[[0-9;?]*[A-Za-z]" => "", "\b" => "", "\r" => "")
    m = match(r"""(?:^|[\s$%>;&|])cd\s+((?:'[^']*'|"[^"]*"|[^\s;&|]+))""", clean)
    m === nothing && return ""
    target = strip(String(m.captures[1]), ['\'', '"'])
    (isempty(target) || target == "cd" || startswith(target, "-")) && return ""
    return target
end

function _remote_cwd_base(ts::TerminalSession, key::AbstractString)::String
    cached = get(REMOTE_CWD, key, "")
    !isempty(cached) && return cached
    root = _workspaceRoot(key)
    root !== nothing && !isempty(root.path) && return String(root.path)
    home = remoteSessionHome(String(ts.remote))
    return home === nothing ? "" : String(home)
end

"True when `path` is an existing DIRECTORY on the remote host."
function _remote_dir_exists(remote::AbstractString, path::AbstractString)::Bool
    target = strip(String(remote))
    isempty(target) && return false
    try
        read(`ssh -o BatchMode=yes -o ConnectTimeout=6 -o StrictHostKeyChecking=accept-new $(target) -- test -d $(_sh_quote(path))`, String)
        return true
    catch
        return false
    end
end

function _apply_remote_cd!(ts::TerminalSession, candidate::AbstractString)::Bool
    is_ssh_transport(ts) || return false
    target = strip(String(candidate))
    (isempty(target) || target == "-" || target == "cd") && return false
    key = _workspaceKey(ts)
    if startswith(target, "~")
        home = remoteSessionHome(String(ts.remote))
        home === nothing && return false
        target = target == "~" ? home : joinpath(home, lstrip(target[2:end], '/'))
    elseif !isabspath(target)
        base = _remote_cwd_base(ts, key)
        isempty(base) && return false
        target = normpath(joinpath(base, target))
    end
    _validRemoteWorkspacePath(target) || return false
    if get(REMOTE_LAST_CD, key, "") == target
        return false
    end
    # Only move the root to a directory that ACTUALLY EXISTS on the remote. Tab
    # completion / relative joins can otherwise yield a bogus path (e.g.
    # `.../DendriticArbor/DendriticArbor`), which then made `find` error and the
    # tree empty. One cheap `test -d` per changed cd.
    _remote_dir_exists(String(ts.remote), target) || return false
    _setRemoteWorkspaceRoot!(ts, key, target; force = true, notify = false)
    REMOTE_CWD[key] = String(target)
    REMOTE_LAST_CD[key] = String(target)
    return true
end

# True once the current typed line used Tab-completion or escape editing, after
# which the RAW keystroke buffer is unreliable (completion text is produced by the
# shell, not typed) — applying it would set the workspace root to the hand-typed
# prefix (e.g. "/home/ar" instead of "/home/arhik").
const REMOTE_CD_DIRTY = Dict{String,Bool}()

function detectRemoteCdInput!(session_id::AbstractString, bytes::Vector{UInt8})
    id = String(session_id)
    buf = get(REMOTE_CD_INPUT_BUFFERS, id, "")
    dirty = get(REMOTE_CD_DIRTY, id, false)
    for byte in bytes
        if byte == 0x0d || byte == 0x0a
            line = strip(buf)
            was_dirty = dirty
            # Reset the carry buffer: without this the previous command's text
            # leaks into the next line (e.g. "cd /tmp" + "cd /var" parsed as
            # "cd /tmpcd /var" -> a bogus "/tmpcd" target).
            buf = ""
            dirty = false
            delete!(REMOTE_CD_INPUT_BUFFERS, id)
            delete!(REMOTE_CD_DIRTY, id)
            ts = sessionForId(id)
            ts isa TerminalSession || continue
            typed = String(line)
            dirty_line = was_dirty
            Threads.@spawn begin
                try
                    # Let the shell echo the submitted (possibly tab-completed)
                    # line before reading the tail.
                    sleep(0.12)
                    candidate = ""
                    repl = ts.repl
                    if repl !== nothing
                        tail = try
                            FlootyPTYLayer.tailTextFrom(repl.tail,
                                max(0, FlootyPTYLayer.tailEnd(repl.tail) - 32_768))
                        catch
                            ""
                        end
                        candidate = cwdPathFromTail(tail)
                    end
                    # Only trust the typed buffer when completion/escape did NOT
                    # edit it (else it holds just the hand-typed prefix).
                    if isempty(candidate) && !dirty_line && !isempty(typed)
                        candidate = _remote_cd_target(typed)
                    end
                    isempty(candidate) || _apply_remote_cd!(ts, candidate)
                catch err
                    @debug "remote cd workspace update failed" exception = err
                end
            end
        elseif byte == 0x7f || byte == 0x08
            if !isempty(buf)
                buf = buf[1:prevind(buf, lastindex(buf))]
            end
        elseif byte == 0x09 || byte == 0x1b
            # Tab (completion) / Escape (history/editing): typed buffer unreliable.
            dirty = true
        elseif 0x20 <= byte <= 0x7e
            length(buf) >= 4096 && (buf = "")
            buf *= Char(byte)
        end
    end
    isempty(buf) ? delete!(REMOTE_CD_INPUT_BUFFERS, id) : (REMOTE_CD_INPUT_BUFFERS[id] = buf)
    if dirty
        REMOTE_CD_DIRTY[id] = true
    else
        delete!(REMOTE_CD_DIRTY, id)
    end
    return nothing
end

function _ssh_target_from_argv(cmd::AbstractString)::String
    tokens = split(String(cmd))
    isempty(tokens) && return ""
    idx = findfirst(t -> basename(strip(String(t))) == "ssh", tokens)
    idx === nothing && return ""
    i = idx + 1
    while i <= length(tokens)
        tok = strip(String(tokens[i]), ['\'', '"', '[', ']', '(', ')', ',', ';'])
        if startswith(tok, "-")
            i += tok in ("-p", "-i", "-o", "-F", "-b", "-c", "-D", "-L", "-R", "-w", "-e") ? 2 : 1
            continue
        end
        isempty(tok) && (i += 1; continue)
        return tok
    end
    return ""
end

function _ssh_target_from_tail(tail::AbstractString)::String
    for rawLine in reverse(split(String(tail), '\n'))
        target = _ssh_target_from_line(rawLine)
        isempty(target) || return target
    end
    return ""
end

function _ssh_target_from_line(line::AbstractString)::String
    clean = replace(String(line), r"\x1b\[[0-9;?]*[A-Za-z]" => "", "\b" => "", "\a" => "", "\r" => "")
    # Require an `ssh <target>` invocation whose target looks like an address
    # (user@host or a dotted/IP host). A bare "ssh" token in build logs or help
    # text must NOT misclassify a local terminal as remote (which routed its
    # workspace folder through an unreachable remote provider and broke tree
    # expansion).
    m = match(r"\bssh\s+(?:-[^\s]+\s+(?:\S+\s+)*)?((?:[A-Za-z0-9_.-]+@)?[A-Za-z0-9_.-]+)", clean)
    m === nothing && return ""
    target = String(m.captures[1])
    if occursin('@', target)
        host = last(split(target, '@'))
        isempty(host) && return ""
        return target
    end
    occursin('.', target) || return ""
    return target
end

function _ssh_target_from_process(pid::Integer)::String
    pid > 0 || return ""
    out = try
        read(`ps -o command= -p $(Int(pid))`, String)
    catch
        return ""
    end
    _ssh_target_from_argv(out)
end

function detectSshCommandInput!(session_id::AbstractString, bytes::Vector{UInt8})
    id = String(session_id)
    buf = get(SSH_INPUT_BUFFERS, id, "")
    for byte in bytes
        if byte == 0x0d || byte == 0x0a
            line = strip(buf)
            # Reset the carry buffer so the previous command's text cannot leak
            # into the next line (see detectRemoteCdInput!).
            buf = ""
            delete!(SSH_INPUT_BUFFERS, id)
            target = isempty(line) ? "" : _ssh_target_from_line(line)
            if !isempty(target)
                ts = sessionForId(id)
                if ts isa TerminalSession
                    ts.remote = target
                    Threads.@spawn try registerRemoteWorkspaceSession!(ts; force_root = true) catch err; @debug "ssh input workspace registration failed" exception = err end
                    Threads.@spawn try registerSshModelProviders!(target) catch err; @debug "ssh input provider registration failed" exception = err end
                end
            end
        elseif byte == 0x7f
            if !isempty(buf)
                buf = buf[1:prevind(buf, lastindex(buf))]
            end
        elseif 0x20 <= byte <= 0x7e
            length(buf) >= 4096 && (buf = "")
            buf = buf * Char(byte)
        end
    end
    if isempty(buf)
        delete!(SSH_INPUT_BUFFERS, id)
    else
        SSH_INPUT_BUFFERS[id] = buf
    end
    return nothing
end

# Remote-terminal auto-detection used to run inline on EVERY keystroke, forking
# `ps` and copying the (up to 1 MiB) tail each time — a major typing-lag source.
# Throttle it to at most once per interval per session and run the actual probe on
# its own task so the input path never blocks.
const REMOTE_DETECT_LAST = Dict{String, Float64}()
const REMOTE_DETECT_LOCK = ReentrantLock()
const REMOTE_DETECT_MIN_INTERVAL_S = 1.0

function _remoteDetectThrottleOk!(id::AbstractString)::Bool
    now = time()
    return lock(REMOTE_DETECT_LOCK) do
        last = get(REMOTE_DETECT_LAST, id, 0.0)
        if now - last < REMOTE_DETECT_MIN_INTERVAL_S
            false
        else
            REMOTE_DETECT_LAST[id] = now
            true
        end
    end
end

function detectRemoteTerminal!(sess::ReplSession)
    id = try FlootyPTYLayer.sessionIdFor(sess) catch; "" end
    isempty(id) && return false
    ts = sessionForId(id)
    ts isa TerminalSession || return false
    is_ssh_transport(ts) && return false
    # Cheap gate on the input thread; the fork+tail-copy happens off-thread below.
    _remoteDetectThrottleOk!(id) || return false
    Threads.@spawn try
        target = try _ssh_target_from_process(sess.pty.pid) catch; "" end
        if isempty(target)
            tail = try FlootyPTYLayer.tailText(sess.tail) catch; "" end
            target = _ssh_target_from_tail(tail)
        end
        isempty(target) && return
        ts.remote = target
        try registerRemoteWorkspaceSession!(ts; force_root = true) catch err; @debug "remote workspace registration failed" exception = err end
        try registerSshModelProviders!(ts.remote) catch err; @debug "remote model provider registration failed" exception = err end
    catch err
        @debug "remote terminal detection failed" exception = err
    end
    return false
end

function _setRemoteWorkspaceRoot!(sess, key::AbstractString, path::AbstractString;
                                  force::Bool = false, notify::Bool = true)
    root = _workspaceRoot(key)
    pinned = root !== nothing && root.pinned
    pinned && !force && return nothing
    clean = String(path)
    _validRemoteWorkspacePath(clean) || return nothing
    # The only remote-specific thing is the provider (the "remote origin"); the
    # folder add/move/remove/pin logic is the shared workspace implementation.
    provider = _remoteProviderFor(sess, clean)
    if pinned
        # PINNED: ensure the directory is a folder but KEEP the root pinned where
        # it is — cd must never move the root nor clear the pin.
        addWorkspaceFolder!(key, clean; provider = provider)
    else
        # NOT pinned: move the root to the new pwd (shared _setWorkspaceRoot!
        # removes the old root folder and adds the new one — no accumulation).
        _setWorkspaceRoot!(key, clean; pinned = false, provider = provider, notify = notify)
    end
    REMOTE_CWD[String(key)] = clean
    return _workspaceRoot(key)
end

function registerRemoteWorkspaceSession!(sess; key::AbstractString = _workspaceKey(sess),
                                         remote_override::AbstractString = "",
                                         force_root::Bool = false)
    remote = isempty(String(remote_override)) ?
             (is_ssh_transport(sess) ? String(sess.remote) : "") : String(remote_override)
    isempty(strip(remote)) && return nothing
    # Persist for next-launch autostart ONLY after a connection actually
    # succeeds: a typo'd/unreachable address must not be remembered.
    Threads.@spawn try
        ok = joinRemoteCoreNetwork!(remote)
        ok && rememberRemoteComputeTarget!(remote)
    catch err
        @debug "remote compute join failed" exception = err
    end
    ensureRemoteWorkspaceBridge!(key, remote)
    ensureRemoteCore!(remote)
    home = remoteSessionHome(remote)
    home === nothing && return nothing
    rel = try String(getproperty(sess, :relation)) catch; "" end
    # CHILD sessions never alter the shared compound workspace root/folders.
    rel == "child" && return nothing
    root = _workspaceRoot(key)
    if root !== nothing
        # A sibling SSH terminal shares the compound workspace: keep the
        # existing root (pinned or owned by a local peer) and ADD the remote
        # home as a folder instead of stealing/removing the root folder.
        ws0 = ensureWorkspace!(key)
        rf = get(ws0.folders, tryparse(UUID, root.folder_id), nothing)
        rootLocal = rf === nothing || !(workspaceProviderFor(rf) isa RemoteSSHWorkspaceProvider)
        if rootLocal || root.pinned
            provider = _remoteProviderFor(sess, String(home); remote_override = remote)
            folder = nothing
            try
                folder = addWorkspaceFolder!(key, String(home); provider = provider,
                                             name = basename(String(home)))
            catch err
                @debug "sibling ssh workspace folder add failed" remote = remote exception = err
            end
            if folder !== nothing
                try; workspace_file_change!(key, string(folder.id), String(home), "permission_change"); catch; end
            end
            return nothing
        end
    end
    if force_root && root !== nothing && root.pinned
        _setWorkspaceRoot!(key, root.path; pinned = false)
        root = _workspaceRoot(key)
    end
    root === nothing || !root.pinned || return nothing
    _setRemoteWorkspaceRoot!(sess, key, String(home))
    lock(WORKSPACE_PROVIDER_LOCK) do
        _dedupeWorkspaceFoldersByPath!(key)
        ws = ensureWorkspace!(key)
        if isempty(ws.folder_order)
            folder = FlootyWorkspaces.add_pending_folder_to_workspace!(ws, String(home);
                name = basename(String(home)), added_by = WORKSPACE_OWNER_ID[],
                recursive = true, readonly = false,
                permissions = copy(FlootyWorkspaces.DEFAULT_FOLDER_PERMISSIONS))
            provider = _remoteProviderFor(sess, home; remote_override = remote)
            registerWorkspaceProvider!(folder.id, provider)
            _watchRemoteFolderTree!(key, folder, provider)
            lock(WORKSPACE_ROOTS_LOCK) do
                WORKSPACE_ROOTS[String(key)] = WorkspaceRootState(string(folder.id), String(home), false)
            end
            try; workspace_file_change!(key, string(folder.id), String(home), "permission_change"); catch; end
        else
            for f in values(ws.folders)
                (!isdir(f.path) && startswith(f.path, String(home))) || continue
                provider = _remoteProviderFor(sess, home; remote_override = remote)
                registerWorkspaceProvider!(f.id, provider)
                _watchRemoteFolderTree!(key, f, provider)
            end
        end
        return nothing
    end
end

function workspaceAddRemotePathUI(session_id::AbstractString, path::AbstractString, name::AbstractString = "")
    raw = abspath(expanduser(strip(String(path))))
    if isdir(raw) || isfile(raw)
        return workspaceUIAddPath(session_id, path, name)
    end
    key = isempty(String(session_id)) ? _workspaceKey(ensureRootChatSession!()) : _workspaceKey(String(session_id))
    ws = ensureWorkspace!(key)
    for existing in values(ws.folders)
        normpath(existing.path) == raw && return (success = true, kind = "folder", path = raw,
            folder = folderInfoForUI(existing), remote = true)
    end
    sess = sessionForId(key)
    folder = FlootyWorkspaces.add_pending_folder_to_workspace!(ws, raw;
        name = isempty(String(name)) ? basename(raw) : String(name),
        added_by = WORKSPACE_OWNER_ID[], recursive = true, readonly = false,
        permissions = copy(FlootyWorkspaces.DEFAULT_FOLDER_PERMISSIONS))
    registerWorkspaceProvider!(folder.id, _remoteProviderFor(sess, raw))
    try; workspace_file_change!(key, string(folder.id), raw, "permission_change"); catch; end
    return (success = true, kind = "folder", path = raw,
            folder = folderInfoForUI(folder), remote = true)
end

function workspaceAddRemoteDeviceUI(session_id::AbstractString, remote::AbstractString,
                                    path::AbstractString, name::AbstractString = "")
    target = String(strip(String(remote)))
    raw = String(strip(String(path)))
    isempty(target) && return (success = false, error = "missing remote device")
    isempty(raw) && return (success = false, error = "missing remote path")
    key = isempty(String(session_id)) ? _workspaceKey(ensureRootChatSession!()) : _workspaceKey(String(session_id))
    sess = sessionForId(key)
    if sess isa TerminalSession
        sess.remote = target
        Threads.@spawn try registerSshModelProviders!(target) catch err; @debug "remote device provider registration failed" exception = err end
    end
    ws = ensureWorkspace!(key)
    for existing in values(ws.folders)
        normpath(existing.path) == normpath(raw) && return (success = true, kind = "folder", path = raw,
            folder = folderInfoForUI(existing), remote = true)
    end
    folder = FlootyWorkspaces.add_pending_folder_to_workspace!(ws, raw;
        name = isempty(String(name)) ? basename(raw) : String(name),
        added_by = WORKSPACE_OWNER_ID[], recursive = true, readonly = false,
        permissions = copy(FlootyWorkspaces.DEFAULT_FOLDER_PERMISSIONS))
    registerWorkspaceProvider!(folder.id, _remoteProviderFor(sess, raw; remote_override = target))
    try; workspace_file_change!(key, string(folder.id), raw, "permission_change"); catch; end
    Threads.@spawn try registerRemoteWorkspaceSession!(sess; key = key, remote_override = target) catch err; @debug "remote device workspace registration failed" exception = err end
    return (success = true, kind = "folder", path = raw,
            folder = folderInfoForUI(folder), remote = true)
end

"""
Write a file through the folder's provider. Remote folders go over the agent
(or direct SSH fallback); local folders keep the existing workspace path.
"""
function workspaceWriteRemote(key::AbstractString, folderId::Union{AbstractString,UUID},
                              filePath::AbstractString, content::AbstractString)
    ws = ensureWorkspace!(key)
    folder = folderById(ws, folderId)
    if folder !== nothing
        provider = workspaceProviderFor(folder)
        if provider isa RemoteSSHWorkspaceProvider
            ok, info = remoteWorkspaceWrite(provider, folder.path, filePath, content)
            return ok ? (true, relpath(String(filePath), folder.path)) :
                       (false, String(info))
        end
    end
    return writeWorkspaceFile(key, folderId, filePath, content)
end

mutable struct RemoteWorkspaceBridge
    proc::Base.Process
    lock::ReentrantLock
    remote::String
    failed::Ref{Bool}
end

const REMOTE_WORKSPACE_BRIDGES = Dict{String,RemoteWorkspaceBridge}()
const REMOTE_WORKSPACE_BRIDGE_LOCK = ReentrantLock()
# Session ids whose bridge connection is in flight (guards duplicate connects).
const REMOTE_WORKSPACE_CONNECTING = Set{String}()
const LAST_REMOTE_WORKSPACE_ID = Ref("")

# Connect the remote workspace bridge OFF the caller's thread. The ssh spawn +
# startup handshake (readline) can take many seconds; doing it inline froze the
# UI on the first workspace load. The bridge is published only AFTER the startup
# line is read, so the first remoteWorkspaceCall cannot mistake the banner for a
# response; until then remoteWorkspaceCall finds no bridge and callers fall back
# to local state. Idempotent: a second call while connecting is a no-op.
function ensureRemoteWorkspaceBridge!(session_id::AbstractString, remote::AbstractString)
    id = String(session_id)
    target = String(remote)
    isempty(target) && return nothing
    spawn = lock(REMOTE_WORKSPACE_BRIDGE_LOCK) do
        haskey(REMOTE_WORKSPACE_BRIDGES, id) && return false
        id in REMOTE_WORKSPACE_CONNECTING && return false
        push!(REMOTE_WORKSPACE_CONNECTING, id)
        true
    end
    spawn || return nothing
    Threads.@spawn try
        script = "using Flooty; Flooty.serve_workspace_bridge()"
        remote_cmd = "julia --project=\"\$HOME/.julia/dev/Flooty\" --startup-file=no -e '$script'"
        cmd = `ssh -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new $target -- $remote_cmd`
        proc = try
            open(cmd, "r+")
        catch err
            @debug "remote workspace bridge failed to start" remote = target exception = err
            lock(REMOTE_WORKSPACE_BRIDGE_LOCK) do
                delete!(REMOTE_WORKSPACE_CONNECTING, id)
            end
            return
        end
        bridge = RemoteWorkspaceBridge(proc, ReentrantLock(), target, Ref(false))
        try
            readline(proc)
        catch err
            @debug "remote workspace bridge startup read failed" remote = target exception = err
        end
        lock(REMOTE_WORKSPACE_BRIDGE_LOCK) do
            REMOTE_WORKSPACE_BRIDGES[id] = bridge
            LAST_REMOTE_WORKSPACE_ID[] = id
            delete!(REMOTE_WORKSPACE_CONNECTING, id)
        end
    catch err
        @debug "remote workspace bridge task failed" remote = target exception = err
        lock(REMOTE_WORKSPACE_BRIDGE_LOCK) do
            delete!(REMOTE_WORKSPACE_CONNECTING, id)
        end
    end
    return nothing
end

function remoteWorkspaceCall(session_id::AbstractString, op::AbstractString, payload;
                             timeout::Real = 10.0)
    # Bridges are registered under the TERMINAL session key (TerminalSession.id)
    # but callers often pass the JULIA session id (sessionIdFor(repl)) — they can
    # differ. Try every known alias before giving up, then the last bridge.
    key = String(session_id)
    aliases = String[key]
    sess = sessionForId(key)
    if sess !== nothing
        try push!(aliases, _workspaceKey(sess)) catch end
        if sess isa TerminalSession && sess.repl !== nothing
            try push!(aliases, sessionIdFor(sess.repl)) catch end
            try push!(aliases, _workspaceKey(sess.repl)) catch end
        end
    end
    bridge = nothing
    lock(REMOTE_WORKSPACE_BRIDGE_LOCK) do
        for alias in aliases
            b = get(REMOTE_WORKSPACE_BRIDGES, alias, nothing)
            if b !== nothing && !b.failed[]
                bridge = b
                break
            end
        end
        if bridge === nothing && !isempty(LAST_REMOTE_WORKSPACE_ID[])
            b = get(REMOTE_WORKSPACE_BRIDGES, LAST_REMOTE_WORKSPACE_ID[], nothing)
            b !== nothing && !b.failed[] && (bridge = b)
        end
    end
    (bridge === nothing || bridge.failed[]) && return nothing
    request = JSON.json(Dict("op" => String(op), "payload" => payload))
    task = Threads.@spawn begin
        lock(bridge.lock) do
            try
                write(bridge.proc, request * "\n")
                flush(bridge.proc)
                line = readline(bridge.proc)
                isempty(line) ? nothing : JSON.parse(line)
            catch err
                @debug "remote workspace bridge call failed" op = String(op) remote = bridge.remote exception = err
                bridge.failed[] = true
                nothing
            end
        end
    end
    if timedwait(() -> istaskdone(task), Float64(timeout); pollint = 0.05) != :ok
        # A single slow call (e.g. a deep search) must NOT permanently kill the
        # bridge — that made every later openFile/search fail too.
        @debug "remote workspace bridge call timed out" op = String(op) remote = bridge.remote
        return nothing
    end
    return try
        fetch(task)
    catch err
        @debug "remote workspace bridge call failed" op = String(op) remote = bridge.remote exception = err
        bridge.failed[] = true
        nothing
    end
end

function _remote_model_state(tid::AbstractString = "")
    state = agentModelState(tid)
    groups = agentModelGroups()
    remote_available = String[m for g in groups.providers for m in String[g.models...]]
    append!(remote_available, groups.local_models)
    append!(remote_available, groups.peer_models)
    available = sort!(unique!(remote_available))
    merge(state, (available = available,))
end

"Bridge op handlers: op string -> (payload, tid) -> response. Adding an op is
a new function + one entry here, not another branch in the serve loop."
_bridge_init(payload, tid) = Dict("success" => true, "path" => homedir())
_bridge_models(payload, tid) = _remote_model_state(tid)
function _bridge_set_model(payload, tid)
    wanted = String(get(payload, "model", ""))
    # Empty is an EXPLICIT off, not a no-op: apply it so the remote driver
    # stops using a model instead of silently keeping its old one.
    selectAgentModel(wanted, "")
    merge(_remote_model_state(tid), (current = wanted,))
end
function _bridge_set_monitor(payload, tid)
    wanted = String(get(payload, "model", ""))
    selectMonitorModel(wanted, "")
    merge(_remote_model_state(tid), (monitor = wanted,))
end
_bridge_state(payload, tid) = workspaceUIState(tid)
_bridge_files(payload, tid) = workspaceFilesUIView(tid, String(get(payload, "folder_id", "")))
_bridge_search(payload, tid) = workspaceSearchFilesUI(tid, String(get(payload, "query", "")))
_bridge_read(payload, tid) = workspaceReadUIRemote(tid, String(get(payload, "folder_id", "")),
                                                   String(get(payload, "path", "")))
_bridge_changes(payload, tid) = workspaceChangeStatus(tid)
_bridge_add(payload, tid) = workspaceUIAdd(tid, String(get(payload, "path", "")), String(get(payload, "name", "")))

const BRIDGE_HANDLERS = Dict{String,Function}(
    "init" => _bridge_init,
    "models" => _bridge_models,
    "setModel" => _bridge_set_model,
    "setMonitorModel" => _bridge_set_monitor,
    "workspaceState" => _bridge_state,
    "workspaceFiles" => _bridge_files,
    "workspaceSearchFiles" => _bridge_search,
    "workspaceReadFile" => _bridge_read,
    "workspaceChanges" => _bridge_changes,
    "workspaceAddFolder" => _bridge_add,
)

function serve_workspace_bridge(input = stdin, output = stdout)
    home = homedir()
    add = workspaceUIAdd("", home, basename(home))
    key = _workspaceKey(ensureRootChatSession!())
    _setWorkspaceRoot!(key, home; pinned = false)
    println(output, JSON.json(Dict("success" => true, "path" => home)))
    flush(output)
    for line in eachline(input)
        isempty(strip(line)) && continue
        req = try
            JSON.parse(line)
        catch
            continue
        end
        op = String(get(req, "op", ""))
        payload = get(req, "payload", Dict{String,Any}())
        payload isa AbstractDict || (payload = Dict{String,Any}())
        tid = ""
        handler = get(BRIDGE_HANDLERS, op, nothing)
        resp = handler === nothing ?
            Dict("success" => false, "error" => "unknown op: $op") :
            handler(payload, tid)
        println(output, JSON.json(resp))
        flush(output)
    end
    return nothing
end
