"File tree compound session: an addressable, standalone workspace navigator panel."

function launchFileTreeSession!(parent_id::AbstractString = "";
                                folder_id::AbstractString = "",
                                name::AbstractString = "File tree",
                                relation::AbstractString = "")
    root = ensureRootChatSession!()
    req = String(parent_id)
    mapped = spawnParentId(req, String(relation))
    parent = isempty(mapped) ? nothing : sessionForId(mapped)
    ui_parent = uiParentForSpawn(req, String(relation), mapped)
    sess = registerSession!(FileTreeSession(
        id = "filetree-" * string(uuid4()),
        parent = parent === nothing ? nothing : parent.id,
        folder_id = String(folder_id)))
    if parent isa AbstractSession && !(sess.id in parent.children)
        push!(parent.children, sess.id)
    end
    wv = FlootyPTYLayer.activeTerminalUiWebview()
    if wv !== nothing
        add_file_tree_tab_ui!(FlootyWebViews.WebViewBridge(wv), sess.id, String(name);
                              root_id = root.id,
                              parent_id = String(ui_parent))
        startFileTreeMonitor!(sess, wv)
    end
    return sess
end

newFileTreeSessionHandler(parent_id::AbstractString = "", folder_id::AbstractString = "",
                          name::AbstractString = "File tree", relation::AbstractString = "") =
    launchFileTreeSession!(parent_id; folder_id = folder_id,
                           name = isempty(name) ? "File tree" : name,
                           relation = String(relation))

function startFileTreeMonitor!(sess::FileTreeSession, wv = nothing)
    startChatMonitor!(sess.id; note_key = sess, wv = wv)
    startTrajectoryMonitor!(sess)
    return true
end

function closeFileTreeSession!(session_id::AbstractString)
    sess = sessionForId(String(session_id))
    closeLayerSession!(sess)
    return true
end
