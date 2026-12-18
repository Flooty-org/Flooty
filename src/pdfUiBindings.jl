function register_pdf_ui_bindings!(bridge)
    _web_bind_async!(bridge, "flootyNewPdfSession", function (args)
        payload = _workspace_ui_args(args)
        newPdfSessionHandler(
            _workspace_ui_str(payload, :parent_id, _workspace_ui_str(payload, "parent_id")),
            _workspace_ui_str(payload, :path, _workspace_ui_str(payload, "path")),
            _workspace_ui_str(payload, :name, _workspace_ui_str(payload, "name")),
            _workspace_ui_str(payload, :relation, _workspace_ui_str(payload, "relation")))
        JSON.json(UiResult())
    end)

    _web_bind_async!(bridge, "flootyPdfLoadPath", function (args)
        payload = _workspace_ui_args(args)
        sid = _workspace_ui_str(payload, :session_id, _workspace_ui_str(payload, "session_id"))
        path = _workspace_ui_str(payload, :path, _workspace_ui_str(payload, "path"))
        JSON.json(pdfLoadPathHandler(sid, path))
    end)

    _web_bind_async!(bridge, "flootyPdfInteraction", function (args)
        payload = _workspace_ui_args(args)
        sid = _workspace_ui_str(payload, :session_id, _workspace_ui_str(payload, "session_id"))
        kind = _workspace_ui_str(payload, :kind, _workspace_ui_str(payload, "kind"))
        text = _workspace_ui_str(payload, :text, _workspace_ui_str(payload, "text"))
        pdfInteractionTrace!(sid, kind, text)
        JSON.json(UiResult())
    end)

    _web_bind_async!(bridge, "flootyPdfToolResult", function (args)
        payload = _workspace_ui_args(args)
        sid = _workspace_ui_str(payload, :session_id, _workspace_ui_str(payload, "session_id"))
        request = _workspace_ui_str(payload, :request, _workspace_ui_str(payload, "request"))
        tool = _workspace_ui_str(payload, :tool, _workspace_ui_str(payload, "tool"))
        result = _workspace_ui_str(payload, :result, _workspace_ui_str(payload, "result"))
        ok = _workspace_ui_bool(payload, :ok, true)
        pdfToolResultHandler(sid, request, tool, result, ok)
        JSON.json(UiResult())
    end)

    _web_bind_async!(bridge, "flootyPdfSaveCopy", function (args)
        payload = _workspace_ui_args(args)
        sid = _workspace_ui_str(payload, :session_id, _workspace_ui_str(payload, "session_id"))
        name = _workspace_ui_str(payload, :name, _workspace_ui_str(payload, "name"))
        bytes = _workspace_ui_str(payload, :bytes, _workspace_ui_str(payload, "bytes"))
        path = savePdfCopyHandler(sid, name, bytes)
        JSON.json((success = true, path = String(path)))
    end)

    return bridge
end