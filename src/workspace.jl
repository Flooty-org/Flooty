using FlootyWorkspaces: Workspace, WorkspaceFolder, find_folder_for_path, is_path_in_workspace
using FlootyWorkspaces
using FlootyWorkspaces: DEFAULT_FOLDER_PERMISSIONS, LOCKED_PERMISSION
using FlootyLayout
using FileWatching
using FlootyFileSystem

const WORKSPACE_STATE_LOCK = ReentrantLock()
const WORKSPACES = Dict{String,Workspace}()
const WORKSPACE_OWNER_ID = Ref{UUID}(uuid4())

struct WorkspaceRootState
    folder_id::String
    path::String
    pinned::Bool
end

const WORKSPACE_ROOTS = Dict{String,WorkspaceRootState}()
const WORKSPACE_ROOTS_LOCK = ReentrantLock()


function _workspaceRoot(key::AbstractString)
    return lock(WORKSPACE_ROOTS_LOCK) do
        get(WORKSPACE_ROOTS, String(key), nothing)
    end
end

function _sameWorkspacePath(a::AbstractString, b::AbstractString)
    aa = abspath(expanduser(String(a)))
    bb = abspath(expanduser(String(b)))
    normpath(aa) == normpath(bb) && return true
    try
        return isdir(aa) && isdir(bb) && realpath(aa) == realpath(bb)
    catch
        return false
    end
end

function _validWorkspacePath(path::AbstractString)::Bool
    p = String(path)
    isempty(p) && return false
    occursin(r"[\x00-\x1f\x7f]", p) && return false
    # Shell metacharacters can never appear in a path produced by the command
    # checker; if one shows up it came from a misparsed script (awk/etc.).
    occursin(r"[{};$&|<>`]", p) && return false
    try
        return isabspath(normpath(expanduser(p)))
    catch
        return false
    end
end

function _validRemoteWorkspacePath(path::AbstractString)::Bool
    p = String(path)
    isempty(p) && return false
    occursin(r"[\x00-\x1f\x7f]", p) && return false
    occursin(r"[{};$&|<>`]", p) && return false
    startswith(p, "/")
end

function _pruneInvalidWorkspaceFolders!(key::AbstractString)
    ws = ensureWorkspace!(key)
    root = _workspaceRoot(key)
    bad = String[]
    for id in ws.folder_order
        f = get(ws.folders, id, nothing)
        f === nothing && continue
        provider = workspaceProviderFor(f)
        valid = providerKind(provider) == :ssh ? _validRemoteWorkspacePath(f.path) : _validWorkspacePath(f.path)
        valid || push!(bad, string(id))
    end
    isempty(bad) && return ws
    for id in bad
        fid = tryparse(UUID, id)
        fid === nothing && continue
        if root !== nothing && string(root.folder_id) == id
            lock(WORKSPACE_ROOTS_LOCK) do
                delete!(WORKSPACE_ROOTS, String(key))
            end
        end
        try FlootyWorkspaces.remove_folder_from_workspace!(ws, fid) catch end
        filter!(x -> x != id, ws.folder_order)
    end
    return ws
end

function _setWorkspaceRoot!(key::AbstractString, path::AbstractString; pinned::Bool = false, provider = nothing,
                            notify::Bool = true)
    ws = ensureWorkspace!(key)
    existing = _workspaceRoot(key)
    # If the caller did not name a provider but the current root folder has one
    # (a remote origin), reuse it — so re-setting/pinning a remote root validates
    # and routes correctly without the caller having to know it is remote.
    if provider === nothing && existing !== nothing && !isempty(existing.folder_id)
        oldF = get(ws.folders, tryparse(UUID, existing.folder_id), nothing)
        if oldF !== nothing
            p = workspaceProviderFor(oldF)
            p isa LocalWorkspaceProvider || (provider = p)
        end
    end
    raw = String(path)
    # With a provider the path is on another origin (no local isdir); validate it as
    # a remote workspace path and use it verbatim. Otherwise it is a local path.
    clean = if provider === nothing
        _validWorkspacePath(raw) || return existing
        expanded = abspath(expanduser(raw))
        _validWorkspacePath(expanded) || return existing
        expanded
    else
        _validRemoteWorkspacePath(raw) || return existing
        raw
    end
    if existing !== nothing && !isempty(existing.folder_id)
        old = get(ws.folders, tryparse(UUID, existing.folder_id), nothing)
        if old !== nothing && !_sameWorkspacePath(old.path, clean)
            removeWorkspaceFolder!(key, old.id)
        end
    end
    folder = find_folder_for_path(ws, clean)
    folder === nothing || _sameWorkspacePath(folder.path, clean) || (folder = nothing)
    if folder === nothing
        folder = addWorkspaceFolder!(key, clean; name = folderDisplayName(clean), provider = provider)
    end
    state = WorkspaceRootState(string(folder.id), clean, Bool(pinned))
    lock(WORKSPACE_ROOTS_LOCK) do
        WORKSPACE_ROOTS[String(key)] = state
    end
    # Always push a LIGHT root update so the UI shows the new root immediately.
    # The expensive file-tree walk (workspace_file_change!) is deferred to pin,
    # first agent interaction, or an explicit refresh — never inline with `cd`.
    workspace_root_changed!(key, string(folder.id), clean, Bool(pinned))
    if notify
        workspace_file_change!(key, string(folder.id), clean, "permission_change")
    end
    return state
end
const WORKSPACE_REQUESTS = Dict{UUID,NamedTuple}()
const WORKSPACE_REQUESTS_LOCK = ReentrantLock()
const WORKSPACE_DECISIONS = Dict{Tuple{UUID,Symbol},Symbol}()
const WORKSPACE_DECISIONS_LOCK = ReentrantLock()

# Compound-shared workspace: every session in a compound resolves to the
# compound's workspace (key = compound id), so folder grants made by any
# sibling are visible to all. Without a compound, legacy per-session keys
# apply (with root-chat fallback below).
function _compoundWorkspaceKey(x)
    comp = try compoundOf(x) catch; nothing end
    return comp === nothing ? nothing : String(comp.id)
end

function _sessionWorkspaceKey(x, legacy::AbstractString)
    ck = _compoundWorkspaceKey(x)
    return _with_workspace_fallback(ck === nothing ? String(legacy) : ck)
end

function _with_workspace_fallback(key::AbstractString)
    # A compound (top or nested) owns its workspace absolutely: never borrow
    # the root chat's folders when its own workspace is still empty.
    c = try sessionForId(String(key)) catch; nothing end
    c isa CompoundSession && return String(key)
    ws = try ensureWorkspace!(key) catch; nothing end
    ws === nothing || !isempty(ws.folder_order) && return key
    root = CHAT_SESSION[]
    root === nothing && return key
    rootKey = String(root.id)
    rootKey == key && return key
    rootWs = try ensureWorkspace!(rootKey) catch; nothing end
    rootWs === nothing || isempty(rootWs.folder_order) && return key
    return rootKey
end

_workspaceKey(x::AbstractString) = begin
    sess = sessionForId(String(x))
    sess === nothing ? String(x) : _workspaceKey(sess)
end
_workspaceKey(x::FileTreeSession) = _sessionWorkspaceKey(x, x.parent === nothing ? x.id : String(x.parent))
function _workspaceKey(x::ReplSession)
    tid = FlootyPTYLayer.sessionIdFor(x)
    ts = isempty(tid) ? nothing : sessionForId(tid)
    ts isa TerminalSession && return _workspaceKey(ts)
    return _sessionWorkspaceKey(x, tid)
end
_workspaceKey(x::ChatSession) = _sessionWorkspaceKey(x, x.id)
_workspaceKey(x::FlootyEditor.EditorSession) = _sessionWorkspaceKey(x, x.parent === nothing ? x.id : String(x.parent))
_workspaceKey(x::TerminalSession) = _sessionWorkspaceKey(x, x.id)
_workspaceKey(x::TypstSession) = _sessionWorkspaceKey(x, x.id)
_workspaceKey(x::BrowserSession) = _sessionWorkspaceKey(x, x.parent === nothing ? x.id : String(x.parent))
_workspaceKey(x::PDFSession) = _sessionWorkspaceKey(x, x.parent === nothing ? x.id : String(x.parent))
_workspaceKey(x) = _sessionWorkspaceKey(x, isdefined(x, :id) ? String(getfield(x, :id)) : string(x))

function ensureWorkspace!(key::AbstractString)::Workspace
    lock(WORKSPACE_STATE_LOCK) do
        k = String(key)
        ws = get(WORKSPACES, k, nothing)
        ws === nothing || return ws
        ws = Workspace(k, WORKSPACE_OWNER_ID[])
        WORKSPACES[k] = ws
        return ws
    end
end

workspaceFor(sess) = ensureWorkspace!(_workspaceKey(sess))
workspaceFor(key::AbstractString) = ensureWorkspace!(key)

# Minimal POSIX shell-word lexer: respects single/double quotes and treats
# `;`, `|`, `&`, `(`, `)`, `<`, `>` as separators. The previous regex splitter
# broke inside quotes (e.g. awk programs), turning script text into bogus
# "paths" that became scrambled attention folders.
function _workspaceTokens(command::AbstractString)
    s = String(command)
    chars = collect(s)
    tokens = String[]
    cur = IOBuffer()
    have = false
    flush!() = begin
        if have
            push!(tokens, String(take!(cur)))
            have = false
        end
    end
    i = 1
    n = length(chars)
    while i <= n
        c = chars[i]
        if c == '\''
            have = true
            i += 1
            while i <= n && chars[i] != '\''
                print(cur, chars[i])
                i += 1
            end
            i += 1
        elseif c == '"'
            have = true
            i += 1
            while i <= n && chars[i] != '"'
                if chars[i] == '\\' && i < n && chars[i + 1] in ('"', '\\', '$', '`', '\n')
                    i += 1
                    chars[i] == '\n' || print(cur, chars[i])
                    i += 1
                else
                    print(cur, chars[i])
                    i += 1
                end
            end
            i += 1
        elseif c == '\\'
            have = true
            if i < n
                i += 1
                chars[i] == '\n' || print(cur, chars[i])
                i += 1
            else
                i += 1
            end
        elseif c in (' ', '\t', '\n', '\r')
            flush!()
            i += 1
        elseif c in (';', '|', '&', '(', ')', '<', '>')
            flush!()
            # keep the operator as its own token when it is meaningful (`>`, `>>`)
            if c in ('<', '>')
                if i < n && chars[i + 1] == c
                    push!(tokens, string(c, c))
                    i += 2
                else
                    push!(tokens, string(c))
                    i += 1
                end
            else
                i += 1
            end
        else
            have = true
            print(cur, c)
            i += 1
        end
    end
    flush!()
    filters = String[]
    for token in tokens
        if startswith(token, "--") && occursin('=', token)
            push!(filters, split(token, "="; limit = 2)[end])
        else
            push!(filters, token)
        end
    end
    filters
end

function _looksLikePath(token::AbstractString)::Bool
    t = strip(String(token))
    isempty(t) && return false
    startswith(t, "http://") && return false
    startswith(t, "https://") && return false
    t == "--" && return false
    # Shell metacharacters / whitespace mean this is a program (awk script,
    # regex, substitution), never a filesystem path. A leading `~` is the
    # only tolerated special.
    if occursin(r"[ \t\r\n{}$`\"'\\|&;<>()\[\]*?^!#]", t)
        return false
    end
    if occursin('~', t) && !startswith(t, "~")
        return false
    end
    occursin('/', t) || startswith(t, "~") || startswith(t, ".") || occursin(r"\.[A-Za-z0-9_-]{1,10}$", t)
end

"""
Display name for a workspace folder: trailing-slash-proof basename.
Julia's `basename` returns "" for paths ending in '/', which surfaced as
"(folder)" in the workspace panel; strip separators first and fall back to
the raw path when nothing is left.
"""
folderDisplayName(path::AbstractString) = let b = basename(rstrip(String(path), ('/', '\\')))
    isempty(b) ? String(path) : b
end

function _writeish(command::AbstractString)::Bool
    occursin(r"(^|[\s;(|&])(rm|mv|cp|ln|touch|mkdir|rmdir|chmod|chown|chgrp|truncate|dd|install|apply_patch|patch|tee|scp|rsync|git\s+apply|sed\s+-i|sort\s+-o|perl\s+-pi|ruby\s+-i|xattr|setfattr)(\s|$)", String(command)) ||
        occursin(r"(>>|(^|\s)>)", String(command))
end

function _copyish(command::AbstractString)::Bool
    occursin(r"(^|[\s;(|&])(cp|rsync|ln|install)(\s|$)", String(command))
end

"""
    _anyWorkspaceAllows(path, operation) :: Bool

A granted folder is granted no matter which workspace KEY the caller happens to
resolve to (terminal id vs root chat id vs a reattached session). Check EVERY
workspace's folders so a genuinely granted path is never treated as denied —
the old single-workspace check flooded the folder into "needs attention".
"""
function _anyWorkspaceAllows(path::AbstractString, operation::Symbol)::Bool
    target = String(path)
    allowed = false
    lock(WORKSPACE_STATE_LOCK) do
        for ws in values(WORKSPACES)
            for folder in values(ws.folders)
                FlootyWorkspaces.contains_path(folder, target) || continue
                if operation === :write && folder.readonly
                    continue
                end
                if hasFolderPermission(folder, operation)
                    allowed = true
                    return
                end
            end
        end
    end
    return allowed
end

function workspaceCommandPermitted(command::AbstractString, sess)
    key = _workspaceKey(sess)
    ws = ensureWorkspace!(key)
    # For a REMOTE (SSH) session the workspace root is a remote path; relative
    # command args must resolve against it (and `~` against the remote home), NOT
    # this process's local cwd. Otherwise `cat Project.toml` resolved to the
    # local app directory and was denied ("read denied at /Users/.../Flooty/...").
    root = _workspaceRoot(key)
    remote = ""
    remote_base = ""
    if root !== nothing
        prov = workspaceProviderFor(string(root.folder_id))
        if prov isa RemoteSSHWorkspaceProvider
            remote = String(prov.remote)
            remote_base = String(root.path)
        end
    end
    tokens = _workspaceTokens(command)
    paths = String[]
    for token in tokens
        _looksLikePath(token) || continue
        t = String(token)
        # Device files are not workspace files: `2>/dev/null` and friends must
        # never trip the permission gate.
        t in ("/dev/null", "/dev/stdout", "/dev/stderr", "/dev/zero",
              "/dev/full", "/dev/tty") && continue
        startswith(t, "/dev/fd/") && continue
        if !isempty(remote)
            if startswith(t, "~")
                home = try
                    remoteSessionHome(remote)
                catch
                    nothing
                end
                rp = if home === nothing
                    t
                elseif t == "~"
                    home
                else
                    joinpath(home, lstrip(t[2:end], '/'))
                end
                push!(paths, rp)
            elseif isabspath(t)
                push!(paths, t)
            else
                push!(paths, normpath(joinpath(remote_base, t)))
            end
        else
            push!(paths, abspath(expanduser(t)))
        end
    end
    isempty(paths) && return (true, "")
    writeish = _writeish(command)
    if writeish && _copyish(command) && length(paths) >= 2
        for path in paths[1:end-1]
            if !_anyWorkspaceAllows(path, :read)
                _cachedDenial(ws, path, :read) &&
                    return (false, "read denied at $path (not granted)")
                _requestWorkspaceAttention!(ws, _workspaceKey(sess), path, "read", "agent needs read access")
                return (false, "read denied at $path; permission requested")
            end
        end
        dst = paths[end]
            if !_anyWorkspaceAllows(dst, :write)
            _cachedDenial(ws, dst, :write) &&
                return (false, "write denied at $dst (not granted)")
            _requestWorkspaceAttention!(ws, _workspaceKey(sess), dst, "write", "agent needs write access")
            return (false, "write denied at $dst; permission requested")
        end
        return (true, "")
    elseif writeish
        for path in paths
            if !_anyWorkspaceAllows(path, :write)
                _cachedDenial(ws, path, :write) &&
                    return (false, "write denied at $path (not granted)")
                _requestWorkspaceAttention!(ws, _workspaceKey(sess), path, "write", "agent needs write access")
                return (false, "write denied at $path; permission requested")
            end
        end
        return (true, "")
    else
        for path in paths
            if !_anyWorkspaceAllows(path, :read)
                _cachedDenial(ws, path, :read) &&
                    return (false, "read denied at $path (not granted)")
                _requestWorkspaceAttention!(ws, _workspaceKey(sess), path, "read", "agent needs read access")
                return (false, "read denied at $path; permission requested")
            end
        end
        return (true, "")
    end
end

function _setWorkspaceDecisions!(folder::WorkspaceFolder)
    lock(WORKSPACE_DECISIONS_LOCK) do
        for operation in (:read, :write, :execute)
            WORKSPACE_DECISIONS[(folder.id, operation)] =
                if LOCKED_PERMISSION in folder.permissions
                    :deny
                else
                    operation in folder.permissions ? :allow : :deny
                end
        end
    end
    return folder
end

function _workspaceDecision(folder::WorkspaceFolder, operation::Symbol)
    lock(WORKSPACE_DECISIONS_LOCK) do
        get(WORKSPACE_DECISIONS, (folder.id, operation), nothing)
    end
end

function _cachedDenialFolder(folder::WorkspaceFolder, operation::AbstractString)
    op = Symbol(lowercase(String(operation)))
    _workspaceDecision(folder, op) == :deny && !hasFolderPermission(folder, op)
end

function _cachedDenial(ws::Workspace, path::AbstractString, operation::Symbol)
    decision = _workspaceDecision(ws, path, operation)
    decision === :deny && return true
    return false
end

function _workspaceDecision(ws::Workspace, path::AbstractString, operation::Symbol)
    folder = resolve_workspace_path(ws, String(path))
    folder === nothing && return :none
    _workspaceDecision(folder, operation)
end


function _attentionInfo(folderId::UUID)
    lock(WORKSPACE_REQUESTS_LOCK) do
        get(WORKSPACE_REQUESTS, folderId, nothing)
    end
end

function _attentionInfo(folderId::AbstractString)
    fid = tryparse(UUID, String(folderId))
    fid === nothing && return nothing
    _attentionInfo(fid)
end

function folderAttention(folder::WorkspaceFolder)
    _attentionInfo(folder.id)
end

function _setAttention!(folder::WorkspaceFolder, reason::AbstractString, operation::AbstractString)
    path = folder.path
    entry = (path = path,
             reason = String(reason),
             operation = String(operation),
             name = folder.name,
             requested_at = time())
    lock(WORKSPACE_REQUESTS_LOCK) do
        WORKSPACE_REQUESTS[folder.id] = entry
    end
    return entry
end

function _clearAttention!(folderId::UUID)
    lock(WORKSPACE_REQUESTS_LOCK) do
        pop!(WORKSPACE_REQUESTS, folderId, nothing)
    end
end

function _requestFolder!(ws::Workspace, key::AbstractString, path::AbstractString, operation::AbstractString, reason::AbstractString)
    target = try
        normpath(abspath(String(path)))
    catch
        return nothing
    end
    target == "" && return nothing
    existing = nothing
    for folder in values(ws.folders)
        contains_path(folder, target) && (existing = folder; break)
    end
    folder = existing
    was_attention = folder !== nothing && _attentionInfo(folder.id) !== nothing
    if folder === nothing
        if isdir(target)
            folder = FlootyWorkspaces.add_folder_to_workspace!(ws, target;
                name = folderDisplayName(target),
                added_by = WORKSPACE_OWNER_ID[],
                recursive = true,
                readonly = true,
                permissions = Symbol[])
        else
            folder = FlootyWorkspaces.add_pending_folder_to_workspace!(ws, target;
                name = folderDisplayName(target),
                added_by = WORKSPACE_OWNER_ID[],
                recursive = true,
                readonly = true,
                permissions = Symbol[])
        end
    end
    _setWorkspaceDecisions!(folder)
    if !was_attention
        note = string("workspace permission requested: ", operation, " access to '", folder.name, "' (", folder.path, ") — awaiting user review")
        try
            pushMonitorNote!(String(key), note; source = :workspace)
        catch err
            @debug "workspace permission request note failed" exception = err
        end
        try
            workspace_file_change!(key, string(folder.id), note, "permission_request")
        catch err
            @debug "workspace permission request push failed" exception = err
        end
    end
    _setAttention!(folder, reason, operation)
    return folder
end

function _requestWorkspaceAttention!(ws::Workspace, key::AbstractString, path::AbstractString, operation::AbstractString, reason::AbstractString)
    _requestFolder!(ws, key, path, operation, reason)
end

function _setAttentionAndNotify!(ws::Workspace, key::AbstractString, folder::WorkspaceFolder, operation::AbstractString, reason::AbstractString)
    existing = _attentionInfo(folder.id)
    if existing === nothing
        note = string("workspace permission requested: ", operation, " access to '", folder.name, "' (", folder.path, ") — awaiting user review")
        try
            pushMonitorNote!(String(key), note; source = :workspace)
        catch err
            @debug "workspace permission request note failed" exception = err
        end
        try
            workspace_file_change!(key, string(folder.id), note, "permission_request")
        catch err
            @debug "workspace permission request push failed" exception = err
        end
    end
    _setAttention!(folder, reason, operation)
    return folder
end

function workspaceToolPermissionRequest!(key::AbstractString, folderId::Union{AbstractString,UUID,Nothing}, operation::AbstractString, reason::AbstractString)
    op = Symbol(lowercase(String(operation)))
    ws = ensureWorkspace!(key)
    targets = WorkspaceFolder[]
    if folderId !== nothing
        fid = folderId isa UUID ? folderId : tryparse(UUID, String(folderId))
        if fid !== nothing
            folder = folderById(ws, fid)
            folder !== nothing && push!(targets, folder)
        else
            folder = resolve_workspace_path(ws, String(folderId))
            folder !== nothing && push!(targets, folder)
        end
    else
        for folder in listWorkspaceFolders(key)
            hasFolderPermission(folder, op) || push!(targets, folder)
        end
    end
    filter!(folder -> !_cachedDenialFolder(folder, lowercase(String(operation))), targets)
    for folder in targets
        _setAttentionAndNotify!(ws, key, folder, operation, reason)
    end
    return !isempty(targets)
end

function _attentionNote(folder::WorkspaceFolder, newPerms::Vector{Symbol})
    path = folder.path
    perms = LOCKED_PERMISSION in newPerms ? "locked" : join(String[String(p) for p in newPerms], ",")
    return string("workspace permission updated for folder '", folder.name, "' (", path, "): ", perms)
end

function _permissionChanged!(key::AbstractString, folder::WorkspaceFolder, note::AbstractString)
    _clearAttention!(folder.id)
    _setWorkspaceDecisions!(folder)
    try
        pushMonitorNote!(String(key), note; source = :workspace)
    catch err
        @debug "workspace permission note failed" exception = err
    end
    try
        workspace_file_change!(key, string(folder.id), note, "permission_change")
    catch err
        @debug "workspace permission push failed" exception = err
    end
    if LOCKED_PERMISSION in folder.permissions
        _unwatchFolderTree!(folder)
    else
        @async try; sleep(0); _watchFolderTree!(key, folder); catch err; @debug "workspace rewatched failed" folder = folder.path exception = err end
    end
    return nothing
end
function _layoutForSession(sess)
    # The session's OWN layout field is authoritative; the type is only a
    # fallback. This is what lets any session type declare its layout and
    # compound/child sessions fold their parent's interface.
    kind = try getproperty(sess, :layout) catch; nothing end
    if kind isa Symbol && haskey(FlootyLayout.LAYOUTS, kind)
        return FlootyLayout.LAYOUTS[kind]
    end
    sess isa ChatSession && return FlootyLayout.CHAT_LAYOUT
    sess isa BrowserSession && return FlootyLayout.BROWSER_LAYOUT
    return FlootyLayout.TERMINAL_LAYOUT
end

function _sessionForWorkspaceKey(key::AbstractString)
    k = isempty(String(key)) ? _workspaceKey(ensureRootChatSession!()) : _workspaceKey(String(key))
    sess = sessionForId(k)
    return sess, k
end

"""
Remote home for an SSH target, or `nothing` when it cannot be resolved. Runs a
single non-interactive `ssh <target> pwd` (a login shell starts in the remote
home directory); BatchMode so
a password-only host fails fast instead of hanging the UI, and only POSIX
absolute paths are accepted.
"""
function _sshRemoteHome(remote::AbstractString)
    target = String(strip(remote))
    isempty(target) && return nothing
    out = try
        read(`ssh -o BatchMode=yes -o ConnectTimeout=6 -o StrictHostKeyChecking=accept-new $target pwd`, String)
    catch err
        @debug "ssh remote home query failed" target exception = err
        return nothing
    end
    path = strip(out)
    (isempty(path) || !startswith(path, "/")) && return nothing
    return path
end

"""
Add the resolved remote home as the default workspace folder for an SSH
session. The path usually does not exist locally, so it is registered as a
pending folder with the standard default permissions — like a local default
folder, except local walks simply find nothing. When the path IS local (ssh
to the same machine) it becomes a real folder with a watcher. Notifies the UI
so the panel/file tree refresh.
"""
function _registerRemoteDefaultWorkspace!(ws::FlootyWorkspaces.Workspace, key::AbstractString, home::AbstractString)
    target = normpath(String(home))
    isempty(target) && return nothing
    folder = nothing
    if isdir(target)
        folder = FlootyWorkspaces.ensure_workspace_folder!(ws, target;
                     name = folderDisplayName(target),
                     add_by = WORKSPACE_OWNER_ID[])
    else
        for existing in values(ws.folders)
            normpath(existing.path) == target && return nothing
        end
        folder = FlootyWorkspaces.add_pending_folder_to_workspace!(ws, target;
                     name = folderDisplayName(target),
                     added_by = WORKSPACE_OWNER_ID[],
                     recursive = true,
                     readonly = false,
                     permissions = copy(FlootyWorkspaces.DEFAULT_FOLDER_PERMISSIONS))
    end
    lock(WORKSPACE_ROOTS_LOCK) do
        WORKSPACE_ROOTS[String(key)] = WorkspaceRootState(string(folder.id), target, false)
    end
    try
        workspace_file_change!(key, string(folder.id), target, "permission_change")
    catch err
        @debug "remote workspace UI nudge failed" target exception = err
    end
    return folder
end

function _resolveRemoteWorkspace!(sess, key::AbstractString, remote::AbstractString)
    home = _sshRemoteHome(remote)
    home === nothing && (@warn "workspace: could not resolve remote home; SSH workspace left empty" remote;
                         return nothing)
    ws = ensureWorkspace!(key)
    isempty(ws.folder_order) || return nothing     # something beat us to it
    _registerRemoteDefaultWorkspace!(ws, key, home)
    return nothing
end

function ensureDefaultWorkspace!(sess)
    ws = ensureWorkspace!(_workspaceKey(sess))
    if sess isa TerminalSession && !isempty(strip(sess.remote))
        if isempty(ws.folder_order)
            remote = String(sess.remote)
            key = _workspaceKey(sess)
            @async try
                _resolveRemoteWorkspace!(sess, key, remote)
            catch err
                @debug "remote workspace registration failed" remote exception = err
            end
        end
        return ws
    end
    if sess isa TypstSession && isempty(ws.folder_order)
        FlootyWorkspaces.ensure_workspace_folder!(ws, sess.project_root;
                                                 name = folderDisplayName(abspath(sess.project_root)))
        return ws
    end
    if sess isa TerminalSession && isempty(strip(sess.remote))
        key = _workspaceKey(sess)
        cwd = sess.repl !== nothing && !isempty(sess.repl.cwd) ? sess.repl.cwd : pwd()
        clean = try abspath(expanduser(String(cwd))) catch; String(cwd) end
        rel = try String(getproperty(sess, :relation)) catch; "" end
        # A member of a NESTED compound is a sibling within that compound:
        # its cwd may establish the nested compound's own workspace root.
        spid = try getproperty(sess, :parent) catch; nothing end
        sp = spid === nothing ? nothing : sessionForId(String(spid))
        if sp isa CompoundSession && sp.parent !== nothing &&
           !(sessionForId(String(sp.parent)) isa EmptySession)
            rel = "sibling"
        end
        root = _workspaceRoot(key)
        if root === nothing
            rel == "child" || _setWorkspaceRoot!(key, clean; pinned = false)
        elseif !_sameWorkspacePath(root.path, clean) && isdir(clean)
            # SIBLING vs CHILD: a SIBLING terminal shares the compound
            # workspace and contributes its root folder alongside the
            # existing/pinned root (never stealing it). A CHILD session
            # keeps the shared workspace untouched.
            peer = lock(SESSIONS_LOCK) do
                any(s for s in values(SESSIONS)
                    if s !== sess && s isa TerminalSession && s.parent == sess.parent)
            end
            if rel == "child"
                # nested child: no shared root/folder mutation
            elseif rel == "sibling" || root.pinned || peer
                folder = nothing
                try
                    folder = addWorkspaceFolder!(key, clean; name = folderDisplayName(clean))
                catch err
                    @debug "sibling terminal workspace folder add failed" path = clean exception = err
                end
                if folder !== nothing
                    try
                        workspace_file_change!(key, string(folder.id), folder.path, "permission_change")
                    catch err
                        @debug "sibling terminal workspace notify failed" exception = err
                    end
                end
            else
                _setWorkspaceRoot!(key, clean; pinned = false)
            end
        end
    end
    return ws
end

function _sessionKeyForRepl(sess)
    key = _workspaceKey(sess)
    isempty(key) || return key
    return lock(SESSIONS_LOCK) do
        for s in values(SESSIONS)
            s isa TerminalSession && s.repl === sess && return s.id
        end
        ""
    end
end

function updateTerminalWorkspaceRoot!(sess, path::AbstractString)
    tid = FlootyPTYLayer.sessionIdFor(sess)
    ts = isempty(tid) ? nothing : sessionForId(tid)
    key = ts isa TerminalSession ? _workspaceKey(ts) : _sessionKeyForRepl(sess)
    isempty(key) && return nothing
    try detectRemoteTerminal!(sess) catch err; @debug "remote terminal detection failed" exception = err end
    transport = terminal_transport(ts)
    if transport isa SSHTerminalTransport
        _validRemoteWorkspacePath(String(path)) || return _workspaceRoot(key)
        root = _workspaceRoot(key)
        root !== nothing && root.pinned && return root
        return _setRemoteWorkspaceRoot!(ts, key, String(path); notify = false)
    end
    _validWorkspacePath(String(path)) || return _workspaceRoot(key)
    root = _workspaceRoot(key)
    if root !== nothing && root.pinned
        clean = abspath(expanduser(String(path)))
        if normpath(root.path) != normpath(clean)
            ws = ensureWorkspace!(key)
            if find_folder_for_path(ws, clean) === nothing
                _requestWorkspaceAttention!(ws, key, clean, "read",
                    "terminal cwd changed after the workspace root was pinned")
            end
        end
        return root
    end
    return _setWorkspaceRoot!(key, path; pinned = false, notify = false)
end

function pinWorkspaceRootForSession!(sess)
    key = _sessionKeyForRepl(sess)
    isempty(key) && return nothing
    root = _workspaceRoot(key)
    if root !== nothing
        root.pinned && return root
        return _setWorkspaceRoot!(key, root.path; pinned = true)
    end
    cwd = sess isa ReplSession && !isempty(sess.cwd) ? sess.cwd : pwd()
    return _setWorkspaceRoot!(key, cwd; pinned = true)
end

function workspacePinRootForUI(session_id::AbstractString, folder_id::AbstractString, pinned::Bool)
    key = isempty(String(session_id)) ? _workspaceKey(ensureRootChatSession!()) : _workspaceKey(String(session_id))
    root = _workspaceRoot(key)
    root === nothing && return (success = false, error = "no workspace root")
    string(root.folder_id) == string(folder_id) || return (success = false, error = "not the workspace root")
    state = _setWorkspaceRoot!(key, root.path; pinned = Bool(pinned))
    return (success = true, root_folder_id = state.folder_id, root_path = state.path,
            root_pinned = state.pinned)
end

workspaceLayout(sess) = _layoutForSession(sess)

const _FOLDER_STATS_LOCK = ReentrantLock()
const _FOLDER_STATS_CACHE = Dict{String,NamedTuple}()
const _FOLDER_STATS_DIRTY = Set{String}()
const _FOLDER_STATS_INFLIGHT = Set{String}()
struct _FolderWatchState
    root::String
    key::String
    folderId::String
    monitors::Set{String}
    tasks::Vector{Task}
end
const _WATCH_STATE_LOCK = ReentrantLock()
const _WATCHERS = Dict{String,_FolderWatchState}()
const _WATCH_MONITOR_LIMIT = 256

function _wsSkip(name::AbstractString)
    return startswith(name, ".") || name in ("node_modules", "target", "dist", "build")
end

function _startMonitor!(state::_FolderWatchState, dir::AbstractString)
    key_folder = (state.folderId, dir)
    lock(_WATCH_STATE_LOCK) do
        if dir in state.monitors || length(state.monitors) >= _WATCH_MONITOR_LIMIT
            return false
        end
        push!(state.monitors, dir)
    end
    Threads.@spawn try
        fm = FileWatching.FolderMonitor(abspath(dir))
        while true
            ev = try
                wait(fm)
            catch err
                # Monitor torn down or folder disappeared; stop this loop.
                !(err isa InterruptException) && @debug "watch monitor ended" exception=err
                break
            end
            name = isempty(ev.first) ? "" : String(ev.first)
            lock(_FOLDER_STATS_LOCK) do
                push!(_FOLDER_STATS_DIRTY, state.folderId)
            end
            rel = isempty(name) ? "" : relpath(joinpath(dir, name), state.root)
            workspace_file_change!(state.key, state.folderId, replace(rel, "\\" => "/"), "modified")
            # Newly created subdirectories need their own monitors.
            full = joinpath(dir, name)
            if !isempty(name) && isdir(full) && !_wsSkip(basename(full))
                _startMonitor!(state, full)
            end
        end
    catch err
        lock(_WATCH_STATE_LOCK) do
            delete!(state.monitors, dir)
        end
        @debug "watch loop ended" exception=err
    end
end

"Attach event-driven FolderMonitors to a folder's directories (recursive, bounded)."
function _watchFolderTree!(key::AbstractString, folder::WorkspaceFolder; maxDepth::Int = 4)
    root = abspath(folder.path)
    folderId = string(folder.id)
    lock(_WATCH_STATE_LOCK) do
        haskey(_WATCHERS, folderId) && return nothing
        state = _FolderWatchState(root, String(key), folderId, Set{String}(), Task[])
        _WATCHERS[folderId] = state
        push!(state.tasks, _startMonitor!(state, root))
    end
    return nothing
end

function _unwatchFolderTree!(folder::WorkspaceFolder; maxDepth::Int = 4)
    folderId = string(folder.id)
    lock(_WATCH_STATE_LOCK) do
        state = pop!(_WATCHERS, folderId, nothing)
        state === nothing && return nothing
        empty!(state.monitors)
        for task in state.tasks
            try
                schedule(task, InterruptException(); error = true)
            catch
            end
        end
    end
    return nothing
end

# ---- remote folder polling watcher ---------------------------------------
# Provider (SSH) folders have no local FolderMonitor. Poll remote mtimes
# over SSH and fire the same workspace_file_change! events the local
# watcher fires, so panels AND open editor documents refresh alike.
const _REMOTE_WATCHERS = Dict{String,Task}()
const _REMOTE_WATCH_LOCK = ReentrantLock()

# Absolute paths currently open in any editor (tracked from editor
# open/select events). The remote poll stats ONLY these files — a full
# recursive find over a home folder truncates arbitrarily (head -400)
# and misses the very files being edited.
const _OPEN_EDITOR_FILES = Set{String}()
const _OPEN_EDITOR_LOCK = ReentrantLock()

function trackOpenEditorFile!(path::AbstractString)
    p = strip(String(path))
    isempty(p) && return nothing
    lock(_OPEN_EDITOR_LOCK) do
        push!(_OPEN_EDITOR_FILES, abspath(p))
    end
    return nothing
end

function _remoteOpenFilesSnapshot(provider, folder, paths::Vector{String})
    isempty(paths) && return Dict{String,Float64}()
    quoted = join(map(p -> "'" * replace(p, "'" => "'\\''") * "'", paths), " ")
    remoteCmd = "stat -c '%Y %n' -- $quoted 2>/dev/null"
    out = try
        read(Cmd(`ssh -o BatchMode=yes -o ConnectTimeout=6 -o StrictHostKeyChecking=accept-new $(provider.remote) $remoteCmd`), String)
    catch
        return nothing
    end
    snap = Dict{String,Float64}()
    for line in split(out, '\n')
        parts = split(line, ' '; limit = 2)
        length(parts) == 2 || continue
        mt = tryparse(Float64, parts[1])
        mt === nothing && continue
        snap[String(parts[2])] = mt
    end
    return snap
end

function _watchRemoteFolderTree!(key::AbstractString, folder::WorkspaceFolder, provider)
    fid = string(folder.id)
    lock(_REMOTE_WATCH_LOCK) do
        haskey(_REMOTE_WATCHERS, fid) && return nothing
        _REMOTE_WATCHERS[fid] = @async begin
            prev = nothing
            while true
                sleep(3.0)
                paths = lock(_OPEN_EDITOR_LOCK) do
                    [p for p in _OPEN_EDITOR_FILES if _remote_under(String(folder.path), p)]
                end
                cur = _remoteOpenFilesSnapshot(provider, folder, paths)
                if get(ENV, "FLOOTY_WATCH_LOG", "") == "1"
                    @info "[watch] folder=$(folder.path) tracked=$(length(paths)) snap=$(cur === nothing ? "fail" : length(cur)) prev=$(prev === nothing ? "nil" : length(prev))"
                end
                cur === nothing && continue
                if prev !== nothing
                    changed = false
                    for (p, mt) in cur
                        old = get(prev, p, nothing)
                        rel = relpath(p, String(folder.path))
                        if old === nothing
                            workspace_file_change!(String(key), fid, rel, "created")
                            changed = true
                        elseif old != mt
                            workspace_file_change!(String(key), fid, rel, "modified")
                            changed = true
                        end
                    end
                    for p in keys(prev)
                        if !haskey(cur, p)
                            workspace_file_change!(String(key), fid, relpath(p, String(folder.path)), "deleted")
                            changed = true
                            lock(_OPEN_EDITOR_LOCK) do
                                delete!(_OPEN_EDITOR_FILES, p)
                            end
                        end
                    end
                    if changed
                        lock(REMOTE_TREE_LOCK) do
                            for k in collect(keys(REMOTE_TREE_CACHE))
                                startswith(k, fid * "|") && delete!(REMOTE_TREE_CACHE, k)
                            end
                        end
                    end
                end
                prev = cur
            end
        end
    end
    return nothing
end

function _unwatchRemoteFolderTree!(folder::WorkspaceFolder)
    fid = string(folder.id)
    lock(_REMOTE_WATCH_LOCK) do
        task = pop!(_REMOTE_WATCHERS, fid, nothing)
        task === nothing && return nothing
        try
            schedule(task, InterruptException(); error = true)
        catch
        end
    end
    return nothing
end

function workspace_file_change!(key::AbstractString, folderId::AbstractString, path::AbstractString, action::AbstractString)
    lock(_FOLDER_STATS_LOCK) do
        push!(_FOLDER_STATS_DIRTY, String(folderId))
    end
    sid = isempty(key) ? "" : String(key)
    try
        wv = FlootyPTYLayer.activeTerminalUiWebview()
        wv === nothing && return nothing
        payload = Dict("session_id" => sid, "folder_id" => String(folderId), "path" => String(path), "action" => String(action))
        script = "window.handleWorkspaceFileChange && window.handleWorkspaceFileChange(" * JSON.json(payload) * ");"
        FlootyPTYLayer.Webviews.dispatch(wv) do
            try
                FlootyPTYLayer.Webviews.eval!(wv, script)
            catch err
                @debug "Flooty workspace file change push failed" exception = err
            end
        end
    catch err
        @debug "Flooty workspace file change failed" exception = err
    end
    return nothing
end

"""
    workspace_root_changed!(key, folder_id, path, pinned)

Lightweight UI push for a `cd`: update the root chip immediately WITHOUT the
file-change refresh (which walks the tree and re-fetches every folder).
"""
function workspace_root_changed!(key::AbstractString, folder_id::AbstractString,
                                 path::AbstractString, pinned::Bool = false)
    wv = try
        FlootyPTYLayer.activeTerminalUiWebview()
    catch
        nothing
    end
    wv === nothing && return nothing
    payload = Dict("session_id" => isempty(key) ? "" : String(key),
                   "folder_id" => String(folder_id), "path" => String(path),
                   "pinned" => Bool(pinned))
    script = "window.flootyWorkspaceRootChanged && window.flootyWorkspaceRootChanged(" *
             JSON.json(payload) * ");"
    try
        FlootyPTYLayer.Webviews.dispatch(wv) do
            try
                FlootyPTYLayer.Webviews.eval!(wv, script)
            catch err
                @debug "workspace root push failed" exception = err
            end
        end
    catch err
        @debug "workspace root dispatch failed" exception = err
    end
    return nothing
end

function folderPermissions(folder::WorkspaceFolder)::Vector{Symbol}
    copy(folder.permissions)
end

function setFolderPermissions!(folder::WorkspaceFolder, perms::Vector{Symbol})
    empty!(folder.permissions)
    append!(folder.permissions, perms)
    return folder
end

function hasFolderPermission(folder::WorkspaceFolder, permission::Symbol)::Bool
    FlootyWorkspaces.has_permission(folder, permission)
end

function isFolderLocked(folder::WorkspaceFolder)::Bool
    LOCKED_PERMISSION in folder.permissions
end

function folderInfo(folder::WorkspaceFolder)
    perms = folderPermissions(folder)
    locked = LOCKED_PERMISSION in perms
    (id = string(folder.id),
     name = folder.name,
     path = folder.path,
     readonly = folder.readonly,
     permissions = locked ? String["locked"] : String[String(p) for p in perms],
     locked = locked,
     can_read = !locked && :read in perms,
     can_write = !locked && :write in perms && !folder.readonly,
     can_execute = !locked && :execute in perms)
end

function folderInfoPublic(folder::WorkspaceFolder)
    info = folderInfo(folder)
    return (id = info.id,
            name = info.name,
            permissions = info.permissions,
            locked = info.locked,
            can_read = info.can_read,
            can_write = info.can_write,
            can_execute = info.can_execute)
end

function _folderStats(folder::WorkspaceFolder; maxEntries::Int = 400, maxDepth::Int = 1)
    statsKey = string(folder.id)
    lock(_FOLDER_STATS_LOCK) do
        if !(statsKey in _FOLDER_STATS_DIRTY)
            hit = get(_FOLDER_STATS_CACHE, statsKey, nothing)
            hit !== nothing && return hit
        end
    end
    computed = _computeFolderStats(folder; maxEntries = maxEntries, maxDepth = maxDepth)
    lock(_FOLDER_STATS_LOCK) do
        _FOLDER_STATS_CACHE[statsKey] = computed
        delete!(_FOLDER_STATS_DIRTY, statsKey)
    end
    computed
end

function _computeFolderStats(folder::WorkspaceFolder; maxEntries::Int = 400, maxDepth::Int = 1)
    provider = workspaceProviderFor(folder)
    if providerKind(provider) == :ssh
        ok, entries = remoteWorkspaceList(provider, folder.path;
                                          maxDepth = maxDepth, limit = maxEntries)
        if ok
            dirs = count(e -> e.dir, entries)
            files = length(entries) - dirs
            return (file_count = files, dir_count = dirs,
                    count_truncated = length(entries) >= maxEntries)
        end
    end

    files = 0
    dirs = 0
    truncated = false

    visit(path::AbstractString, depth::Int) = begin
        files + dirs >= maxEntries && (truncated = true; return true)
        entries = try
            readdir(path; join = true)
        catch
            return false
        end
        for entry in entries
            isdir(entry) ? (dirs += 1) : (files += 1)
            if files + dirs >= maxEntries
                truncated = true
                return true
            end
            if isdir(entry) && depth < maxDepth && visit(entry, depth + 1)
                return true
            end
        end
        return false
    end

    try
        visit(folder.path, 1)
    catch
    end
    return (file_count = files, dir_count = dirs, count_truncated = truncated)
end

function folderInfoForUI(folder::WorkspaceFolder, root_state = nothing)
    info = folderInfo(folder)
    statsKey = string(folder.id)
    stats = lock(_FOLDER_STATS_LOCK) do
        if !(statsKey in _FOLDER_STATS_DIRTY)
            get(_FOLDER_STATS_CACHE, statsKey, nothing)
        else
            nothing
        end
    end
    if stats === nothing
        stats = (file_count = 0, dir_count = 0, count_truncated = true)
        if lock(() -> begin
            statsKey in _FOLDER_STATS_INFLIGHT && return false
            push!(_FOLDER_STATS_INFLIGHT, statsKey)
            return true
        end, _FOLDER_STATS_LOCK)
            @async try
                _folderStats(folder)
            catch err
                @debug "workspace stats failed" folder = folder.path exception = err
            finally
                lock(_FOLDER_STATS_LOCK) do
                    delete!(_FOLDER_STATS_INFLIGHT, statsKey)
                end
            end
        end
    end
    attention = folderAttention(folder)
    attention_reason = attention === nothing ? "" : string(get(attention, :operation, "access"), ": ", get(attention, :reason, ""))
    return (id = info.id,
            name = info.name,
            path = info.path,
            readonly = info.readonly,
            permissions = info.permissions,
            locked = info.locked,
            can_read = info.can_read,
            can_write = info.can_write,
            can_execute = info.can_execute,
            file_count = stats.file_count,
            dir_count = stats.dir_count,
            count_truncated = stats.count_truncated,
            attention = attention !== nothing,
            attention_reason = attention_reason,
            attention_operation = attention === nothing ? "" : string(get(attention, :operation, "")),
            root = root_state !== nothing && string(root_state.folder_id) == string(folder.id),
            pinned = root_state !== nothing && string(root_state.folder_id) == string(folder.id) && root_state.pinned)
end

function listWorkspaceFolderInfosForUI(key::AbstractString)
    out = NamedTuple[]
    ws = ensureWorkspace!(key)
    root = _workspaceRoot(key)
    for id in ws.folder_order
        folder = get(ws.folders, id, nothing)
        folder === nothing && continue
        push!(out, folderInfoForUI(folder, root))
    end
    return out
end

function listWorkspaceFolders(key::AbstractString)
    ws = ensureWorkspace!(key)
    out = WorkspaceFolder[]
    for id in ws.folder_order
        folder = get(ws.folders, id, nothing)
        folder === nothing && continue
        push!(out, folder)
    end
    return out
end

function listWorkspaceFolderInfos(key::AbstractString)
    ws = ensureWorkspace!(key)
    out = NamedTuple[]
    for id in ws.folder_order
        folder = get(ws.folders, id, nothing)
        folder === nothing && continue
        push!(out, folderInfo(folder))
    end
    return out
end

function listWorkspaceFolderInfosPublic(key::AbstractString)
    out = NamedTuple[]
    for info in listWorkspaceFolderInfos(key)
        push!(out, (id = info.id, name = info.name, permissions = info.permissions,
                    locked = info.locked, can_read = info.can_read,
                    can_write = info.can_write, can_execute = info.can_execute))
    end
    return out
end

function addWorkspaceFolder!(key::AbstractString, path::AbstractString; name = "", readonly::Bool = false, recursive::Bool = true, provider = nothing)
    # A provider (e.g. RemoteSSHWorkspaceProvider) means the folder lives on another
    # origin: skip the local isdir check and the local folder watch, and register the
    # provider so reads/writes route through it. This is the ONLY remote difference.
    if provider !== nothing
        ws = ensureWorkspace!(key)
        clean = String(path)
        for existing in values(ws.folders)
            _sameWorkspacePath(existing.path, clean) && return existing
        end
        @debug "workspace add remote folder" key clean
        folder = FlootyWorkspaces.add_pending_folder_to_workspace!(ws, clean;
            name = isempty(String(name)) ? folderDisplayName(clean) : String(name),
            added_by = WORKSPACE_OWNER_ID[],
            recursive = Bool(recursive),
            readonly = Bool(readonly),
            permissions = copy(DEFAULT_FOLDER_PERMISSIONS))
        registerWorkspaceProvider!(folder.id, provider)
        _watchRemoteFolderTree!(key, folder, provider)
        return folder
    end
    expanded = abspath(expanduser(String(path)))
    isdir(expanded) || throw(ArgumentError("Workspace folder does not exist: $expanded"))
    ws = ensureWorkspace!(key)
    for existing in values(ws.folders)
        _sameWorkspacePath(existing.path, expanded) && return existing
    end
    @debug "workspace add folder" key expanded
    folder = FlootyWorkspaces.add_folder_to_workspace!(ws, expanded;
        name = isempty(String(name)) ? folderDisplayName(expanded) : String(name),
        added_by = WORKSPACE_OWNER_ID[],
        recursive = Bool(recursive),
        readonly = Bool(readonly),
        permissions = copy(DEFAULT_FOLDER_PERMISSIONS))
    @async try; sleep(0); _watchFolderTree!(key, folder); catch err; @debug "workspace watch failed" folder = folder.path exception = err end
    return folder
end

function addWorkspaceFolder!(sess, path::AbstractString; kwargs...)
    addWorkspaceFolder!(_workspaceKey(sess), path; kwargs...)
end

function removeWorkspaceFolder!(key::AbstractString, folderId::Union{AbstractString,UUID})
    ws = ensureWorkspace!(key)
    fid = folderId isa UUID ? folderId : tryparse(UUID, String(folderId))
    fid === nothing && return false
    folder = folderById(ws, fid)
    folder === nothing && return false
    _unwatchFolderTree!(folder)
    _unwatchRemoteFolderTree!(folder)
    _clearAttention!(folder.id)
    lock(WORKSPACE_DECISIONS_LOCK) do
        for operation in (:read, :write, :execute)
            pop!(WORKSPACE_DECISIONS, (folder.id, operation), nothing)
        end
    end
    removed = FlootyWorkspaces.remove_folder_from_workspace!(ws, fid)
    return removed
end

removeWorkspaceFolder!(sess, folderId) = removeWorkspaceFolder!(_workspaceKey(sess), folderId)

function folderById(ws::Workspace, folderId::Union{AbstractString,UUID})
    fid = folderId isa UUID ? folderId : tryparse(UUID, String(folderId))
    fid === nothing && return resolve_workspace_path(ws, String(folderId))
    return FlootyWorkspaces.get_folder_from_workspace(ws, fid)
end

function toggleWorkspacePermission!(key::AbstractString, folderId::Union{AbstractString,UUID}, permission::AbstractString)
    permission = lowercase(String(permission))
    perm = Symbol(permission)
    fid = folderId isa UUID ? folderId : tryparse(UUID, String(folderId))
    fid === nothing && return nothing
    ws = ensureWorkspace!(key)
    folder = folderById(ws, fid)
    folder === nothing && return nothing
    lock(WORKSPACE_STATE_LOCK) do
        if perm === :read || perm === :write || perm === :execute
            FlootyWorkspaces.toggle_permission!(folder, perm)
        elseif perm === LOCKED_PERMISSION
            FlootyWorkspaces.toggle_permission!(folder, perm)
        else
            throw(ArgumentError("Unknown permission: $permission"))
        end
    end
    note = _attentionNote(folder, copy(folder.permissions))
    _permissionChanged!(key, folder, note)
    return folderInfoForUI(folder)
end

toggleWorkspacePermission!(sess, folderId, permission::AbstractString) =
    toggleWorkspacePermission!(_workspaceKey(sess), folderId, permission)

function workspaceSummary(key::AbstractString; infos::Union{Nothing,Vector} = nothing)
    ws = ensureWorkspace!(key)
    infos = infos === nothing ? listWorkspaceFolderInfosForUI(key) : infos
    (workspace_id = string(ws.id),
     name = ws.name,
     folder_count = length(infos),
     readable = count(i -> i.can_read, infos),
     writable = count(i -> i.can_write, infos),
     executable = count(i -> i.can_execute, infos),
     locked = count(i -> i.locked, infos),
     attention_count = count(i -> i.attention, infos))
end

function _safeJoin(root::AbstractString, rel::AbstractString)
    rel = replace(String(rel), "\\" => "/")
    rel = strip(rel)
    occursin("\0", rel) && return nothing
    parts = split(rel, "/")
    parts = [p for p in parts if p != "" && p != "."]
    any(p -> p == "..", parts) && return nothing
    candidate = abspath(joinpath(root, parts...))
    rootNorm = replace(abspath(root), "\\" => "/")
    candNorm = replace(candidate, "\\" => "/")
    (candNorm == rootNorm || startswith(candNorm, rootNorm * "/")) && return candidate
    return nothing
end

"""
    _readFileInFolder(folder, filePath; maxBytes) -> (ok, content)

Read `filePath` inside ONE folder object (permission + containment checked
against that folder). Exists so cross-workspace fallback folders — which do
not belong to the caller's workspace — can still be read; resolving them via
`readWorkspaceFile(key, folder.id, ...)` looked the id up in the CALLER's
workspace and always missed.
"""
function _readFileInFolder(folder, filePath::AbstractString; maxBytes::Integer = 65536)
    hasFolderPermission(folder, :read) || return (false, "Folder is locked or read permission is disabled")
    target = isabspath(filePath) ? abspath(String(filePath)) : _safeJoin(folder.path, String(filePath))
    target === nothing && return (false, "Path is outside the folder")
    replace(abspath(target), "\\" => "/") == replace(folder.path, "\\" => "/") ||
        startswith(replace(abspath(target), "\\" => "/"), replace(folder.path, "\\" => "/") * "/") ||
        return (false, "Path is outside the folder")
    isfile(target) || return (false, "Not a file: $filePath")
    try
        data = read(target)
        length(data) <= maxBytes || return (false, "File too large: $(length(data)) bytes")
        return (true, String(data))
    catch err
        return (false, sprint(showerror, err))
    end
end

function readWorkspaceFile(key::AbstractString, folderId::Union{AbstractString,UUID}, filePath::AbstractString; maxBytes::Integer = 65536)
    ws = ensureWorkspace!(key)
    folder = folderById(ws, folderId)
    folder === nothing && return (false, "")
    return _readFileInFolder(folder, filePath; maxBytes = maxBytes)
end

"""
    readWorkspaceFileAnyFolder(key, filePath; preferredFolderId="") -> (ok, content, abspath)

Resolve `filePath` across EVERY workspace folder, not just the root/preferred
one — the agent refers to files by workspace-relative path (or bare filename)
without knowing folder ids:
1. exact join in the preferred folder, then in every other folder
   (absolute paths must land inside the folder being tried);
2. basename search: walk each readable folder (pruned, bounded) for a file
   named `basename(filePath)`; the match with the shortest path wins.
Returns the absolute path for the editor tab label.
"""
function readWorkspaceFileAnyFolder(key::AbstractString, filePath::AbstractString;
                                    preferredFolderId::AbstractString = "")
    ws = ensureWorkspace!(key)
    ordered = Any[]
    preferred = folderById(ws, preferredFolderId)
    preferred !== nothing && push!(ordered, preferred)
    for id in ws.folder_order
        f = get(ws.folders, id, nothing)
        f === nothing && continue
        any(o -> o === f, ordered) || push!(ordered, f)
    end
    if isempty(ordered)
        # A fresh chat-only workspace has no granted folders yet; fall back to
        # folders registered on ANY workspace in this app (still permission-
        # checked per folder below).
        seen = Set{String}()
        lock(WORKSPACE_STATE_LOCK) do
            for other in values(WORKSPACES)
                for f in values(other.folders)
                    p = String(f.path)
                    p in seen && continue
                    push!(seen, p)
                    push!(ordered, f)
                end
            end
        end
    end
    # 1) Exact joins, preferred folder first.
    for folder in ordered
        hasFolderPermission(folder, :read) || continue
        ok, content = _readFileInFolder(folder, String(filePath);
                                        maxBytes = 2_000_000)
        ok || continue
        ab = isabspath(filePath) ? abspath(String(filePath)) :
             joinpath(String(folder.path), String(filePath))
        return (true, content, ab)
    end
    # 2) Bare-name search across folders (shortest path wins).
    base = basename(String(filePath))
    isempty(base) && return (false, "", "")
    best = nothing
    for folder in ordered
        hasFolderPermission(folder, :read) || continue
        isdir(folder.path) || continue
        budget = 20000
        try
            for (root, dirs, files) in walkdir(folder.path)
                budget -= length(files) + length(dirs)
                budget <= 0 && break
                rel = relpath(root, folder.path)
                depth = rel == "." ? 0 :
                        count(==('/'), replace(rel, "\\" => "/")) + 1
                if depth >= 12
                    empty!(dirs)
                else
                    filter!(d -> !should_skip(d), dirs)
                end
                for file in files
                    file == base || continue
                    should_skip(file) && continue
                    candRel = rel == "." ? file : joinpath(rel, file)
                    candAbs = joinpath(String(folder.path), candRel)
                    if best === nothing || length(candAbs) < best[1]
                        best = (length(candAbs), folder, candRel)
                    end
                end
            end
        catch err
            @debug "readWorkspaceFileAnyFolder walk failed" exception = err
        end
    end
    best === nothing && return (false, "", "")
    ok, content = _readFileInFolder(best[2], best[3];
                                    maxBytes = 2_000_000)
    ok || return (false, "", "")
    return (true, content, joinpath(String(best[2].path), best[3]))
end

function writeWorkspaceFile(key::AbstractString, folderId::Union{AbstractString,UUID}, filePath::AbstractString, content::AbstractString)
    ws = ensureWorkspace!(key)
    folder = folderById(ws, folderId)
    folder === nothing && return (false, "Folder not found")
    hasFolderPermission(folder, :write) || return (false, "Folder is locked or write permission is disabled")
    folder.readonly && return (false, "Folder is readonly")
    target = isabspath(filePath) ? abspath(String(filePath)) : _safeJoin(folder.path, String(filePath))
    target === nothing && return (false, "Path is outside the folder")
    replace(abspath(target), "\\" => "/") == replace(folder.path, "\\" => "/") ||
        startswith(replace(abspath(target), "\\" => "/"), replace(folder.path, "\\" => "/") * "/") ||
        return (false, "Path is outside the folder")
    try
        mkpath(dirname(target))
        write(target, String(content))
        return (true, relpath(target, folder.path))
    catch err
        return (false, sprint(showerror, err))
    end
end

function listWorkspaceFiles(key::AbstractString, folderId::Union{AbstractString,UUID}; recursive::Bool = true, limit::Integer = 200, maxDepth::Int = 4)
    ws = ensureWorkspace!(key)
    folder = folderById(ws, folderId)
    folder === nothing && return (false, String[])
    hasFolderPermission(folder, :read) || return (false, String[])
    out = String[]
    try
        for (root, dirs, files) in walkdir(folder.path)
            depth = count(==(Base.Filesystem.path_separator), relpath(root, folder.path)) + (relpath(root, folder.path) == "." ? 0 : 1)
            depth > maxDepth && continue
            # Prune heavy/irrelevant trees (.git, node_modules, …) so a search
            # does not walk tens of thousands of files (was a major UI stall).
            filter!(d -> !should_skip(d), dirs)
            for file in files
                should_skip(file) && continue
                push!(out, relpath(joinpath(root, file), folder.path))
                length(out) >= limit && return (true, out)
            end
            recursive || empty!(dirs)
        end
        return (true, out)
    catch err
        return (false, String[])
    end
end

function searchWorkspaceFiles(key::AbstractString, query::AbstractString, folderId::Union{AbstractString,UUID,Nothing} = nothing; maxResults::Int = 50, maxBytes::Integer = 262144)
    needle = lowercase(String(query))
    isempty(needle) && return (false, [])
    ws = ensureWorkspace!(key)
    folders = folderId === nothing ?
        [get(ws.folders, id, nothing) for id in ws.folder_order] :
        [folderById(ws, folderId)]
    folders = [f for f in folders if f !== nothing]
    if folderId === nothing && isempty(folders)
        # Fresh chat-only workspace: search folders registered on ANY
        # workspace (same fallback as readWorkspaceFileAnyFolder).
        seen = Set{String}()
        lock(WORKSPACE_STATE_LOCK) do
            for other in values(WORKSPACES)
                for f in values(other.folders)
                    p = String(f.path)
                    p in seen && continue
                    push!(seen, p)
                    push!(folders, f)
                end
            end
        end
    end
    out = Dict{String,String}[]
    for folder in folders
        folder === nothing && continue
        hasFolderPermission(folder, :read) || continue
        try
            for (root, dirs, files) in walkdir(folder.path)
                filter!(d -> !should_skip(d), dirs)
                for file in files
                    should_skip(file) && continue
                    target = joinpath(root, file)
                    try
                        size = filesize(target)
                        size > maxBytes && continue
                        content = read(target)
                        occursin(needle, lowercase(String(content))) || continue
                        push!(out, Dict("folder_id" => string(folder.id),
                                        "file" => relpath(target, folder.path)))
                        length(out) >= maxResults && return (true, out)
                    catch
                        continue
                    end
                end
            end
        catch err
            return (false, out)
        end
    end
    return (true, out)
end

function _workspaceTreeEntry(base::AbstractString, path::AbstractString, depth::Int, maxDepth::Int, budget::Base.RefValue{Int})
    budget[] <= 0 && return nothing
    rel = relpath(path, base)
    name = folderDisplayName(path)
    entryType = isdir(path) ? "directory" : "file"
    children = NamedTuple[]
    dir = isdir(path)
    if dir && depth < maxDepth
        try
            for child in readdir(path)
                should_skip(child) && continue
                childEntry = _workspaceTreeEntry(base, joinpath(path, child), depth + 1, maxDepth, budget)
                childEntry === nothing || push!(children, childEntry)
                budget[] <= 0 && break
            end
        catch err
            return (name=name, path=abspath(path), relative=relpolicy(rel), type=entryType,
                    children=children, error=string(err))
        end
    end
    if !dir
        budget[] -= 1
    else
        budget[] -= 1
    end
    relpolicy(rel)
    return (name=name, path=abspath(path), relative=relpolicy(rel), type=entryType, children=children)
end

relpolicy(x::AbstractString) = replace(String(x), '\\' => '/')

function _workspaceTreeForFolder(folder::WorkspaceFolder; maxDepth::Int=1, maxEntries::Int=400)
    budget = Ref(maxEntries)
    root = abspath(folder.path)
    rel = "."
    try
        items = readdir(root)
        children = NamedTuple[]
        for child in items
            should_skip(child) && continue
            entry = _workspaceTreeEntry(root, joinpath(root, child), 1, maxDepth, budget)
            entry === nothing || push!(children, entry)
            budget[] <= 0 && break
        end
        return (folder_id=string(folder.id), name=folder.name, path=folder.path, children=children,
                permissions=[String(p) for p in folder.permissions], attention=folderAttention(folder) !== nothing,
                truncated=budget[] <= 0)
    catch err
        return (folder_id=string(folder.id), name=folder.name, path=folder.path, children=NamedTuple[],
                permissions=[String(p) for p in folder.permissions], attention=folderAttention(folder) !== nothing,
                truncated=false, error=string(err))
    end
end

function _workspaceTreeForPath(folder::WorkspaceFolder, path::AbstractString;
                               maxDepth::Int = 1, maxEntries::Int = 400)
    budget = Ref(maxEntries)
    root = abspath(String(path))
    try
        children = NamedTuple[]
        for child in readdir(root)
            should_skip(child) && continue
            entry = _workspaceTreeEntry(root, joinpath(root, child), 1, maxDepth, budget)
            entry === nothing || push!(children, entry)
            budget[] <= 0 && break
        end
        return (folder_id = string(folder.id), name = folderDisplayName(root),
                path = root, children = children,
                permissions = [String(p) for p in folder.permissions],
                attention = folderAttention(folder) !== nothing,
                truncated = budget[] <= 0, remote = false)
    catch err
        return (folder_id = string(folder.id), name = folderDisplayName(root),
                path = root, children = NamedTuple[],
                permissions = [String(p) for p in folder.permissions],
                attention = folderAttention(folder) !== nothing,
                truncated = false, remote = false, error = string(err))
    end
end

function should_skip(name::AbstractString)
    name in (".git", "node_modules", "__pycache__", ".cache", "target", "build", "dist") || startswith(name, ".")
end

function _git_run(path::AbstractString, args::Vector{String})
    try
        out = read(Cmd(["git", "-C", String(path), args...]), String)
        return (true, out)
    catch err
        return (false, sprint(showerror, err))
    end
end

function _git_files(path::AbstractString)
    cmdArgs = ["status", "--porcelain=v1", "--branch"]
    ok, raw = _git_run(path, cmdArgs)
    ok || return (false, [], raw)
    lines = split(String(raw), '\n')
    folderCandidates = String[]
    branch = ""
    for line in lines
        startswith(line, "## ") && (branch = strip(line[4:end]))
    end
    changed = NamedTuple[]
    for line in lines
        length(line) < 4 && continue
        startswith(line, "## ") && continue
        status = line[1:2]
        path = strip(line[4:end])
        if occursin(" -> ", path)
            path = strip(last(split(path, " -> ")))
        end
        unstaged = status[2] != ' ' && status != "??"
        staged = status[1] != ' ' && status != "??" && status[1] != "?"
        untracked = status == "??"
        push!(changed, (status=String(status), path=path, staged=Bool(staged),
                        unstaged=Bool(unstaged), untracked=Bool(untracked)))
    end
    fileCount = length(changed)
    stagedCount = sum(c -> c.staged ? 1 : 0, changed; init = 0)
    unstagedCount = sum(c -> c.unstaged ? 1 : 0, changed; init = 0)
    untrackedCount = sum(c -> c.untracked ? 1 : 0, changed; init = 0)
    return (true, (branch=branch, changed=fileCount, staged=stagedCount, unstaged=unstagedCount,
                   untracked=untrackedCount, files=changed, error=""), "")
end

function _git_root(path::AbstractString)
    ok, raw = _git_run(path, ["rev-parse", "--show-toplevel"])
    ok ? normpath(strip(String(raw))) : nothing
end

function workspaceReviewCommentsForSession(sess)
    key = _workspaceKey(sess)
    ws = ensureWorkspace!(key)
    paths = String[String(f.path) for f in values(ws.folders)]
    comments = FlootyEditor.review_comments_for_paths(paths)
    if sess isa FlootyEditor.EditorSession
        append!(comments, FlootyEditor.review_comments(sess))
    end
    unique!(comments)
    return FlootyEditor.format_review_comments(comments)
end

function workspaceChangeStatus(session_id::AbstractString = "")
    key = isempty(String(session_id)) ? _workspaceKey(ensureRootChatSession!()) : _workspaceKey(String(session_id))
    ws = ensureWorkspace!(key)
    folders = [f for f in values(ws.folders)]
    isempty(folders) && return (success=false, error="no granted workspace folders", changes=nothing)
    for folder in folders
        provider = workspaceProviderFor(folder)
        if providerKind(provider) == :ssh
            gr = remoteWorkspaceGitRoot(provider, folder.path)
            gr === nothing && continue
            ok, payload, err = remoteWorkspaceGitStatus(provider, gr)
        else
            isdir(folder.path) || continue
            gr = _git_root(folder.path)
            gr === nothing && continue
            ok, payload, err = _git_files(gr)
        end
        ok && return (success=true, repository=gr, branch=payload.branch, changed=payload.changed,
                      staged=payload.staged, unstaged=payload.unstaged, untracked=payload.untracked,
                      files=payload.files)
    end
    return (success=true, repository="", branch="not a git repository", changed=0,
            staged=0, unstaged=0, untracked=0, files=[])
end

function _remoteTreeForFolderCached(folder::WorkspaceFolder)
    provider = workspaceProviderFor(folder)
    providerKind(provider) == :ssh || return _workspaceTreeForFolder(folder)
    key = string(folder.id, "|", folder.path)
    cached = lock(REMOTE_TREE_LOCK) do; get(REMOTE_TREE_CACHE, key, nothing) end
    cached !== nothing && return cached
    @async try
        tree = _workspaceTreeForFolder(folder)
        lock(REMOTE_TREE_LOCK) do; REMOTE_TREE_CACHE[key] = tree end
        workspace_file_change!(String(folder.id), string(folder.id), "remote-tree", "modified")
    catch err
        @debug "remote tree load failed" folder = folder.path exception = err
    end
    return (folder_id = string(folder.id), name = folder.name, path = folder.path,
            children = NamedTuple[], permissions = [String(p) for p in folder.permissions],
            attention = folderAttention(folder) !== nothing, truncated = false,
            remote = true, loading = true)
end

function _remoteTreeForPathCached(folder::WorkspaceFolder, path::AbstractString)
    provider = workspaceProviderFor(folder)
    providerKind(provider) == :ssh || return _workspaceTreeForPath(folder, path)
    key = string(folder.id, "|", path)
    cached = lock(REMOTE_TREE_LOCK) do; get(REMOTE_TREE_CACHE, key, nothing) end
    cached !== nothing && return cached
    @async try
        tree = _workspaceTreeForPath(folder, path)
        lock(REMOTE_TREE_LOCK) do; REMOTE_TREE_CACHE[key] = tree end
        workspace_file_change!(String(folder.id), string(folder.id), "remote-tree", "modified")
    catch err
        @debug "remote path tree load failed" path exception = err
    end
    return (folder_id = string(folder.id), name = folderDisplayName(String(path)),
            path = String(path), children = NamedTuple[],
            permissions = [String(p) for p in folder.permissions],
            attention = folderAttention(folder) !== nothing, truncated = false,
            remote = true, loading = true)
end

function workspaceFilesUI(session_id::AbstractString = "", folder_id::AbstractString = "")
    key = isempty(String(session_id)) ? _workspaceKey(ensureRootChatSession!()) : _workspaceKey(String(session_id))
    _pruneInvalidWorkspaceFolders!(key)
    ws = ensureWorkspace!(key)
    folders = [f for f in [get(ws.folders, id, nothing) for id in ws.folder_order] if f !== nothing]
    root = _workspaceRoot(key)
    folder_infos = [(id=string(f.id), name=f.name, path=f.path,
                     permissions=[String(p) for p in f.permissions],
                     readonly=f.readonly, attention=folderAttention(f) !== nothing,
                     root = root !== nothing && string(root.folder_id) == string(f.id),
                     pinned = root !== nothing && string(root.folder_id) == string(f.id) && root.pinned)
                    for f in folders]

    requested = String(folder_id)
    if !isempty(requested) && (startswith(requested, "/") || isdir(requested))
        folder = find_folder_for_path(ws, requested)
        folder === nothing && return (success = false, error = "path is outside the workspace")
        hasFolderPermission(folder, :read) ||
            return (success = false, error = "read permission denied for $(requested)")
        return (success = true, folders = folder_infos,
                tree = [_remoteTreeForPathCached(folder, requested)])
    end

    selected = isempty(requested) ? nothing : folderById(ws, requested)
    targets = selected !== nothing ? [selected] : folders
    return (success = true, folders = folder_infos,
            tree = [_remoteTreeForFolderCached(f) for f in targets])
end

function _dedupeWorkspaceFoldersByPath!(key::AbstractString)
    ws = ensureWorkspace!(key)
    root = _workspaceRoot(key)
    seen = Dict{String,String}()
    remove = String[]
    for id in ws.folder_order
        f = get(ws.folders, id, nothing)
        f === nothing && continue
        p = normpath(f.path)
        if haskey(seen, p)
            keep = seen[p]
            if root !== nothing && string(root.folder_id) == string(id)
                push!(remove, keep)
                seen[p] = string(id)
            else
                push!(remove, string(id))
            end
        else
            seen[p] = string(id)
        end
    end
    isempty(remove) && return ws
    for id in unique(remove)
        fid = tryparse(UUID, id)
        fid === nothing && continue
        f = get(ws.folders, fid, nothing)
        f === nothing && continue
        currentRoot = _workspaceRoot(key)
        if currentRoot !== nothing && string(currentRoot.folder_id) == id
            keptId = get(seen, normpath(f.path), "")
            keptFid = tryparse(UUID, keptId)
            if keptFid !== nothing && haskey(ws.folders, keptFid)
                kf = ws.folders[keptFid]
                lock(WORKSPACE_ROOTS_LOCK) do
                    WORKSPACE_ROOTS[String(key)] = WorkspaceRootState(keptId, kf.path, currentRoot.pinned)
                end
            end
        end
        try FlootyWorkspaces.remove_folder_from_workspace!(ws, fid) catch end
        filter!(x -> x != id, ws.folder_order)
    end
    return ws
end

function workspaceUIState(session_id::AbstractString = "")
    sess, key = _sessionForWorkspaceKey(session_id)
    _pruneInvalidWorkspaceFolders!(key)
    _dedupeWorkspaceFoldersByPath!(key)
    ws = ensureWorkspace!(key)
    layout = workspaceLayout(sess)
    folders = listWorkspaceFolderInfosForUI(key)
    summary = workspaceSummary(key; infos = folders)
    root = _workspaceRoot(key)
    comp = compoundOf(sess)
    top = TOP_COMPOUND[]
    nested_parent = ""
    if comp !== nothing && comp.parent !== nothing
        pp = sessionForId(String(comp.parent))
        (pp === nothing || pp isa EmptySession) || (nested_parent = String(comp.parent))
    end
    return (success = true,
            workspace_id = string(ws.id),
            name = ws.name,
            kind = string(layout.kind),
            layout = string(layout.kind),
            interfaces = String[String(x) for x in sessionInterfaces(sess)],
            compound = isCompoundSession(sess),
            empty_id = EMPTY_SESSION[] === nothing ? "" : EMPTY_SESSION[].id,
            compound_id = comp === nothing ? "" : comp.id,
            driver_session_id = comp === nothing ? "" : comp.driver_session_id,
            top_compound_id = top === nothing ? "" : String(top.id),
            top_driver_session_id = top === nothing ? "" : String(top.driver_session_id),
            compound_parent_session_id = nested_parent,
            nested_compound = comp !== nothing && top !== nothing && comp.id != top.id,
            compound_template = comp === nothing ? "" : comp.template,
            workspace_visible = FlootyLayout.workspaceVisible(layout),
            terminal = FlootyLayout.terminalVisible(layout),
            root_folder_id = root === nothing ? "" : root.folder_id,
            root_path = root === nothing ? "" : root.path,
            root_pinned = root !== nothing && root.pinned,
            folders = folders,
            summary = summary)
end

function workspaceUIAdd(session_id::AbstractString, path::AbstractString, name::AbstractString = "")
    key = isempty(String(session_id)) ? _workspaceKey(ensureRootChatSession!()) : _workspaceKey(String(session_id))
    folder = addWorkspaceFolder!(key, String(path); name = String(name))
    isdir(abspath(String(path))) || (@info "workspaceUIAdd: not a directory" path)
    return (success = true, folder = folderInfoForUI(folder))
end

function workspaceUIAddPath(session_id::AbstractString, path::AbstractString, name::AbstractString = "")
    raw = abspath(expanduser(strip(String(path))))
    isdir(raw) || isfile(raw) || return (success = false, error = "path not found: $raw")
    key = isempty(String(session_id)) ? _workspaceKey(ensureRootChatSession!()) : _workspaceKey(String(session_id))
    if isdir(raw)
        folder = addWorkspaceFolder!(key, raw; name = String(name))
        return (success = true, kind = "folder", path = raw,
                folder = folderInfoForUI(folder))
    end
    parent = dirname(raw)
    folder = addWorkspaceFolder!(key, parent)
    return (success = true, kind = "file", path = raw,
            folder = folderInfoForUI(folder), selected = raw)
end

function workspaceUIRemove(session_id::AbstractString, folder_id::AbstractString)
    key = isempty(String(session_id)) ? _workspaceKey(ensureRootChatSession!()) : _workspaceKey(String(session_id))
    removed = removeWorkspaceFolder!(key, String(folder_id))
    return (success = Bool(removed))
end

function workspaceUIToggle(session_id::AbstractString, folder_id::AbstractString, permission::AbstractString)
    key = isempty(String(session_id)) ? _workspaceKey(ensureRootChatSession!()) : _workspaceKey(String(session_id))
    info = toggleWorkspacePermission!(key, String(folder_id), String(permission))
    info === nothing && return (success = false, error = "Folder not found")
    ws = ensureWorkspace!(key)
    folder = folderById(ws, String(folder_id))
    folder === nothing && return (success = true, folder = info)
    return (success = true, folder = folderInfoForUI(folder))
end

function workspaceUISummary(session_id::AbstractString = "")
    key = isempty(String(session_id)) ? _workspaceKey(ensureRootChatSession!()) : _workspaceKey(String(session_id))
    return (success = true, summary = workspaceSummary(key))
end

folderPublic(folder::WorkspaceFolder) = folderInfoPublic(folder)
folderPublic(info::NamedTuple) = info



"Read a file through workspace permissions; used by the file tree session."
function workspaceReadUI(session_id::AbstractString, folder_id::AbstractString, path::AbstractString)
    key = _workspaceKey(session_id)
    ok, out = readWorkspaceFile(key, String(folder_id), String(path); maxBytes = 2_000_000)
    return ok ?
        (success = true, path = String(path), name = basename(String(path)), content = out) :
        (success = false, error = out)
end

"""
    workspaceSearchFilesUI(session_id, query, limit=100)

Search FILE paths (not just folders) across every readable workspace folder.
Returns `(success=true, files=[{folder_id, folder, path, name}, …])` with
relative paths, ready to open via `workspaceReadFile`/`openWorkspaceFile`.
Runs on whatever host the workspace lives on, so it also works over SSH.
"""
function workspaceSearchFilesUI(session_id::AbstractString, query::AbstractString,
                                limit::Integer = 100)
    key = _workspaceKey(String(session_id))
    q = lowercase(strip(String(query)))
    isempty(q) && return (success = true, files = Vector{Any}())
    out = Vector{Any}()
    for info in listWorkspaceFolderInfosPublic(key)
        info.can_read || continue
        ok, files = try
            listWorkspaceFiles(key, info.id; recursive = true, limit = 5000, maxDepth = 12)
        catch err
            @debug "workspace file search walk failed" exception = err
            (false, String[])
        end
        ok || continue
        for rel in files
            occursin(q, lowercase(rel)) || continue
            push!(out, Dict{String,Any}(
                "folder_id" => string(info.id),
                "folder" => String(info.name),
                "path" => String(rel),
                "name" => basename(String(rel))))
            length(out) >= limit && return (success = true, files = out)
        end
    end
    return (success = true, files = out)
end
