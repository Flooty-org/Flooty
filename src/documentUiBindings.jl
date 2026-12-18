function add_typst_tab_ui!(bridge, id::AbstractString, name::AbstractString,
                           project_root::AbstractString, editor_id::AbstractString, pdf_id::AbstractString;
                           root_id::AbstractString = "", parent_id::AbstractString = "")
    script = "if (typeof window.flootyAddTypstTab === 'function') " *
             "window.flootyAddTypstTab(\"" * _workspace_ui_escape(String(id)) * "\", \"" *
             _workspace_ui_escape(String(name)) * "\", \"" * _workspace_ui_escape(String(project_root)) *
             "\", \"" * _workspace_ui_escape(String(editor_id)) * "\", \"" *
             _workspace_ui_escape(String(pdf_id)) * "\", \"" * _workspace_ui_escape(String(root_id)) *
             "\", \"" * _workspace_ui_escape(String(parent_id)) * "\");"
    FlootyAbstract.web_eval!(bridge, script)
    return true
end

function add_file_tree_tab_ui!(bridge, id::AbstractString, name::AbstractString;
                               root_id::AbstractString = "", parent_id::AbstractString = "")
    script = "if (typeof window.flootyAddFileTreeTab === 'function') " *
             "window.flootyAddFileTreeTab(\"" * _workspace_ui_escape(String(id)) * "\", \"" *
             _workspace_ui_escape(String(name)) * "\", \"" * _workspace_ui_escape(String(root_id)) *
             "\", \"" * _workspace_ui_escape(String(parent_id)) * "\");"
    FlootyAbstract.web_eval!(bridge, script)
    return true
end

function register_document_ui_bindings!(bridge)
    _web_bind_async!(bridge, "flootyNewTypstSession", function (args)
        payload = _workspace_ui_args(args)
        newTypstSessionHandler(
            _workspace_ui_str(payload, :parent_id, _workspace_ui_str(payload, "parent_id")),
            _workspace_ui_str(payload, :path, _workspace_ui_str(payload, "path")),
            _workspace_ui_str(payload, :name, _workspace_ui_str(payload, "name")),
            _workspace_ui_str(payload, :relation, _workspace_ui_str(payload, "relation")))
        JSON.json(UiResult())
    end)

    _web_bind_async!(bridge, "flootyNewFileTreeSession", function (args)
        payload = _workspace_ui_args(args)
        newFileTreeSessionHandler(
            _workspace_ui_str(payload, :parent_id, _workspace_ui_str(payload, "parent_id")),
            _workspace_ui_str(payload, :folder_id, _workspace_ui_str(payload, "folder_id")),
            _workspace_ui_str(payload, :name, _workspace_ui_str(payload, "name")),
            _workspace_ui_str(payload, :relation, _workspace_ui_str(payload, "relation")))
        JSON.json(UiResult())
    end)

    _web_bind_async!(bridge, "flootyTypstExport", function (args)
        payload = _workspace_ui_args(args)
        sid = _workspace_ui_str(payload, :session, _workspace_ui_str(payload, "session"))
        isempty(sid) && return JSON.json(Dict("ok" => false, "error" => "missing editor session"))
        requested = _workspace_ui_str(payload, :path, _workspace_ui_str(payload, "path"))
        JSON.json(typstExportHandler(sid, requested))
    end)

    _web_bind_async!(bridge, "fileTreeClose", function (args)
        payload = _workspace_ui_args(args)
        sid = _workspace_ui_str(payload, :session_id, _workspace_ui_str(payload, "session_id"))
        isempty(sid) && return JSON.json(UiResult(false, "missing file tree session id"))
        closeFileTreeSession!(sid)
        JSON.json(UiResult())
    end)

    return bridge
end

function _workspace_ui_escape(s::AbstractString)
    replace(String(s),
        '\\' => "\\\\", '"' => "\\\"", '\n' => "\\n",
        '\r' => "\\r", '\t' => "\\t",
        '<' => "\\u003c", '>' => "\\u003e", '&' => "\\u0026")
end