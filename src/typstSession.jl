"Typst compound session: an editor child and a PDF child bound to one project."

using Base64

import FlootyEditor
import FlootyTypst
import FlootyFileTree

const TYPST_COMPILE_TIMERS = Dict{String,Task}()
const TYPST_COMPILE_LOCK = ReentrantLock()

function editorChildPathFor(project::FlootyTypst.TypstProject)
    editorChild = FlootyEditor.editor_session(project.editor_id)
    editorChild.path
end

function projectRootOf(project::FlootyTypst.TypstProject)
    project.project_root
end

function registerTypstChild!(child; parent::AbstractSession)
    registerSession!(child)
    if !(child.id in parent.children)
        push!(parent.children, child.id)
    end
    child
end

# ---- user-edit watcher (typst editor counterpart of the terminal monitor) ---
# JS 'change' events mean USER edits (agent edits go through layer.open, which
# is applyingExternalChange and never reach this path). Each settled pause
# drains into a monitor note the driving agent reads at the top of its next
# turn, like [terminal] notes reach the terminal driver via takeMonitorNotes!.
const EDITOR_TRACE_TIMERS = Dict{String,Task}()
const EDITOR_LAST_TEXT = IdDict{Any,String}()
const EDITOR_TRACE_LOCK = ReentrantLock()

"Line diff between two snapshots, cut on line boundaries (agent-facing)."
function editorEditDigest(oldText::AbstractString, newText::AbstractString)
    old_lines = split(oldText, '\n')
    new_lines = split(newText, '\n')
    n_old, n_new = length(old_lines), length(new_lines)
    p = 1
    while p <= min(n_old, n_new) && old_lines[p] == new_lines[p]
        p += 1
    end
    s = 1
    while s < p ? false : (s <= (n_old - p + 1) && s <= (n_new - p + 1) && old_lines[n_old - s + 1] == new_lines[n_new - s + 1])
        s += 1
    end
    s -= 1  # number of identical lines at the tail
    oldA, oldB = p, n_old - s
    newA, newB = p, n_new - s
    removed = oldB >= oldA ? oldB - oldA + 1 : 0
    added = newB >= newA ? newB - newA + 1 : 0
    (oldStart = oldA, oldEnd = oldB, newStart = newA, newEnd = newB, added = added, removed = removed)
end

function editorEditNote(sess, editor)
    # A child editor's user edits reach the parent BOTH as a live monitor note
    # and as a durable parent trace (status/advice channel for compound sessions).
    note(text) = begin
        pushMonitorNote!(sess, text; source = :editor)
        notifyParentOfChild!(editor, "edit", text; source = :editor)
    end
    lock(EDITOR_TRACE_LOCK) do
        prev = get(EDITOR_LAST_TEXT, sess, "")
        EDITOR_LAST_TEXT[sess] = editor.content
        digest = try
            editorEditDigest(prev, editor.content)
        catch
            return nothing
        end
        if digest === nothing
            return note("user edited the document")
        end
        if prev != editor.content
            removed, added = digest.removed, digest.added
            if removed > 0 && added > 0
                note("user replaced lines $(digest.oldStart)–$(digest.oldEnd) with lines $(digest.newStart)–$(digest.newEnd)")
            elseif removed > 0
                note("user deleted lines $(digest.oldStart)–$(digest.oldEnd)")
            else
                note("user inserted lines $(digest.newStart)–$(digest.newEnd)")
            end
        end
        return nothing
    end
end

"Debounce the user's typing burst into one settled edit episode."
function scheduleEditorEditTrace(project::FlootyTypst.TypstProject)
    sess = sessionForId(project.id)
    sess === nothing && return nothing
    existing = lock(EDITOR_TRACE_LOCK) do
        get(EDITOR_TRACE_TIMERS, project.id, nothing)
    end
    if existing !== nothing && !istaskdone(existing)
        try
            schedule(existing, InterruptException(); error = false)
        catch
        end
    end
    task = @async begin
        try
            sleep(1.2)
            local editor = try
                FlootyEditor.editor_session(project.editor_id)
            catch
                nothing
            end
            editor === nothing || editorEditNote(sess, editor)
        catch err
            @debug "editor edit trace failed" exception = err
        end
    end
    lock(EDITOR_TRACE_LOCK) do
        EDITOR_TRACE_TIMERS[project.id] = task
    end
    return task
end

# Push the compiled PDF bytes into the in-page typst PDF layer. Retries while
# the layer is still mounting (the tab UI eval and the layer mount are async).
function pushPdfBytesToWindow(project::FlootyTypst.TypstProject; wv = nothing, retries::Int = 120)
    pdf = FlootyPDF.pdf_session(project.pdf_id)
    bytes = pdf.bytes
    isempty(bytes) && return false
    wv === nothing && (wv = FlootyPTYLayer.activeTerminalUiWebview())
    wv === nothing && return false
    name = FlootyPTYLayer.escapeJsString(splitext(basename(project.path))[1] * ".pdf")
    b64 = base64encode(bytes)
    script = "(function tryLoad(n){var layer=window.typstPdfLayer;var api=layer&&layer.api&&layer.api();" *
             "if(!api){if(n>0)setTimeout(function(){tryLoad(n-1)},250);return;}" *
             "api.loadBytes(\"" * b64 * "\", \"" * name * "\");})(" * string(retries) * ");"
    FlootyPTYLayer.Webviews.dispatch(wv) do
        FlootyPTYLayer.Webviews.eval!(wv, script)
    end
    return true
end

# A child agent turn can ask the compiler to run in a task; keep one pending
# compile per project rather than racing every keystroke.
function scheduleTypstCompile(project::FlootyTypst.TypstProject; delay_s::Real = 0.45)
    task = lock(TYPST_COMPILE_LOCK) do
        existing = get(TYPST_COMPILE_TIMERS, project.id, nothing)
        if existing !== nothing && !istaskdone(existing)
            try; schedule(existing, InterruptException(); error = false); catch; end
        end
        t = @async begin
            try
                sleep(Float64(delay_s))
                FlootyTypst.save_source!(project)
                FlootyTypst.compile_project!(project)
                wv = FlootyPTYLayer.activeTerminalUiWebview()
                if wv !== nothing
                    try
                        pushPdfBytesToWindow(project; wv = wv)
                    catch err
                        @debug "typst PDF push failed" exception = err
                    end
                    pushAgentEventToWindow(wv,
                        AgentMonitorThinkingEvent(project.id, "typst compile ok"; monitor = :typst))
                end
            catch err
                pushAgentEventToWindow(FlootyPTYLayer.activeTerminalUiWebview(),
                    AgentMonitorThinkingEvent(project.id, "typst compile error: $(err)"; monitor = :typst))
            end
        end
        TYPST_COMPILE_TIMERS[project.id] = t
        t
    end
    return task
end

function launchTypstSession!(parent_id::AbstractString = "";
                             path::AbstractString = "",
                             name::AbstractString = "Typst",
                             relation::AbstractString = "")
    root = ensureRootChatSession!()
    req = String(parent_id)
    mapped = spawnParentId(req, String(relation))
    parent = isempty(mapped) ? nothing : sessionForId(mapped)
    ui_parent = uiParentForSpawn(req, String(relation), mapped)
    rawPath = strip(String(path))
    isempty(rawPath) && (rawPath = pwd())
    rawPath = abspath(expanduser(rawPath))
    isdir(rawPath) || isfile(rawPath) || throw(ArgumentError("typst path not found: $rawPath"))
    project = FlootyTypst.open_typst_project(rawPath; id = "typst-" * string(uuid4()),
                                               parent = parent === nothing ? nothing : parent.id)
    sess = registerSession!(TypstSession(
        id = project.id,
        parent = parent === nothing ? nothing : parent.id,
        path = project.path,
        project_root = project.project_root,
        editor_id = project.editor_id,
        pdf_id = project.pdf_id,
        url = "typst:" * project.id))
    editor = FlootyEditor.editor_session(project.editor_id)
    try
        addWorkspaceFolder!(sess, project.project_root; name = basename(project.project_root))
    catch err
        @debug "Typst workspace grant failed" exception = err
    end
    registerSession!(editor)
    push!(sess.children, editor.id)
    lock(EDITOR_TRACE_LOCK) do
        EDITOR_LAST_TEXT[sess] = editor.content
    end
    pdf = FlootyPDF.pdf_session(project.pdf_id)
    registerSession!(pdf)
    push!(sess.children, pdf.id)
    if parent isa AbstractSession && !(sess.id in parent.children)
        push!(parent.children, sess.id)
    end
    wv = FlootyPTYLayer.activeTerminalUiWebview()
    if wv !== nothing
        linkAndLaunch(wv, sess, editor;
                      root_id = root.id,
                      parent_id = String(ui_parent))
    end
    return sess
end

function linkAndLaunch(wv, sess, editor; root_id::AbstractString, parent_id::AbstractString)
    add_typst_tab_ui!(FlootyWebViews.WebViewBridge(wv), sess.id, "Typst", sess.project_root,
                       sess.editor_id, sess.pdf_id; root_id = root_id, parent_id = parent_id)
    payload = Dict(
        "session" => sess.editor_id,
        "path" => editor.path,
        "projectRoot" => sess.project_root,
        "content" => editor.content
    )
    try
        FlootyPTYLayer.Webviews.dispatch(wv) do
            script = "if (window.editorLayer && typeof window.editorLayer.open === 'function') window.editorLayer.open(\"" * FlootyPTYLayer.escapeJsString(sess.editor_id) *
                     "\", JSON.parse(\"" * FlootyPTYLayer.escapeJsString(JSON.json(payload)) * "\"));"
            FlootyPTYLayer.Webviews.eval!(wv, script)
        end
    catch err
        @debug "Typst editor load failed" exception = err
    end
    project = FlootyTypst.typst_project(sess.id)
    FlootyTypst.compile_project!(project)
    try
        pushPdfBytesToWindow(project; wv = wv)
    catch err
        @debug "typst PDF push on launch failed" exception = err
    end
    return true
end

# The editor knows nothing about its typst project; editor.parent holds the
# launching chat session, NOT the project id (which is the editor id without
# the "-editor" suffix). Resolve the project by scanning the registry.
function projectForEditor(editor::FlootyEditor.EditorSession, session_id::AbstractString)
    editor.parent !== nothing && try
        return FlootyTypst.typst_project(String(editor.parent))
    catch
    end
    suffix = "-editor"
    if endswith(session_id, suffix)
        try
            return FlootyTypst.typst_project(session_id[1:end-length(suffix)])
        catch
        end
    end
    for project in FlootyTypst.typst_projects()
        project.editor_id == session_id && return project
    end
    return nothing
end

function _editor_workspace_folder(editor::FlootyEditor.EditorSession, path::AbstractString)
    ws = ensureWorkspace!(_workspaceKey(editor))
    return find_folder_for_path(ws, String(path))
end

function _write_editor_file!(editor::FlootyEditor.EditorSession, path::AbstractString, content::AbstractString)
    clean = abspath(String(path))
    folder = _editor_workspace_folder(editor, clean)
    if folder !== nothing
        ok, info = workspaceWriteRemote(_workspaceKey(editor), folder.id, clean, String(content))
        return ok ? (true, clean) : (false, String(info))
    end
    try
        write(clean, String(content))
        return (true, clean)
    catch err
        return (false, sprint(showerror, err))
    end
end

function _read_editor_file!(editor::FlootyEditor.EditorSession, path::AbstractString)
    clean = abspath(String(path))
    folder = _editor_workspace_folder(editor, clean)
    if folder !== nothing
        response = workspaceReadUIRemote(_workspaceKey(editor), folder.id, clean)
        if get(response, :success, false)
            return (true, String(get(response, :content, "")))
        end
        return (false, String(get(response, :error, "could not read file")))
    end
    try
        return (true, read(clean, String))
    catch err
        return (false, sprint(showerror, err))
    end
end

function typstExportHandler(session_id::AbstractString, requested_path::AbstractString = "")
    editor = sessionForId(session_id)
    editor isa FlootyEditor.EditorSession ||
        return Dict{String,Any}("ok" => false, "error" => "editor session not found")
    project = projectForEditor(editor, String(session_id))
    project === nothing &&
        return Dict{String,Any}("ok" => false, "error" => "no typst project for this editor")
    requested = strip(String(requested_path))
    output = isempty(requested) ? splitext(String(editor.path))[1] * ".pdf" : requested
    isabspath(output) || (output = joinpath(dirname(project.path), output))
    try
        FlootyTypst.compile_project!(project)
        state = FlootyTypst.pdf_state(FlootyTypst.typst_pdf(project))
        bytes = UInt8.(get(state, "bytes", UInt8[]))
        isempty(bytes) && return Dict{String,Any}("ok" => false, "error" => "no compiled PDF is available")
        if _editor_workspace_folder(editor, output) === nothing
            try mkpath(dirname(output)) catch; end
        end
        ok, info = _write_editor_file!(editor, output, String(bytes))
        ok || return Dict{String,Any}("ok" => false, "error" => String(info))
        return Dict{String,Any}("ok" => true, "path" => output)
    catch err
        return Dict{String,Any}("ok" => false, "error" => sprint(showerror, err))
    end
end

function editorEventHandler(kind::AbstractString, session_id::AbstractString, payload)
    payload isa AbstractString && (payload = try JSON.parse(String(payload)) catch; Dict{String,Any}() end)
    payload isa AbstractDict || (payload = Dict{String,Any}())
    editor = sessionForId(session_id)
    editor isa FlootyEditor.EditorSession || return nothing
    k = lowercase(String(kind))

    if k == "review_comment"
        line = Int(get(payload, :line, get(payload, "line", editor.line)))
        endLine = Int(get(payload, :end_line, get(payload, "end_line", line)))
        body = String(get(payload, :body, get(payload, "body", get(payload, "comment", ""))))
        parentId = String(get(payload, :parent_id, get(payload, "parent_id", "")))
        author = String(get(payload, "author", "user"))
        status = String(get(payload, "status", "open"))
        FlootyEditor.add_review_comment!(editor,
            String(get(payload, :path, get(payload, "path", editor.path))),
            line,
            body;
            end_line = endLine,
            parent_id = parentId,
            author = author,
            status = status)
        return nothing
    elseif k == "resolve_review_comment"
        FlootyEditor.resolve_review_comment!(editor,
            String(get(payload, :id, get(payload, "id", get(payload, "comment_id", "")))))
        return nothing
    elseif k == "close_review_comment"
        FlootyEditor.close_review_comment!(editor,
            String(get(payload, :id, get(payload, "id", get(payload, "comment_id", "")))))
        return nothing
    elseif k == "delete_review_comment"
        FlootyEditor.delete_review_comment!(editor,
            String(get(payload, :id, get(payload, "id", get(payload, "comment_id", "")))))
        return nothing
    end

    project = projectForEditor(editor, String(session_id))
    if k == "change"
        content = String(get(payload, :content, get(payload, "content", "")))
        FlootyEditor.set_content!(editor, content; source = "user")
        project === nothing || scheduleEditorEditTrace(project)
        project === nothing || scheduleTypstCompile(project)
        return nothing
    elseif k == "save"
        content = String(get(payload, :content, get(payload, "content", editor.content)))
        FlootyEditor.set_content!(editor, content; source = "user")
        if project !== nothing
            FlootyTypst.save_source!(project)
            FlootyTypst.compile_project!(project)
            try
                pushPdfBytesToWindow(project)
            catch err
                @debug "typst PDF push on save failed" exception = err
            end
        else
            ok, info = _write_editor_file!(editor, editor.path, content)
            ok || return JSON.json(Dict("success" => false, "error" => String(info)))
        end
        FlootyEditor.mark_saved!(editor; path = editor.path)
        return nothing
    elseif k == "saveas"
        content = String(get(payload, :content, get(payload, "content", editor.content)))
        root = project === nothing ? editor.project_root : dirname(project.path)
        requested = strip(String(get(payload, :path, get(payload, "path", ""))))
        if isempty(requested)
            proposed = joinpath(root, "main.typ")
            i = 1
            while isfile(proposed)
                proposed = joinpath(root, "main-" * string(i) * ".typ")
                i += 1
            end
        else
            proposed = isabspath(requested) ? requested : joinpath(root, requested)
            isdir(proposed) && (proposed = joinpath(proposed, "untitled.txt"))
        end
        FlootyEditor.set_content!(editor, content; source = "user")
        ok, info = _write_editor_file!(editor, proposed, content)
        ok || return JSON.json(Dict("success" => false, "error" => String(info)))
        written = abspath(String(info))
        FlootyEditor.set_file!(editor, written; read_content = false, allow_missing = true)
        trackOpenEditorFile!(written)
        FlootyEditor.set_content!(editor, content; source = "viewer")
        FlootyEditor.mark_saved!(editor; path = written)
        if project !== nothing
            project.path = written
            project.status = "ready"
            FlootyTypst.compile_project!(project)
            try
                pushPdfBytesToWindow(project)
            catch err
                @debug "typst PDF push on save-as failed" exception = err
            end
        end
        return JSON.json(Dict("success" => true, "path" => written))
    elseif k == "open"
        requested = strip(String(get(payload, :path, get(payload, "path", ""))))
        candidate = isabspath(requested) ? requested :
                    joinpath(project === nothing ? editor.project_root : project.project_root, requested)
        trackOpenEditorFile!(candidate)  # before read: remote paths fail local read below
        ok, content = _read_editor_file!(editor, candidate)
        ok || return JSON.json(Dict("success" => false, "error" => String(content)))
        FlootyEditor.set_file!(editor, candidate; read_content = false, allow_missing = true)
        FlootyEditor.set_content!(editor, content; source = "viewer")
        try
            pushEditorDocumentToWindow(FlootyPTYLayer.activeTerminalUiWebview(), editor; saved = true)
        catch err
            @debug "editor open push failed" exception = err
        end
        if project !== nothing && endswith(lowercase(editor.path), ".typ")
            project.path = editor.path
            scheduleTypstCompile(project)
        end
        return nothing
    elseif k == "select"
        # Tab switch: adopt the already-loaded buffer as the active file WITHOUT
        # reading from disk (remote/SSH paths are not readable on this host).
        requested = strip(String(get(payload, :path, get(payload, "path", ""))))
        content = String(get(payload, :content, get(payload, "content", "")))
        if !isempty(requested)
            FlootyEditor.set_file!(editor, requested; read_content = false, allow_missing = true)
            trackOpenEditorFile!(requested)
        end
        FlootyEditor.set_content!(editor, content; source = "viewer")
        return nothing
    elseif k == "selection"
        fromIndex = try Int(get(payload, :from, get(payload, "from", 0))) catch; return nothing; end
        line = try Int(get(payload, :line, get(payload, "line", 1))) catch; 1; end
        FlootyEditor.set_selection!(editor, fromIndex, fromIndex; line = line, column = 1)
        return nothing
    end
    nothing
end

function editorReviewHandler(session_id::AbstractString, requested_path::AbstractString = "")
    editor = sessionForId(session_id)
    editor isa FlootyEditor.EditorSession ||
        return (success = false, error = "editor not found")
    state = FlootyEditor.editor_state(editor)
    path = strip(String(requested_path))
    # Comments are file-scoped: show ONLY the open file's comments. Previously
    # empty-path comments matched every file and an empty request returned the
    # whole session's comments (so a comment lingered when switching files).
    comments = filter(state.review_comments) do comment
        String(comment.path) == path
    end
    return (success = true,
            recent_changes = state.recent_changes,
            review_comments = comments)
end

function editorGitDiffHandler(session_id::AbstractString, path::AbstractString)
    editor = sessionForId(String(session_id))
    editor isa FlootyEditor.EditorSession ||
        return JSON.json(Dict("success" => false, "error" => "editor not found"))
    requested = strip(String(path))
    isempty(requested) && (requested = editor.path)
    clean = abspath(expanduser(requested))
    project = projectForEditor(editor, String(session_id))
    root = project === nothing ? editor.project_root : project.project_root
    repo = _git_root(root)
    repo === nothing && return JSON.json(Dict("success" => false, "error" => "not a git repository"))
    clean = try realpath(clean) catch; clean end
    repo = try realpath(repo) catch; repo end
    startswith(clean, repo * Base.Filesystem.path_separator) ||
        return JSON.json(Dict("success" => false, "error" => "file is outside the git repository"))
    ok, raw = _git_run(repo, ["diff", "--unified=0", "--", relpath(clean, repo)])
    ok || return JSON.json(Dict("success" => false, "error" => strip(String(raw))))
    added = Int[]
    removed = Int[]
    for line in split(String(raw), '\n')
        m = match(r"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@", line)
        m === nothing && continue
        removedStart = parse(Int, m[1])
        removedCount = m[2] === nothing ? 1 : parse(Int, m[2])
        addedStart = parse(Int, m[3])
        addedCount = m[4] === nothing ? 1 : parse(Int, m[4])
        removedCount > 0 && append!(removed, removedStart:removedStart+removedCount-1)
        addedCount > 0 && append!(added, addedStart:addedStart+addedCount-1)
    end
    return JSON.json(Dict("success" => true, "added" => added, "removed" => removed,
                          "repository" => repo))
end

const EDITOR_TREE_MAP = Dict{String,String}()
const EDITOR_TREE_LOCK = ReentrantLock()

function editorTreeFor(session_id, root)
    normalized = normpath(expanduser(String(root)))
    isdir(normalized) || return nothing
    lock(EDITOR_TREE_LOCK) do
        id = get(EDITOR_TREE_MAP, String(session_id), nothing)
        tree = nothing
        if id !== nothing
            try tree = FlootyFileTree.get_tree(id) catch; end
        end
        if tree === nothing
            id = "tree-" * string(session_id)
            tree = FlootyFileTree.create_tree(normalized; id = id, max_depth = 6)
            EDITOR_TREE_MAP[String(session_id)] = tree.id
        elseif tree.path != normalized
            FlootyFileTree.remove_tree!(tree)
            tree = FlootyFileTree.create_tree(normalized; id = id, max_depth = 6)
            EDITOR_TREE_MAP[String(session_id)] = tree.id
        end
        tree
    end
end

function editorTreeEntries(tree)
    [Dict(
        "name" => entry.name,
        "path" => entry.path,
        "isDir" => entry.is_directory,
        "depth" => entry.depth,
        "hidden" => entry.hidden,
        "modified" => Dates.format(entry.modified, "yyyy-mm-ddTHH:MM:SSZ"),
        "expanded" => entry.is_directory && (entry.path in tree.expanded)
    ) for entry in FlootyFileTree.list_tree(tree; include_root = false, refresh = true)]
end

function remoteEditorTreeEntries(nodes, depth::Integer = 0)
    entries = Any[]
    for node in nodes
        path = String(get(node, :path, ""))
        type = String(get(node, :type, ""))
        isDir = type == "directory" || (isempty(type) && !isempty(get(node, :children, Any[])))
        push!(entries, Dict(
            "name" => String(get(node, :name, isempty(path) ? "" : basename(path))),
            "path" => path,
            "isDir" => isDir,
            "depth" => depth,
            "hidden" => false,
            "modified" => "",
            "expanded" => false,
        ))
        isDir || continue
        children = get(node, :children, Any[])
        isempty(children) || append!(entries, remoteEditorTreeEntries(children, depth + 1))
    end
    return entries
end

function editorToggleDirectoryHandler(session_id::AbstractString, root::AbstractString, path::AbstractString)
    tree = editorTreeFor(session_id, root)
    if tree === nothing
        editor = sessionForId(session_id)
        editor isa FlootyEditor.EditorSession || return "[]"
        folder = try
            find_folder_for_path(ensureWorkspace!(_workspaceKey(editor)), root)
        catch
            nothing
        end
        folder === nothing && return "[]"
        response = try
            workspaceFilesUIRemote(_workspaceKey(editor), string(folder.id))
        catch
            nothing
        end
        response === nothing || get(response, :success, false) || return "[]"
        nodes = get(response, :tree, Any[])
        if length(nodes) == 1 && String(get(nodes[1], :path, "")) == String(root)
            nodes = get(nodes[1], :children, Any[])
        end
        return JSON.json(remoteEditorTreeEntries(nodes))
    end
    try
        FlootyFileTree.toggle_directory!(tree, String(path))
    catch err
        @debug "editor expand toggle failed" exception = err
        return "[]"
    end
    JSON.json(editorTreeEntries(tree))
end

function readEditorDocument(session_id::AbstractString, path::AbstractString)
    requested = normpath(expanduser(String(path)))
    isfile(requested) || return JSON.json(Dict("success" => false, "error" => "file not found: $requested"))
    editor = sessionForId(session_id)
    editor isa FlootyEditor.EditorSession || return JSON.json(Dict("success" => false, "error" => "editor not found"))
    project = projectForEditor(editor, String(session_id))
    if project !== nothing
        root = normpath(expanduser(project.project_root))
        startswith(requested * Base.Filesystem.path_separator, root * Base.Filesystem.path_separator) || return JSON.json(Dict("success" => false, "error" => "file is outside the workspace"))
    else
        root = dirname(editor.path)
        startswith(requested * Base.Filesystem.path_separator, root * Base.Filesystem.path_separator) || return JSON.json(Dict("success" => false, "error" => "file is outside the workspace"))
    end
    try
        content = read(requested, String)
        return JSON.json(Dict("success" => true, "path" => requested, "content" => content, "name" => basename(requested)))
    catch err
        return JSON.json(Dict("success" => false, "error" => "could not read file: $err"))
    end
end

function editorFileListHandler(session_id::AbstractString, root::AbstractString)
    editor = sessionForId(session_id)
    editor isa FlootyEditor.EditorSession || return "[]"
    project = projectForEditor(editor, String(session_id))
    base = if !isempty(root)
        normpath(expanduser(String(root)))
    elseif project !== nothing
        project.project_root
    else
        editor.project_root
    end
    if !isdir(base)
        folder = try
            find_folder_for_path(ensureWorkspace!(_workspaceKey(editor)), base)
        catch
            nothing
        end
        if folder !== nothing
            response = try
                workspaceFilesUIRemote(_workspaceKey(editor), string(folder.id))
            catch
                nothing
            end
            if response !== nothing && get(response, :success, false)
                nodes = get(response, :tree, Any[])
                if length(nodes) == 1 && String(get(nodes[1], :path, "")) == String(base)
                    nodes = get(nodes[1], :children, Any[])
                end
                entries = remoteEditorTreeEntries(nodes)
                isempty(entries) || return JSON.json(entries)
            end
        end
        return "[]"
    end
    tree = editorTreeFor(session_id, base)
    entries = tree === nothing ? Any[] : editorTreeEntries(tree)
    JSON.json(entries)
end

newTypstSessionHandler(parent_id::AbstractString = "", path::AbstractString = "",
                       name::AbstractString = "Typst", relation::AbstractString = "") =
    launchTypstSession!(parent_id; path = isempty(path) ? "" : path,
                        name = isempty(name) ? "Typst" : name,
                        relation = String(relation))

function launchEditorSession!(parent_id::AbstractString = "";
                              path::AbstractString = "",
                              name::AbstractString = "Editor",
                              content::AbstractString = "",
                              workspace_key::AbstractString = "",
                              relation::AbstractString = "")
    root = ensureRootChatSession!()
    req = String(parent_id)
    mapped = spawnParentId(req, String(relation))
    parent = isempty(mapped) ? nothing : sessionForId(mapped)
    ui_parent = uiParentForSpawn(req, String(relation), mapped)
    rawPath = strip(String(path))
    if isempty(rawPath)
        rawPath = pwd()
    end
    rawPath = abspath(expanduser(rawPath))
    requested = rawPath
    remoteDir = false
    try
        key = isempty(String(workspace_key)) ?
              _workspaceKey(parent === nothing ? root : parent) : String(workspace_key)
        ws = ensureWorkspace!(key)
        folder = find_folder_for_path(ws, requested)
        folder !== nothing &&
            providerKind(workspaceProviderFor(folder)) === :ssh &&
            requested == folder.path && (remoteDir = true)
    catch
    end
    project_root = isdir(requested) || remoteDir ? requested : dirname(requested)
    session_path = isdir(requested) || remoteDir ? "" : requested
    editor = FlootyEditor.open_editor(session_path;
        id = "editor-" * string(uuid4()),
        parent = parent === nothing ? nothing : parent.id,
        project_root = project_root,
        allow_missing = true)
    if !isempty(strip(String(content)))
        FlootyEditor.set_content!(editor, String(content); source = "viewer")
        FlootyEditor.mark_saved!(editor; path = editor.path)
    end
    registerSession!(editor)
    if !isempty(String(editor.path))
        trackOpenEditorFile!(String(editor.path))
    end
    if parent isa AbstractSession && !(editor.id in parent.children)
        push!(parent.children, editor.id)
    end
    if parent isa CompoundSession
        try
            key = _workspaceKey(parent)
            ws = ensureWorkspace!(key)
            if isempty(ws.folder_order) && isdir(project_root)
                _setWorkspaceRoot!(key, project_root; pinned = false)
            end
        catch err
            @debug "editor nested workspace root failed" exception = err
        end
    end
    wv = FlootyPTYLayer.activeTerminalUiWebview()
    if wv !== nothing
        FlootyEditor.add_editor_tab_ui!(FlootyWebViews.WebViewBridge(wv), editor.id,
            isempty(name) ? "Editor" : String(name), editor.id;
            root_id = root.id,
            parent_id = String(ui_parent))
        payload = Dict(
            "session" => editor.id,
            "path" => editor.path,
            "projectRoot" => editor.project_root,
            "content" => editor.content
        )
        try
            FlootyPTYLayer.Webviews.dispatch(wv) do
                script = "if (window.editorLayer && typeof window.editorLayer.open === 'function') window.editorLayer.open(\"" *
                         FlootyPTYLayer.escapeJsString(editor.id) *
                         "\", JSON.parse(\"" * FlootyPTYLayer.escapeJsString(JSON.json(payload)) * "\"));"
                FlootyPTYLayer.Webviews.eval!(wv, script)
            end
        catch err
            @debug "Editor load failed" exception = err
        end
    end
    return true
end

newEditorSessionHandler(parent_id::AbstractString = "", path::AbstractString = "",
                        name::AbstractString = "Editor", content::AbstractString = "",
                        relation::AbstractString = "") =
    launchEditorSession!(parent_id; path = isempty(path) ? "" : path,
                         name = isempty(name) ? "Editor" : name,
                         content = content, relation = String(relation))

"""
    switchEditorTabInWindow(path) -> Bool

Ask the live code editor (if any) to activate the tab for `path`. Runs on the
UI thread via dispatch so the browser DOM is touched only there.
"""
function switchEditorTabInWindow(path::AbstractString)::Bool
    wv = FlootyPTYLayer.activeTerminalUiWebview()
    wv === nothing && return false
    script = "if (window.editorLayer && typeof window.editorLayer.api === 'function') { " *
             "var a = window.editorLayer.api(); if (a && typeof a.switchTab === 'function') " *
             "a.switchTab(" * JSON.json(String(path)) * "); }"
    try
        FlootyPTYLayer.Webviews.dispatch(wv) do
            FlootyPTYLayer.Webviews.eval!(wv, script)
        end
        return true
    catch err
        @debug "editor tab switch push failed" exception = err
        return false
    end
end

"Content grep across the editor session's workspace folders (for the command palette/agent)."
function editorGrepHandler(session_id::AbstractString, query::AbstractString)
    editor = sessionForId(String(session_id))
    editor === nothing && return Dict("success" => false, "error" => "editor not found", "matches" => Any[])
    q = strip(String(query))
    isempty(q) && return Dict("success" => true, "matches" => Any[])
    key = _workspaceKey(editor)
    # Remote SSH workspaces live on the other host: ask its bridge to grep
    # (cached/background there) before falling back to local paths.
    out = Any[]
    sid = String(session_id)
    resp = try
        remoteWorkspaceCall(sid, "workspaceSearchFiles", Dict("query" => q))
    catch err
        @debug "editor remote grep failed" exception = err
        nothing
    end
    if resp === nothing
        fallback = LAST_REMOTE_WORKSPACE_ID[]
        if !isempty(fallback)
            resp = try
                remoteWorkspaceCall(fallback, "workspaceSearchFiles", Dict("query" => q))
            catch err
                @debug "editor remote grep fallback failed" exception = err
                nothing
            end
        end
    end
    if resp !== nothing
        for f in get(resp, "files", Any[])
            f isa AbstractDict || continue
            file = String(get(f, "file", get(f, "path", "")))
            isempty(file) || push!(out, Dict("folder_id" => String(get(f, "folder_id", "")), "file" => file))
        end
        return Dict("success" => true, "matches" => out)
    end
    ok, matches = searchWorkspaceFiles(key, q, nothing; maxResults = 40)
    out = [Dict("folder_id" => String(get(m, "folder_id", "")), "file" => String(get(m, "file", ""))) for m in matches]
    # Fallback: the editor's project root may not be a granted workspace folder.
    # Grep it directly (pruned) so the palette can still find code in the editor.
    if isempty(out)
        root = String(editor.project_root)
        if !isempty(root) && isdir(root)
            needle = lowercase(q)
            try
                for (dir, dirs, files) in walkdir(root)
                    filter!(d -> !startswith(d, ".") && d != "node_modules" && d != ".git" && d != "dist" && d != "build", dirs)
                    for f in files
                        target = joinpath(dir, f)
                        try
                            filesize(target) > 262144 && continue
                            occursin(needle, lowercase(read(target, String))) || continue
                            push!(out, Dict("folder_id" => "", "file" => relpath(target, root)))
                            length(out) >= 40 && return Dict("success" => true, "matches" => out)
                        catch
                        end
                    end
                end
            catch err
                @debug "editor project-root grep failed" exception = err
            end
        end
    end
    Dict("success" => true, "matches" => out)
end
