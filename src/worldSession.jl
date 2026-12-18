mutable struct CanvasSession <: AbstractSessionLayer
    id::String
    parent::Union{Nothing,String}
    children::Vector{String}
    path::String
    name::String
    url::String
    status::String
    interfaces::Vector{Symbol}
    layout::Symbol
    created_at::Float64
    visualizer::Any
    task::Union{Nothing,Task}
    server_proc::Union{Nothing,Base.Process}
    server_portfile::String
    chat_id::String
    renderer::Symbol
    project::String
    entry::String
end

const WorldSession = CanvasSession
const ACTIVE_WORLD_TARGETS = Ref{Union{Nothing,CanvasSession}}(nothing)

function launchCanvasSession!(parent_id::AbstractString = "";
                              path::AbstractString = "",
                              name::AbstractString = "Canvas",
                              renderer::Symbol = :canvas,
                              project::AbstractString = "",
                              entry::AbstractString = "",
                              relation::AbstractString = "")
    root = ensureRootChatSession!()
    req = String(parent_id)
    mapped = spawnParentId(req, String(relation))
    parent = isempty(mapped) ? nothing : sessionForId(mapped)
    project_name = renderer === :world ? "FlootyWorld" :
                   renderer === :targets ? "FlootyWorldTargets" :
                   renderer === :space ? "FlootyContextSpace" : "FlootyCanvas"
    env_name = renderer === :world ? "FLOOTY_WORLD_PROJECT" :
               renderer === :targets ? "FLOOTY_WORLD_TARGETS_PROJECT" :
               renderer === :space ? "FLOOTY_CONTEXT_SPACE_PROJECT" : "FLOOTY_CANVAS_PROJECT"
    fallback_project = joinpath(homedir(), ".julia", "dev", project_name)
    default_project = get(ENV, env_name, fallback_project)
    project = isempty(project) ? default_project : String(project)
    portfile = joinpath(tempdir(), "flooty-canvas-" * string(uuid4()) * ".port")
    canvas = CanvasSession("canvas-" * string(uuid4()),
        parent === nothing ? nothing : parent.id,
        String[], String(path), isempty(name) ? "Canvas" : String(name),
        "canvas:canvas", "starting", Symbol[:canvas, :chat], :document, time(),
        nothing, nothing, nothing, portfile, "", renderer, project, String(entry))
    registerSession!(canvas)
    parent isa AbstractSession && !(canvas.id in parent.children) && push!(parent.children, canvas.id)
    chat_kind = renderer === :world ? :world : renderer === :targets ? :targets :
                renderer === :space ? :chat : :canvas
    chat = registerSession!(ChatSession(parent = canvas.id, layout = :chat, kind = chat_kind))
    canvas.chat_id = chat.id
    push!(canvas.children, chat.id)

    if !isdir(project)
        canvas.status = "error"
        canvas.url = "canvas:" * canvas.id
        return canvas
    end
    script = if isempty(entry)
        if renderer === :world
            "using FlootyWorld; FlootyWorld.serve_scene!($(repr(String(path))); port = 0, portfile = $(repr(portfile)))"
        elseif renderer === :targets
            "using FlootyWorldTargets; FlootyWorldTargets.serve_default_targets!(port = 0, portfile = $(repr(portfile)))"
        elseif renderer === :space
            "using FlootyContextSpace; FlootyContextSpace.serve_default_space!(port = 0, portfile = $(repr(portfile)))"
        else
            "using FlootyCanvas; FlootyCanvas.serve_default!(port = 0, portfile = $(repr(portfile)))"
        end
    else
        replace(String(entry), "@PORTFILE@" => repr(portfile), "@PATH@" => repr(String(path)))
    end
    proc = run(pipeline(`julia --project=$project -e $script`, stdout = devnull, stderr = devnull); wait = false)
    canvas.server_proc = proc
    # A cold Julia server boot can take many seconds. Wait for the portfile and
    # show the panel OFF the UI thread so creating a world/canvas session never
    # freezes the window; the binding returns immediately (status "starting").
    Threads.@spawn try
        for _ in 1:600
            isfile(portfile) && break
            sleep(0.1)
        end
        if isfile(portfile)
            port = try parse(Int, strip(read(portfile, String))) catch; 0 end
            port > 0 ? (canvas.url = "http://127.0.0.1:$(port)/") : (canvas.url = "canvas:" * canvas.id)
        else
            canvas.url = "canvas:" * canvas.id
        end
        canvas.status = startswith(canvas.url, "http://") ? "ready" : "error"
        wv = FlootyPTYLayer.activeTerminalUiWebview()
        if wv !== nothing && startswith(canvas.url, "http://")
            FlootyPTYLayer.addChatTabUi(wv, chat.id, "Canvas Chat";
                                        root_id = root.id, parent_id = canvas.id)
            script = "window.showWorldPanel && window.showWorldPanel(" *
                     JSON.json(canvas.id) * ", " * JSON.json(canvas.url) * ", " *
                     JSON.json(chat.id) * ")"
            FlootyPTYLayer.Webviews.dispatch(wv) do
                try
                    FlootyPTYLayer.Webviews.eval!(wv, script)
                catch err
                    @debug "canvas panel failed" exception = err
                end
            end
        end
    catch err
        @debug "canvas launch failed" exception = err
        canvas.status = "error"
    end
    return canvas
end

function launchWorldSession!(parent_id::AbstractString = "";
                             path::AbstractString = "",
                             name::AbstractString = "World",
                             relation::AbstractString = "")
    return launchCanvasSession!(parent_id; path = path, name = name,
                                renderer = :world, relation = String(relation))
end

function start_world_session!(session::WorldSession)
    session.server_proc === nothing && return false
    return true
end

function close_world_session!(session::WorldSession)
    if ACTIVE_WORLD_TARGETS[] === session
        ACTIVE_WORLD_TARGETS[] = nothing
        wv = FlootyPTYLayer.activeTerminalUiWebview()
        wv !== nothing && FlootyPTYLayer.Webviews.dispatch(wv) do
            try; FlootyPTYLayer.Webviews.eval!(wv, "window.flootyStopWorldPaneCapture && window.flootyStopWorldPaneCapture();"); catch; end
        end
    end
    isempty(session.chat_id) || try closeChatSession!(session.chat_id) catch; end
    if session.server_proc !== nothing
        try; Base.kill(session.server_proc); catch; end
    end
    isempty(session.server_portfile) || try rm(session.server_portfile; force = true) catch; end
    wv = FlootyPTYLayer.activeTerminalUiWebview()
    if wv !== nothing
        FlootyPTYLayer.Webviews.dispatch(wv) do
            try; FlootyPTYLayer.Webviews.eval!(wv, "window.hideWorldPanel && window.hideWorldPanel();"); catch; end
        end
    end
    session.status = "closed"
    return session
end

function register_world_layer!()
    open_layer!(; id = "canvas", path = "", name = "Canvas", kwargs...) =
        launchCanvasSession!(""; path = String(path), name = String(name), kwargs...)
    run_command!(sess, command::Symbol, payload) = begin
        command == :start && return start_world_session!(sess)
        command == :close && return close_world_session!(sess)
        return sess
    end
    register_session_layer!(SessionLayerDescriptor(
        :canvas, "Canvas", :document, [:chat, :attach, :command, :close, :monitor, :url, :parent_link, :split],
        sess -> sess isa CanvasSession,
        open_layer!,
        (sess, target) -> sess,
        run_command!,
        sess -> close_world_session!(sess),
        "/world/", sess -> String(sess.url),
        nothing))
end

const WORLD_COMPLETE = Ref{Union{Nothing,Function}}(nothing)
const CANVAS_COMPLETE = Ref{Union{Nothing,Function}}(nothing)
const TARGETS_COMPLETE = Ref{Union{Nothing,Function}}(nothing)

const WORLD_SYSTEM_PROMPT = """
You are Flooty World, an AI assistant that edits a live 3D scene rendered with WGPUgfx.
Reply with EXACTLY ONE JSON object and no other text.
To add an object:
{"action":"add","shape":"cube|sphere|cylinder|cone|torus|plane","name":"short_name","position":[x,y,z],"scale":1.0,"color":[r,g,b,a]}
To clear the scene:
{"action":"clear"}
To list objects:
{"action":"list"}
To move/aim the camera:
{"action":"camera","preset":"front|back|left|right|top|iso","eye":[x,y,z],"target":[x,y,z],"up":[x,y,z],"fov":60,"projection":"perspective|ortho"}
To answer without changing the scene:
{"action":"reply","reply":"..."}
Coordinates are Y-up. The default camera looks at the origin. Keep positions roughly in -5..5.
"""

function worldCommand!(world::WorldSession, payload::AbstractDict)
    startswith(world.url, "http://") || return (false, "world server is not running")
    try
        resp = HTTP.post(world.url * "command";
                         body = JSON.json(payload),
                         headers = ["Content-Type" => "application/json"])
        obj = JSON.parse(String(resp.body); dicttype = Dict{String,Any})
        return (Bool(get(obj, "ok", false)), String(get(obj, "detail", "")))
    catch err
        return (false, sprint(showerror, err))
    end
end

function worldChatTurn!(chat::ChatSession, wv, text::AbstractString, tab::AbstractString = "")
    world = chat.parent === nothing ? nothing : try sessionForId(chat.parent) catch; nothing end
    world isa WorldSession || return false
    clean = strip(String(text))
    isempty(clean) && return false
    conv = conversationOf(chat)
    recordTask!(conv, clean)
    cfg = try
        sessionModelConfig(chat)
    catch
        AGENT_CONFIG[]
    end
    conv.model = cfg.actorModel
    wv === nothing || pushAgentEventToWindow(wv, AgentProgressEvent(chat.id, "thinking…"))
    fn = WORLD_COMPLETE[] === nothing ? makeCompleteFn(cfg, cfg.actorModel) : WORLD_COMPLETE[]
    msgs = OllamaMessage[OllamaMessage(role = "system", content = WORLD_SYSTEM_PROMPT)]
    append!(msgs, conversationContext(conv))
    reply = try
        fn(msgs)
    catch err
        detail = "Model error: " * sprint(showerror, err)
        ev = AgentTextEvent(chat.id, detail)
        recordAgentEvent!(conv, ev)
        wv === nothing || pushAgentEventToWindow(wv, ev)
        wv === nothing || pushAgentEventToWindow(wv, AgentProgressEvent(chat.id, ""))
        return false
    end
    raw = stripThinking(reply)
    act = extractActionJson(raw)
    if act !== nothing
        kind = lowercase(String(get(act, "action", "")))
        if kind in ("add", "clear", "list", "camera")
            payload = Dict{String,Any}("action" => kind)
            kind == "add" && merge!(payload, Dict{String,Any}(
                "shape" => lowercase(String(get(act, "shape", "cube"))),
                "name" => String(get(act, "name", "")),
                "position" => get(act, "position", [0, 0, 0]),
                "scale" => get(act, "scale", 1.0),
                "color" => get(act, "color", [0.6, 0.7, 0.8, 1.0]),
            ))
            kind == "camera" && for key in
                ("preset", "eye", "target", "lookAt", "up", "fov", "projection", "scale", "nearPlane", "farPlane")
                haskey(act, key) && (payload[key] = act[key])
            end
            ok, detail = worldCommand!(world, payload)
            shown = if ok
                kind == "add" ? detail :
                kind == "clear" ? "Scene cleared." :
                kind == "camera" ? "Camera updated." : detail
            else
                "Could not " * kind * ": " * detail
            end
            ev = AgentTextEvent(chat.id, shown)
            recordAgentEvent!(conv, ev)
            wv === nothing || pushAgentEventToWindow(wv, ev)
            wv === nothing || pushAgentEventToWindow(wv, AgentProgressEvent(chat.id, ""))
            return ok
        elseif kind == "reply"
            shown = String(get(act, "reply", get(act, "text", "")))
            isempty(strip(shown)) || begin
                ev = AgentTextEvent(chat.id, shown)
                recordAgentEvent!(conv, ev)
                wv === nothing || pushAgentEventToWindow(wv, ev)
                wv === nothing || pushAgentEventToWindow(wv, AgentProgressEvent(chat.id, ""))
                return true
            end
        end
    end
    shown = strip(stripProviderMarkup(raw))
    isempty(shown) && (shown = "No reply.")
    ev = AgentTextEvent(chat.id, shown)
    recordAgentEvent!(conv, ev)
    wv === nothing || pushAgentEventToWindow(wv, ev)
    wv === nothing || pushAgentEventToWindow(wv, AgentProgressEvent(chat.id, ""))
    return true
end

function worldChatTurn!(world::WorldSession, text::AbstractString)
    isempty(world.chat_id) && return false
    chat = try sessionForId(world.chat_id) catch; nothing end
    chat isa ChatSession || return false
    return worldChatTurn!(chat, activeTerminalUiWebview(), text, "")
end

const CANVAS_SYSTEM_PROMPT = """
You are Flooty, driving a renderer-independent canvas session. Reply with EXACTLY ONE JSON object and no prose.
Preferred form:
{"action":"canvas","commands":[{"op":"create_node","id":"name","kind":"rect|ellipse|circle|text|line|path|group|sphere|box|camera|light","props":{},"transform":{"position":[x,y,z]},"parent":null}]}
Simple forms are also valid:
{"action":"clear"}
{"action":"add","shape":"rect|circle|text|line|sphere|cube","name":"short_id","position":[x,y,z],"color":"#ff0000","props":{}}
{"action":"camera","eye":[x,y,z],"target":[x,y,z],"fov":60}
{"action":"list"}
{"action":"reply","reply":"..."}
Other ops: update_node, delete_node, set_property, set_transform, set_visible, set_background, set_camera, set_mode, timeline_set, seek, play, pause, track_add, clip_add, render.
Modes: set_mode with mode = 2d, 3d, or both (both shows 3D scene with 2D UI overlay).
2D props include width, height, fill, stroke, strokeWidth, radius, text, fontSize, color, points.
3D props include radius, color, width, height, path, fov, eye, target.
Use short ids and explicit positions.
"""


_world_dict(value) = value isa AbstractDict ? Dict{String,Any}(string(k) => v for (k, v) in value) : Dict{String,Any}()

function canvasState(canvas::CanvasSession)
    startswith(canvas.url, "http://") || return Dict{String,Any}()
    try
        resp = HTTP.get(canvas.url * "state")
        return JSON.parse(String(resp.body); dicttype = Dict{String,Any})
    catch
        return Dict{String,Any}()
    end
end

function canvasCommand!(canvas::CanvasSession, payload::AbstractDict)
    startswith(canvas.url, "http://") || return Dict("ok" => false, "detail" => "canvas server is not running")
    try
        resp = HTTP.post(canvas.url * "command";
                         body = JSON.json(payload),
                         headers = ["Content-Type" => "application/json"])
        obj = JSON.parse(String(resp.body); dicttype = Dict{String,Any})
        return obj isa AbstractDict ? Dict{String,Any}(String(k) => v for (k, v) in obj) : Dict("ok" => true)
    catch err
        return Dict("ok" => false, "detail" => sprint(showerror, err))
    end
end

function _canvas_kind_for_shape(shape::AbstractString, state::AbstractDict)
    s = lowercase(strip(String(shape)))
    camera = get(state, "camera", Dict{String,Any}())
    mode = lowercase(String(get(camera, "mode", "2d")))
    if mode == "3d"
        return s
    end
    if s in ("cube", "box", "rect", "rectangle", "plane")
        return "rect"
    elseif s in ("sphere", "ball", "cylinder", "cone", "torus", "circle", "ellipse")
        return s in ("cylinder", "cone", "torus") ? "ellipse" : "circle"
    elseif s in ("text", "label")
        return "text"
    elseif s == "line"
        return "line"
    elseif s == "path"
        return "path"
    elseif s in ("camera", "light", "group")
        return "group"
    end
    return "rect"
end

function _canvas_props(payload::AbstractDict)
    props = Dict{String,Any}()
    haskey(payload, "props") && merge!(props, Dict{String,Any}(string(k) => v for (k, v) in payload["props"]))
    for key in ("color", "fill", "text", "width", "height", "radius", "fontSize", "fontFamily", "stroke", "strokeWidth")
        haskey(payload, key) && (props[key] = payload[key])
    end
    return props
end

function _canvas_commands(reply::AbstractString, state::AbstractDict = Dict{String,Any}())
    raw = strip(stripProviderMarkup(stripThinking(reply)))
    parsed = try JSON.parse(raw) catch; nothing end
    parsed isa AbstractVector && return [c for c in parsed if c isa AbstractDict]
    if parsed isa AbstractDict
        if haskey(parsed, "commands") && parsed["commands"] isa AbstractVector
            return [c for c in parsed["commands"] if c isa AbstractDict]
        end
        action = lowercase(String(get(parsed, "action", "")))
        if action == "canvas" && haskey(parsed, "commands")
            cmds = parsed["commands"]
            cmds isa AbstractVector && return [c for c in cmds if c isa AbstractDict]
        elseif action == "clear"
            return [Dict{String,Any}("op" => "clear")]
        elseif action == "add"
            shape = String(get(parsed, "shape", get(parsed, "kind", "rect")))
            id = strip(String(get(parsed, "name", "")))
            isempty(id) && (id = string("node-", replace(string(uuid4()), "-" => "")[1:8]))
            id = replace(id, r"[^A-Za-z0-9_-]" => "-")
            transform = Dict{String,Any}()
            if haskey(parsed, "transform") && parsed["transform"] isa AbstractDict
                merge!(transform, Dict{String,Any}(string(k) => v for (k, v) in parsed["transform"]))
            else
                haskey(parsed, "position") && (transform["position"] = parsed["position"])
                haskey(parsed, "scale") && (transform["scale"] = parsed["scale"])
                haskey(parsed, "rotation") && (transform["rotation"] = parsed["rotation"])
            end
            return [Dict{String,Any}(
                "op" => "create_node",
                "id" => id,
                "kind" => _canvas_kind_for_shape(shape, state),
                "props" => _canvas_props(parsed),
                "transform" => transform,
            )]
        elseif action == "camera"
            cam = Dict{String,Any}()
            for key in ("eye", "target", "lookAt", "up", "fov", "projection", "mode")
                haskey(parsed, key) && (cam[key] = parsed[key])
            end
            return [Dict{String,Any}("op" => "set_camera", "camera" => cam)]
        elseif action == "list"
            return ("list" => state)
        elseif action == "reply"
            body = String(get(parsed, "reply", get(parsed, "text", "")))
            isempty(strip(body)) || return ("reply" => body)
        end
        if haskey(parsed, "op")
            return [Dict{String,Any}(String(k) => v for (k, v) in parsed)]
        end
        body = String(get(parsed, "reply", get(parsed, "text", "")))
        isempty(strip(body)) || return ("reply" => body)
    end
    return nothing
end

function canvasChatTurn!(chat::ChatSession, wv, text::AbstractString, tab::AbstractString = "")
    canvas = chat.parent === nothing ? nothing : try sessionForId(chat.parent) catch; nothing end
    canvas isa CanvasSession || return false
    clean = strip(String(text))
    isempty(clean) && return false
    conv = conversationOf(chat)
    recordTask!(conv, clean)
    cfg = try
        sessionModelConfig(chat)
    catch
        AGENT_CONFIG[]
    end
    conv.model = cfg.actorModel
    wv === nothing || pushAgentEventToWindow(wv, AgentProgressEvent(chat.id, "thinking…"))
    fn = CANVAS_COMPLETE[] === nothing ? makeCompleteFn(cfg, cfg.actorModel) : CANVAS_COMPLETE[]
    state = canvasState(canvas)
    summary = Dict{String,Any}(
        "version" => get(state, "version", 0),
        "nodes" => [Dict("id" => get(n, "id", ""), "kind" => get(n, "kind", ""))
                    for n in get(state, "nodes", Any[]) if n isa AbstractDict],
        "timeline" => get(state, "timeline", Dict()),
    )
    msgs = OllamaMessage[
        OllamaMessage(role = "system", content = CANVAS_SYSTEM_PROMPT),
        OllamaMessage(role = "user", content = "CANVAS STATE: " * JSON.json(summary)),
    ]
    append!(msgs, conversationContext(conv))
    reply = try
        fn(msgs)
    catch err
        detail = "Model error: " * sprint(showerror, err)
        ev = AgentTextEvent(chat.id, detail)
        recordAgentEvent!(conv, ev)
        wv === nothing || pushAgentEventToWindow(wv, ev)
        wv === nothing || pushAgentEventToWindow(wv, AgentProgressEvent(chat.id, ""))
        return false
    end
    parsed = _canvas_commands(reply, state)
    if parsed isa Pair
        if parsed.first == "list"
            nodes = [get(n, "id", "") for n in get(state, "nodes", Any[]) if n isa AbstractDict]
            shown = isempty(nodes) ? "Canvas is empty." : "Canvas nodes: " * join(nodes, ", ")
        else
            shown = String(parsed.second)
        end
    elseif parsed isa AbstractVector
        details = String[]
        for cmd in parsed
            result = canvasCommand!(canvas, cmd)
            push!(details, Bool(get(result, "ok", false)) ?
                  String(get(result, "detail", "ok")) :
                  "failed: " * String(get(result, "detail", "unknown")))
        end
        shown = isempty(details) ? "No canvas commands emitted." : join(details, "\n")
    else
        shown = strip(stripProviderMarkup(stripThinking(reply)))
        isempty(shown) && (shown = "No reply.")
    end
    ev = AgentTextEvent(chat.id, shown)
    recordAgentEvent!(conv, ev)
    wv === nothing || pushAgentEventToWindow(wv, ev)
    wv === nothing || pushAgentEventToWindow(wv, AgentProgressEvent(chat.id, ""))
    return true
end

const TARGETS_SYSTEM_PROMPT = """
You are Flooty, arranging session targets in a 3D world. Reply with EXACTLY ONE JSON object and no prose.
Session target kinds: terminal, chat, editor, pdf, browser, filetree, canvas.
Add a target:
{"action":"add_target","kind":"chat|terminal|editor|pdf|browser|filetree|canvas","title":"Chat","position":[x,y,z],"text":"...","lines":[],"url":"...","path":"...","entries":[]}
Update a target:
{"action":"update_target","id":"chat-1","text":"..."}
Arrange targets:
{"action":"layout_targets","columns":3,"spacing":4.0,"y":0.0,"z":0.0}
Camera:
{"action":"camera","eye":[x,y,z],"target":[x,y,z],"fov":55}
Other:
{"action":"list_targets"}
{"action":"set_mode","mode":"2d|3d|both"}
{"action":"reply","reply":"..."}
Use short ids and explicit 3D positions.
"""

function _target_content(kind::AbstractString, payload::AbstractDict)
    content = Dict{String,Any}()
    haskey(payload, "text") && (content["text"] = payload["text"])
    haskey(payload, "lines") && (content["lines"] = payload["lines"])
    haskey(payload, "messages") && (content["messages"] = payload["messages"])
    haskey(payload, "url") && (content["url"] = payload["url"])
    haskey(payload, "path") && (content["path"] = payload["path"])
    haskey(payload, "page") && (content["page"] = payload["page"])
    haskey(payload, "entries") && (content["entries"] = payload["entries"])
    isempty(content) && (content["text"] = String(kind))
    return content
end

function _target_commands(reply::AbstractString, state::AbstractDict)
    raw = strip(stripProviderMarkup(stripThinking(reply)))
    parsed = try JSON.parse(raw) catch; nothing end
    parsed isa AbstractVector && return [c for c in parsed if c isa AbstractDict]
    if parsed isa AbstractDict
        if haskey(parsed, "commands") && parsed["commands"] isa AbstractVector
            return [c for c in parsed["commands"] if c isa AbstractDict]
        end
        action = lowercase(String(get(parsed, "action", "")))
        if action == "canvas" && haskey(parsed, "commands")
            cmds = parsed["commands"]
            cmds isa AbstractVector && return [c for c in cmds if c isa AbstractDict]
        elseif action == "add_target"
            kind = lowercase(String(get(parsed, "kind", "chat")))
            sid = strip(String(get(parsed, "id", get(parsed, "title", ""))))
            isempty(sid) && (sid = string(kind, "-", replace(string(uuid4()), "-" => "")[1:6]))
            sid = replace(sid, r"[^A-Za-z0-9_-]" => "-")
            pos = get(parsed, "position", [0, 0, 0])
            content = _target_content(kind, parsed)
            style = Dict{String,Any}("width" => 3.4, "height" => 2.0)
            haskey(parsed, "width") && (style["width"] = parsed["width"])
            haskey(parsed, "height") && (style["height"] = parsed["height"])
            return [Dict{String,Any}(
                "op" => "create_node",
                "id" => "target-" * sid,
                "kind" => "target",
                "props" => Dict{String,Any}(
                    "targetId" => sid,
                    "sessionId" => sid,
                    "kind" => kind,
                    "title" => String(get(parsed, "title", sid)),
                    "content" => content,
                    "style" => style,
                    "visible" => true,
                ),
                "transform" => Dict{String,Any}("position" => pos,
                                               "rotation" => get(parsed, "rotation", [0, 0, 0]),
                                               "scale" => get(parsed, "scale", 1.0)),
            )]
        elseif action == "update_target"
            sid = String(get(parsed, "id", ""))
            return [Dict{String,Any}(
                "op" => "update_node",
                "id" => startswith(sid, "target-") ? sid : "target-" * sid,
                "props" => Dict{String,Any}("content" => _target_content("chat", parsed)),
            )]
        elseif action == "layout_targets"
            columns = max(1, Int(get(parsed, "columns", 3)))
            spacing = Float64(get(parsed, "spacing", 4.0))
            y = Float64(get(parsed, "y", 0.0))
            z = Float64(get(parsed, "z", 0.0))
            nodes = [n for n in get(state, "nodes", Any[])
                     if n isa AbstractDict && startswith(String(get(n, "id", "")), "target-")]
            cmds = Dict{String,Any}[]
            for (i, node) in enumerate(nodes)
                row = div(i - 1, columns)
                col = mod(i - 1, columns)
                push!(cmds, Dict{String,Any}(
                    "op" => "set_transform",
                    "id" => String(node["id"]),
                    "position" => [(col - (columns - 1) / 2) * spacing, y - row * 2.6, z],
                ))
            end
            return cmds
        elseif action == "list_targets"
            ids = [String(get(n, "id", "")) for n in get(state, "nodes", Any[])
                   if n isa AbstractDict && startswith(String(get(n, "id", "")), "target-")]
            return ("list" => ids)
        elseif action == "camera"
            cam = Dict{String,Any}()
            for key in ("eye", "target", "lookAt", "up", "fov", "projection", "mode")
                haskey(parsed, key) && (cam[key] = parsed[key])
            end
            return [Dict{String,Any}("op" => "set_camera", "camera" => cam)]
        elseif action == "set_mode"
            return [Dict{String,Any}("op" => "set_mode", "mode" => String(get(parsed, "mode", "both")))]
        elseif action == "reply"
            body = String(get(parsed, "reply", get(parsed, "text", "")))
            isempty(strip(body)) || return ("reply" => body)
        end
        if haskey(parsed, "op")
            return [Dict{String,Any}(String(k) => v for (k, v) in parsed)]
        end
        body = String(get(parsed, "reply", get(parsed, "text", "")))
        isempty(strip(body)) || return ("reply" => body)
    end
    return nothing
end

function targetChatTurn!(chat::ChatSession, wv, text::AbstractString, tab::AbstractString = "")
    canvas = chat.parent === nothing ? nothing : try sessionForId(chat.parent) catch; nothing end
    canvas isa CanvasSession || return false
    clean = strip(String(text))
    isempty(clean) && return false
    conv = conversationOf(chat)
    recordTask!(conv, clean)
    cfg = try sessionModelConfig(chat) catch; AGENT_CONFIG[] end
    conv.model = cfg.actorModel
    wv === nothing || pushAgentEventToWindow(wv, AgentProgressEvent(chat.id, "thinking…"))
    fn = TARGETS_COMPLETE[] === nothing ? makeCompleteFn(cfg, cfg.actorModel) : TARGETS_COMPLETE[]
    state = canvasState(canvas)
    msgs = OllamaMessage[
        OllamaMessage(role = "system", content = TARGETS_SYSTEM_PROMPT),
        OllamaMessage(role = "user", content = "3D WORLD STATE: " * JSON.json(state)),
    ]
    append!(msgs, conversationContext(conv))
    reply = try _offthread(() -> fn(msgs)) catch err
        detail = "Model error: " * sprint(showerror, err)
        ev = AgentTextEvent(chat.id, detail)
        recordAgentEvent!(conv, ev)
        wv === nothing || pushAgentEventToWindow(wv, ev)
        wv === nothing || pushAgentEventToWindow(wv, AgentProgressEvent(chat.id, ""))
        return false
    end
    parsed = _target_commands(reply, state)
    if parsed isa Pair
        shown = parsed.first == "list" ? "Targets: " * join(parsed.second, ", ") : String(parsed.second)
    elseif parsed isa AbstractVector
        details = String[]
        for cmd in parsed
            result = canvasCommand!(canvas, cmd)
            push!(details, Bool(get(result, "ok", false)) ?
                  String(get(result, "detail", "ok")) :
                  "failed: " * String(get(result, "detail", "unknown")))
        end
        shown = isempty(details) ? "No target commands emitted." : join(details, "\n")
    else
        shown = strip(stripProviderMarkup(stripThinking(reply)))
        isempty(shown) && (shown = "No reply.")
    end
    ev = AgentTextEvent(chat.id, shown)
    recordAgentEvent!(conv, ev)
    wv === nothing || pushAgentEventToWindow(wv, ev)
    wv === nothing || pushAgentEventToWindow(wv, AgentProgressEvent(chat.id, ""))
    return true
end

function launchWorldTargetsSession!(parent_id::AbstractString = ""; name::AbstractString = "World Targets",
                                    relation::AbstractString = "")
    world = launchCanvasSession!(parent_id; name = name, renderer = :targets,
                                 relation = String(relation))
    if startswith(world.url, "http://")
        ACTIVE_WORLD_TARGETS[] = world
        wv = FlootyPTYLayer.activeTerminalUiWebview()
        wv !== nothing && FlootyPTYLayer.Webviews.dispatch(wv) do
            try; FlootyPTYLayer.Webviews.eval!(wv, "window.flootyStartWorldPaneCapture && window.flootyStartWorldPaneCapture();"); catch; end
        end
    end
    return world
end

function launchContextSpaceSession!(parent_id::AbstractString = ""; name::AbstractString = "Context Space",
                                    relation::AbstractString = "")
    return launchCanvasSession!(parent_id; name = name, renderer = :space,
                                relation = String(relation))
end

function register_world_ui_bindings!(bridge)
    _web_bind_async!(bridge, "flootyNewWorldSession", function (args)
        payload = _workspace_ui_args(args)
        world = launchWorldSession!(
            _workspace_ui_str(payload, :parent_id, _workspace_ui_str(payload, "parent_id"));
            path = _workspace_ui_str(payload, :path, _workspace_ui_str(payload, "path")),
            name = _workspace_ui_str(payload, :name, _workspace_ui_str(payload, "name")),
            relation = _workspace_ui_str(payload, :relation, _workspace_ui_str(payload, "relation")))
        world.status == "error" && return JSON.json(UiResult(false, "FlootyWorld server failed to start"))
        JSON.json(UiResult())
    end)

    FlootyAbstract.web_bind!(bridge, "flootyWorldPaneSnapshot", function (args)
        payload = _workspace_ui_args(args)
        world = ACTIVE_WORLD_TARGETS[]
        world === nothing && return _workspace_ui_ok()
        panes = get(payload, "panes", Any[])
        panes isa AbstractVector || return _workspace_ui_ok()
        isempty(panes) && return _workspace_ui_ok()
        # canvasState/canvasCommand! are BLOCKING HTTP calls (one per pane). This
        # binding is fire-and-forget (the page ignores the result), so run the
        # whole sync-HTTP body on its own task instead of the UI main thread.
        Threads.@spawn try
            live_ids = Set{String}()
            for pane in panes
                pane isa AbstractDict || continue
                sid = replace(String(get(pane, "id", "")), r"[^A-Za-z0-9_-]" => "-")
                isempty(sid) || push!(live_ids, "target-" * sid)
            end
            state = canvasState(world)
            existing = Set{String}(String(get(n, "id", "")) for n in get(state, "nodes", Any[]) if n isa AbstractDict)
            for pane in panes
                pane isa AbstractDict || continue
                sid = replace(String(get(pane, "id", "")), r"[^A-Za-z0-9_-]" => "-")
                isempty(sid) && continue
                node_id = "target-" * sid
                kind = lowercase(String(get(pane, "kind", "custom")))
                title = String(get(pane, "title", sid))
                content = Dict{String,Any}(string(k) => v for (k, v) in _world_dict(get(pane, "content", Dict())))
                style = Dict{String,Any}("width" => 3.4, "height" => 2.0)
                if node_id in existing
                    cmd = Dict{String,Any}("op" => "update_node", "id" => node_id,
                                           "props" => Dict{String,Any}("title" => title, "content" => content))
                else
                    cmd = Dict{String,Any}(
                        "op" => "create_node", "id" => node_id, "kind" => "target",
                        "props" => Dict{String,Any}(
                            "targetId" => sid, "sessionId" => sid, "kind" => kind,
                            "title" => title, "content" => content, "style" => style,
                            "visible" => true),
                        "transform" => Dict{String,Any}("position" => [0, 0, 0],
                                                       "rotation" => [0, 0, 0], "scale" => 1.0),
                    )
                    push!(existing, node_id)
                end
                canvasCommand!(world, cmd)
            end
            for node_id in existing
                startswith(node_id, "target-") || continue
                node_id in live_ids || canvasCommand!(world, Dict("op" => "delete_node", "id" => node_id))
            end
            new_ids = [nid for nid in live_ids if !(nid in existing)]
            for (i, nid) in enumerate(new_ids)
                row = div(i - 1, 3)
                col = mod(i - 1, 3)
                canvasCommand!(world, Dict{String,Any}(
                    "op" => "set_transform", "id" => nid,
                    "position" => [(col - 1) * 4.0, 1.0 - row * 2.6, 0.0],
                ))
            end
        catch err
            @debug "flootyWebUi: world pane snapshot failed" exception = err
        end
        _workspace_ui_ok()
    end)

    _web_bind_async!(bridge, "flootyNewContextSpaceSession", function (args)
        payload = _workspace_ui_args(args)
        session = launchContextSpaceSession!(
            _workspace_ui_str(payload, :parent_id, _workspace_ui_str(payload, "parent_id"));
            name = _workspace_ui_str(payload, :name, _workspace_ui_str(payload, "name")),
            relation = _workspace_ui_str(payload, :relation, _workspace_ui_str(payload, "relation")))
        session.status == "error" && return JSON.json(UiResult(false, "FlootyContextSpace server failed to start"))
        JSON.json(UiResult())
    end)

    _web_bind_async!(bridge, "flootyNewWorldTargetsSession", function (args)
        payload = _workspace_ui_args(args)
        world = launchWorldTargetsSession!(
            _workspace_ui_str(payload, :parent_id, _workspace_ui_str(payload, "parent_id"));
            name = _workspace_ui_str(payload, :name, _workspace_ui_str(payload, "name")),
            relation = _workspace_ui_str(payload, :relation, _workspace_ui_str(payload, "relation")))
        world.status == "error" && return JSON.json(UiResult(false, "FlootyWorldTargets server failed to start"))
        JSON.json(UiResult())
    end)

    _web_bind_async!(bridge, "flootyNewCanvasSession", function (args)
        payload = _workspace_ui_args(args)
        renderer = _workspace_ui_str(payload, :renderer, _workspace_ui_str(payload, "renderer"))
        canvas = launchCanvasSession!(
            _workspace_ui_str(payload, :parent_id, _workspace_ui_str(payload, "parent_id"));
            path = _workspace_ui_str(payload, :path, _workspace_ui_str(payload, "path")),
            name = _workspace_ui_str(payload, :name, _workspace_ui_str(payload, "name")),
            renderer = isempty(renderer) ? :canvas : Symbol(renderer),
            project = _workspace_ui_str(payload, :project, _workspace_ui_str(payload, "project")),
            entry = _workspace_ui_str(payload, :entry, _workspace_ui_str(payload, "entry")),
            relation = _workspace_ui_str(payload, :relation, _workspace_ui_str(payload, "relation")))
        canvas.status == "error" && return JSON.json(UiResult(false, "FlootyCanvas server failed to start"))
        JSON.json(UiResult())
    end)
    return bridge
end