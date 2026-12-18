function _session_ui_idle(payload)
    v = get(payload, :idle_ms, get(payload, "idle_ms", 0))
    return try Float64(v) / 1000.0 catch; 0.0 end
end

function register_chat_ui_bindings!(bridge, ui)
    _web_bind_async!(bridge, "flootyNewChildChat", function (args)
        payload = _workspace_ui_args(args)
        newChatSessionHandler(
            _workspace_ui_str(payload, :parent_id, _workspace_ui_str(payload, "parent_id")),
            _workspace_ui_str(payload, :name, _workspace_ui_str(payload, "name")),
            false,
            _workspace_ui_str(payload, :relation, _workspace_ui_str(payload, "relation")))
        JSON.json(UiResult())
    end)

    _web_bind_async!(bridge, "flootyNewRootChat", function (args)
        payload = _workspace_ui_args(args)
        newChatSessionHandler("", _workspace_ui_str(payload, :name, _workspace_ui_str(payload, "name")), true)
        JSON.json(UiResult())
    end)

    _web_bind_async!(bridge, "flootyCloseSession", function (args)
        payload = _workspace_ui_args(args)
        sid = _workspace_ui_str(payload, :session_id, _workspace_ui_str(payload, "session_id"))
        isempty(sid) && return JSON.json(UiResult(false, "missing session_id"))
        sess = sessionForId(sid)
        if sess === nothing
            # Page-side editor sessions may be known only to FlootyEditor.
            try
                ed = FlootyEditor.editor_session(sid)
                ed !== nothing && FlootyEditor.close_editor!(ed)
            catch
            end
            return JSON.json(UiResult(true))
        end
        closed = String[]
        collectSessionSubtreeIds!(sess, closed)
        Threads.@spawn begin
            while Threads.threadid() == 1
                sleep(0.001)
            end
            try
                closeSessionSubtree!(sess, String[])
            catch err
                @debug "flootyCloseSession teardown failed" exception = err
            end
        end
        for cid in closed
            try
                FlootyPTYLayer.Webviews.dispatch(ui.wv) do
                    FlootyPTYLayer.Webviews.eval!(ui.wv,
                        "if (typeof removeSessionTab === 'function') removeSessionTab(" *
                        JSON.json(cid) * ");")
                end
            catch
            end
        end
        JSON.json((success = true, closed = closed))
    end)

    _web_bind_async!(bridge, "flootyCloseChat", function (args)
        payload = _workspace_ui_args(args)
        sid = _workspace_ui_str(payload, :session_id, _workspace_ui_str(payload, "session_id"))
        isempty(sid) && return JSON.json(UiResult(false, "missing session_id"))
        closed = closeChatSession!(sid)
        JSON.json((success = true, closed = closed))
    end)

    _web_bind_async!(bridge, "flootyChatInteraction", function (args)
        payload = _workspace_ui_args(args)
        sid = _workspace_ui_str(payload, :session_id, _workspace_ui_str(payload, "session_id"))
        kind = _workspace_ui_str(payload, :kind, _workspace_ui_str(payload, "kind"))
        text = _workspace_ui_str(payload, :text, _workspace_ui_str(payload, "text"))
        (isempty(sid) || isempty(kind)) && return JSON.json(UiResult(false, "missing session_id or kind"))
        chatInteractionTrace!(sid, kind, text, _session_ui_idle(payload))
        JSON.json(UiResult())
    end)

    _web_bind_async!(bridge, "flootyAssistSubmit", function (args)
        payload = _workspace_ui_args(args)
        text = _workspace_ui_str(payload, :text, _workspace_ui_str(payload, "text"))
        isempty(strip(text)) && return JSON.json(UiResult(false, "empty assist prompt"))
        chatSid = _workspace_ui_str(payload, :session_id, _workspace_ui_str(payload, "session_id"))
        terminalSessionId = _workspace_ui_str(payload, :terminal_session_id,
            _workspace_ui_str(payload, "terminal_session_id"))
        tab = _workspace_ui_str(payload, :tab, _workspace_ui_str(payload, "tab"))
        selection = _workspace_ui_str(payload, :pdf_selection, _workspace_ui_str(payload, "pdf_selection"))
        if !isempty(chatSid)
            chatSessionTurn!(ui.wv, text, tab, chatSid, selection)
            return JSON.json(UiResult())
        end
        sid = FlootyAbstract.ui_resolve_session_id(ui, terminalSessionId)
        if isempty(sid)
            chatSessionTurn!(ui.wv, text, tab, "", selection)
            return JSON.json(UiResult())
        end
        FlootyAbstract.ui_push_assist!(ui, sid, text)
        FlootyAbstract.ui_apply_ownership!(ui, :resume, sid)
        FlootyAbstract.ui_push_feedback!(ui, "Assist", strip(text), "info"; session_id = sid)
        JSON.json(UiResult())
    end)

    _web_bind_async!(bridge, "flootyInterruptDriver", function (args)
        payload = _workspace_ui_args(args)
        terminalSessionId = _workspace_ui_str(payload, :terminal_session_id,
            _workspace_ui_str(payload, "terminal_session_id"))
        sid = FlootyAbstract.ui_resolve_session_id(ui, terminalSessionId)
        JSON.json(interruptDriverForSessionId(sid))
    end)

    return bridge
end

function register_browser_ui_bindings!(bridge)
    _web_bind_async!(bridge, "flootyNewBrowserSession", function (args)
        payload = _workspace_ui_args(args)
        newBrowserSessionHandler(
            _workspace_ui_str(payload, :parent_id, _workspace_ui_str(payload, "parent_id")),
            _workspace_ui_str(payload, :url, _workspace_ui_str(payload, "url")),
            _workspace_ui_str(payload, :name, _workspace_ui_str(payload, "name")),
            _workspace_ui_str(payload, :relation, _workspace_ui_str(payload, "relation")))
        JSON.json(UiResult())
    end)

    _web_bind_async!(bridge, "flootyBrowserNavigate", function (args)
        payload = _workspace_ui_args(args)
        sid = _workspace_ui_str(payload, :session_id, _workspace_ui_str(payload, "session_id"))
        url = _workspace_ui_str(payload, :url, _workspace_ui_str(payload, "url"))
        navigateBrowserWindow!(sid, url)
        browserNavigateHandler(sid, url)
        JSON.json(UiResult())
    end)

    return bridge
end

function register_model_ui_bindings!(bridge)
    _web_bind_async!(bridge, "flootyMonitorsState", function (args)
        JSON.json(Dict("enabled" => monitorsEnabled()))
    end)
    _web_bind_async!(bridge, "flootyToggleMonitors", function (args)
        payload = _workspace_ui_args(args)
        enabled = _workspace_ui_bool(payload, :enabled, _workspace_ui_bool(payload, "enabled", true))
        setMonitorsEnabled!(enabled)
        JSON.json(Dict("success" => true, "enabled" => monitorsEnabled()))
    end)
    _web_bind_async!(bridge, "flootyModelUnload", function (args)
        payload = _workspace_ui_args(args)
        save = _workspace_ui_bool(payload, :save, _workspace_ui_bool(payload, "save", true))
        result = try
            _coreRequest("POST", "/control/unload"; body = Dict("save" => save))
        catch err
            @debug "model unload failed" exception = err
            return JSON.json(Dict("success" => false, "error" => sprint(showerror, err)))
        end
        JSON.json(Dict("success" => get(result, "success", true),
                       "unloaded" => get(result, "unloaded", Any[]),
                       "loaded" => get(result, "loaded", nothing)))
    end)
    bridge
end

register_session_ui_bindings!(bridge, ui) = begin
    register_chat_ui_bindings!(bridge, ui)
    register_browser_ui_bindings!(bridge)
    bridge
end