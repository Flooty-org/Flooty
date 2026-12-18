# chatOnly.jl — the conversation BEFORE any terminal exists.
#
# The app boots chat-only: no pane, no PTY. The assist box then talks to the agent
# MODEL (streaming thinking + prose), and the thread is handed to the FIRST terminal
# the user opens (Ctrl+Shift+T) or asks the chat driver to open
# ({"action":"terminal","task":…}), whose standing agent continues from it.
#
# One thread per window: the app owns it; a terminal session adopts it once and then
# the terminal agent owns the conversation.

# The chat-only thread is adopted by the FIRST terminal only. Later terminals
# are independent conversations: copying the main chat into every new terminal
# made a fresh pane resume an earlier task (reported: "launch julia repl" leaked
# into a terminal opened for `ssh`).
const CHAT_THREAD_ADOPTED = Ref(false)

const CHAT_SYSTEM_PROMPT = """
You are Flooty, a concise coding assistant in a chat window. No terminal is open.
Answer ordinary questions in plain text, briefly.
When the user asks you to run commands, edit files, drive a REPL, test, build,
install, or otherwise use a terminal, reply with exactly one JSON object and no
other text:
{"action":"terminal","task":"<precise instruction for the terminal agent>"}
To work on an EXISTING terminal sibling instead of launching a new one, add its id from the COMPOUND roster in context: {"action":"terminal","session_id":"<id>","task":"..."}
To open a separate chat session, reply with exactly one JSON object:
{"action":"chat","name":"<short name>"}
To spawn ANOTHER session type beside this chat (sharing its workspace/layout),
reply with exactly one JSON object:
{"action":"spawnSibling","session_type":"terminal|chat|editor|browser|pdf|filetree","task":"<optional task>","path":"<file/url for the new session>"}
To delegate work to a CHILD subagent session of any type (own context, reports back), reply:
{"action":"spawnChild","session_type":"terminal|chat|editor|browser|pdf|filetree","task":"<precise task for the child>","path":"<file/url for the new session>"}
Prefer spawnSibling when the user should SEE the new session beside this chat; prefer spawnChild when it should work independently and report back.
To open a workspace file in the editor (so the user can see it), reply with
exactly one JSON object:
{"action":"openFile","path":"<path relative to any workspace folder, or a bare filename>"}
The path is resolved across every workspace folder; a bare filename is searched everywhere.
To switch to an already-open editor tab, reply with exactly one JSON object:
{"action":"switchTab","path":"<tab path or bare filename>","line":<optional 1-based>}
To search workspace file contents for a string, reply with exactly one JSON object:
{"action":"workspaceSearch","query":"<string to find>"}
(You will see the matching files; openFile one to inspect it.)
Do not describe terminal work instead of opening a terminal.
"""

# Test hook: probes inject a completion instead of calling a model.
const CHAT_COMPLETE = Ref{Union{Nothing,Function}}(nothing)

"""
    chatOpenFileReply(sess, parsed) -> String

Resolve the requested file across every workspace folder of this chat session
and open it in the editor. Returns the chat-visible confirmation/error text.
"""
function chatOpenFileReply(sess, parsed)
    base = strip(parsed.text)
    prefix = isempty(base) ? "" : base * "\n\n"
    ok, content, resolved = readWorkspaceFileAnyFolder(_workspaceKey(sess), parsed.path;
        preferredFolderId = parsed.folder_id)
    if !ok
        return prefix * "I could not find `" * first(parsed.path, 120) *
               "` in any workspace folder."
    end
    try
        launchEditorSession!(sess.id; path = resolved,
            name = basename(resolved), content = content)
        return prefix * "Opened `" * basename(resolved) * "` in the editor."
    catch err
        return prefix * "Found the file but could not open the editor: " *
               sprint(showerror, err)
    end
end

"""
    chatSwitchTabReply(sess, parsed, wv) -> String

Activate an already-open editor tab by path or bare filename (the JS
`switchTab` falls back to basename/suffix matches). Optionally jumps the
caret to `parsed.line` in the newly active document.
"""
function chatSwitchTabReply(sess, parsed, wv)
    base = strip(parsed.text)
    prefix = isempty(base) ? "" : base * "\n\n"
    target = String(parsed.path)
    snap = try FlootyEditor.editor_tabs_snapshot() catch; "" end
    known = occursin(basename(target), snap)
    switched = try
        switchEditorTabInWindow(target)
    catch err
        @debug "chat switchTab failed" exception = err
        false
    end
    if switched && Int(parsed.line) > 0
        try
            pushEditorCaretToWindow(wv, Int(parsed.line))
        catch err
            @debug "chat switchTab caret failed" exception = err
        end
    end
    if switched && known
        return prefix * "Switched to the `" * basename(target) * "` tab."
    elseif switched
        return prefix * "No open editor tab matches `" * first(target, 120) *
               "` — open it first (openFile)."
    end
    return prefix * "Could not switch editor tabs (no editor window is open)."
end

"""
    chatWorkspaceSearchReply(sess, parsed) -> String

Content-search the session's workspace folders for `parsed.task` and report
matches as `folder_id: path` lines the user (or a follow-up openFile) can act on.
"""
function chatWorkspaceSearchReply(sess, parsed)
    base = strip(parsed.text)
    prefix = isempty(base) ? "" : base * "\n\n"
    q = strip(String(parsed.task))
    isempty(q) && return prefix * "Give me a string to search workspace files for."
    okS, hits = try
        searchWorkspaceFiles(_workspaceKey(sess), q)
    catch err
        @debug "chat workspaceSearch failed" exception = err
        (false, Any[])
    end
    if !okS || isempty(hits)
        return prefix * "No workspace files contain `" * first(q, 80) * "`."
    end
    lines = String[]
    for h in hits[1:min(end, 50)]
        push!(lines, "  " * string(get(h, "folder_id", "?")) * ": " * string(get(h, "file", "?")))
    end
    return prefix * "Matches for `" * first(q, 80) * "` (openFile one to inspect):\n" *
           join(lines, "\n")
end

"""
    chatSpawnReply(sess, parsed) -> String

Spawn a child/sibling session of any type from this chat session. The new
session attaches under THIS chat session (sibling = shared main-session surface,
child = delegated subagent with a report-back channel).
"""
function chatSpawnReply(sess, parsed)
    base = strip(parsed.text)
    prefix = isempty(base) ? "" : base * "\n\n"
    rel = parsed.kind === :spawn_sibling ? :sibling : :child
    child = spawnRelativeSession!(sess; relation = rel,
        kind = Symbol(lowercase(strip(String(parsed.session_type)))),
        task = parsed.task, path = parsed.path, name = parsed.name)
    child === nothing &&
        return prefix * "I could not spawn that session."
    return prefix * (rel === :sibling ?
        "Opened a sibling session beside this chat (" * String(child.id) * ")." :
        "Commissioned a child session (" * String(child.id) * "); it will report back here.")
end

"""
    parseChatReply(reply) -> (kind, text, task)

The chat driver may answer in prose, in `{"reply": …}`, or with the terminal tool
`{"action":"terminal","task": …}`. `kind` is `:chat` or `:terminal`.
"""
_placeholderActionValue(v) = occursin(r"<[^<>]*>", strip(String(v)))

function parseChatReply(reply::AbstractString)
    raw = stripThinking(String(reply))
    act = extractActionJson(raw)
    if act === nothing
        # A bare {"reply": …} carries no `action`; extractActionJson rightly
        # ignores it, but the chat contract accepts it as a prose wrapper.
        try
            obj = JSON.parse(strip(raw))
            obj isa JSON.Object && (act = obj)
        catch
        end
    end
    if act === nothing
        fn = match(r"<function\s*=\s*([A-Za-z_]+)\s*>(.*?)(?:</function>|\z)"s,
                   String(raw))
        if fn !== nothing
            name = lowercase(String(fn.captures[1]))
            body = strip(String(fn.captures[2]))
            params = providerParameters(body)
            isempty(params) || (body = strip(params[1][2]))
            pm = match(r"<parameter\s*=\s*[A-Za-z_]+\s*>(.*?)</parameter>"s, body)
            pm === nothing || (body = strip(String(pm.captures[1])))
            if name in ("terminal", "send", "run", "bash", "shell", "execute")
                return (kind = :terminal, text = "", task = body, name = "")
            elseif name in ("chat", "newchat", "chat_session")
                return (kind = :chat_session, text = "", task = "",
                        name = isempty(body) ? "Chat" : body)
            elseif name in ("reply", "answer", "done")
                return (kind = :chat, text = body, task = "", name = "")
            end
        end
    end
    if act !== nothing
        kind = lowercase(getstr(act, "action", ""))
        if kind in ("terminal", "newTerminal", "openTerminal")
            task = String(getstr(act, "task", ""))
            if !_placeholderActionValue(task)
                return (kind = :terminal,
                        text = String(getstr(act, "reply", "")),
                        task = task,
                        session_id = String(getstr(act, "session_id", "")),
                        name = "")
            end
        end
        if kind in ("chat", "newChat", "newChatSession")
            name = String(getstr(act, "name", "Chat"))
            if !_placeholderActionValue(name)
                return (kind = :chat_session,
                        text = String(getstr(act, "reply", "")),
                        task = "",
                        name = name)
            end
        end
        if kind in ("switchtab", "switch_tab", "activatetab")
            p = String(getstr(act, "path", getstr(act, "file", "")))
            if !isempty(strip(p)) && !_placeholderActionValue(p)
                n = try Int(get(act, :line, get(act, "line", 0))) catch; 0 end
                return (kind = :switch_tab,
                        text = String(getstr(act, "reply", "")),
                        task = "",
                        name = "",
                        path = p,
                        folder_id = "",
                        line = n)
            end
        end
        if kind in ("workspacesearch", "search", "find")
            return (kind = :workspace_search,
                    text = String(getstr(act, "reply", "")),
                    task = String(getstr(act, "query", getstr(act, "text", getstr(act, "pattern", "")))),
                    name = "",
                    path = "",
                    folder_id = "",
                    line = 0)
        end
        if kind in ("spawnchild", "spawn_child", "child", "spawnsibling", "spawn_sibling", "sibling")
            rel = kind in ("spawnsibling", "spawn_sibling", "sibling") ? :spawn_sibling : :spawn_child
            stype = String(getstr(act, "session_type", getstr(act, "type", rel === :spawn_sibling ? "editor" : "chat")))
            return (kind = rel,
                    text = String(getstr(act, "reply", "")),
                    task = String(getstr(act, "task", "")),
                    name = String(getstr(act, "name", "")),
                    path = String(getstr(act, "path", getstr(act, "file", ""))),
                    folder_id = String(getstr(act, "folder_id", "")),
                    line = 0,
                    session_type = stype)
        end
        if kind in ("openfile", "open")
            p = String(getstr(act, "path", ""))
            if !isempty(strip(p)) && !_placeholderActionValue(p)
                return (kind = :open_file,
                        text = String(getstr(act, "reply", "")),
                        task = "",
                        name = "",
                        path = p,
                        folder_id = String(getstr(act, "folder_id", "")))
            end
        end
        body = String(getstr(act, "reply", getstr(act, "message", "")))
        if !isempty(strip(body))
            return (kind = :chat, text = body, task = "")
        end
    end
    return (kind = :chat,
            text = String(strip(stripProviderMarkup(raw))),
            task = "",
            name = "")
end

"""
    launchChildChat!(parent_id; name = "Chat") -> ChatSession

Create a CHILD ChatSession (its own conversation and chat rail tab), linked to
`parent_id` so its terminal children report traces back to it. The page adds a
tab; the child is immediately active.
"""
function launchChildChat!(parent_id::AbstractString; name::AbstractString = "Chat",
                         relation::AbstractString = "")
    req = String(parent_id)
    rel = String(relation)
    mapped = spawnParentId(req, rel)
    parent = isempty(mapped) ? ensureRootChatSession!() : sessionForId(mapped)
    parent === nothing && (parent = ensureRootChatSession!())
    ui_parent = uiParentForSpawn(req, rel, mapped)
    isempty(req) && isempty(rel) && (ui_parent = String(parent.id))
    child = registerSession!(ChatSession(parent = parent.id, layout = :chat))
    if parent isa AbstractSession && !(child.id in parent.children)
        push!(parent.children, child.id)
    end
    wv = FlootyPTYLayer.activeTerminalUiWebview()
    wv === nothing || FlootyPTYLayer.addChatTabUi(
        wv, child.id, String(name); root_id = ensureRootChatSession!().id,
        parent_id = String(ui_parent))
    return child
end

"""
    newRootChatSession!(name = "Chat") -> ChatSession

A new ROOT conversation (no parent): its own tab and transcript, alongside the
app's root chat. Used by the new-root session chooser.
"""
function newRootChatSession!(name::AbstractString = "Chat")
    sess = registerSession!(ChatSession(parent = nothing, layout = :chat))
    wv = FlootyPTYLayer.activeTerminalUiWebview()
    wv === nothing || FlootyPTYLayer.addChatTabUi(wv, sess.id, String(name))
    return sess
end

"""
    newChatSessionHandler(parent_id, name, root) -> ChatSession

The UI chooser's spawner: a root ChatSession or a child of `parent_id`.
"""
function newChatSessionHandler(parent_id::AbstractString, name::AbstractString,
                               root::Bool, relation::AbstractString = "")
    root && return newRootChatSession!(name)
    return launchChildChat!(parent_id; name = isempty(name) ? "Chat" : name,
                            relation = String(relation))
end

"Bring a session's pane to front in the window (best-effort UI focus)."
function focusSessionInWindow(wv, session_id::AbstractString)
    wv === nothing && return nothing
    script = "(function(){var id=" * JSON.json(String(session_id)) *
             "; for (var k in terminals) { if (terminals[k].juliaId === id) " *
             "{ if (typeof switchToTerminal === 'function') switchToTerminal(k); break; } }})();"
    try
        FlootyPTYLayer.Webviews.dispatch(wv) do
            FlootyPTYLayer.Webviews.eval!(wv, script)
        end
    catch
    end
    return nothing
end

"""
    launchChatTerminal!(task; name = "agent", cmd = DEFAULT_CMD) -> NamedTuple | nothing

Open a terminal from the CHAT session: create its ReplSession, adopt a visible
tab, fire the creation hook (ambient monitor + standing agent + chat-thread
seed), and queue `task` as the first commission. Returns `(sess, id)`.
"""
function launchChatTerminal!(task::AbstractString = "";
                             name::AbstractString = "agent",
                             cmd::Cmd = DEFAULT_CMD,
                             parent_id::AbstractString = "",
                             relation::AbstractString = "")
    FlootyPTYLayer.activeTerminalUiWebview() === nothing && return nothing
    # waitPrompt=false: the page path cannot block (and prompt detection is
    # flaky for some shells); the agent's own wait/atPrompt guard covers the
    # few hundred ms before the shell is ready.
    sess = startReplSession(cmd; waitPrompt = false)
    req = String(parent_id)
    rel = String(relation)
    mapped = spawnParentId(req, rel)
    pid = isempty(mapped) ? String(ensureTopCompound!().id) : mapped
    ui_pid = uiParentForSpawn(req, rel, pid)
    isempty(ui_pid) && (ui_pid = pid)
    id = FlootyPTYLayer.adoptSessionTerminal!(sess; name = String(name),
                                              parent_session = String(ui_pid),
                                              relation = rel)
    # Adoption does not fire the creation hook; the hook is what attaches the
    # monitor + standing agent and seeds THIS conversation into the session.
    FlootyPTYLayer.runSessionTerminalHooks!(sess; parent_id = pid,
                                             relation = rel)
    text = strip(String(task))
    isempty(text) || pushAssistPrompt!(sess, text)
    return (sess = sess, id = id)
end

"Answer one instruction on the ROOT chat session."
chatOnlyTurn!(wv, text::AbstractString, tab::AbstractString = "", pdf_selection::AbstractString = "") =
    chatTurnFor!(ensureRootChatSession!(), wv, text, tab, pdf_selection)

"""
    chatTurnFor!(sess::ChatSession, wv, text, tab) -> Bool

Drive ONE chat turn for any ChatSession (root or child): record the task, call
the model, handle terminal/child-chat tools, and push events tagged with `sess.id`.
"""
function chatTurnFor!(sess::ChatSession, wv, text::AbstractString,
                      tab::AbstractString = "", pdf_selection::AbstractString = "")
    startChatMonitor!(sess.id; note_key = sess, wv = wv)
    startTrajectoryMonitor!(sess)
    trajectoryTask!(sess, text)
    noteUserMessage!(sess, text)
    conv = conversationOf(sess)
    recordTask!(conv, text)
    sessionCfg = sessionModelConfig(sess)
    conv.model = sessionCfg.actorModel
    setSessionStatus!(sess, "thinking")
    @async begin
        try
            thinkingSeen = Ref(false)
            thinkPending = Ref("")
            thinkAll = Ref("")
            thinkFlushedAt = Ref(0.0)
            function flushThinkingBuf()
                shown = stripProviderMarkup(thinkAll[]; keep_whitespace = true)
                isempty(shown) && (thinkPending[] = ""; return 0)
                n = length(thinkPending[])
                thinkPending[] = ""
                wv === nothing || pushAgentEventToWindow(wv,
                    AgentThinkingDeltaEvent(sess.id, shown))
                thinkFlushedAt[] = time()
                return n
            end
            onThinking = chunk -> begin
                thinkingSeen[] = true
                thinkPending[] *= chunk
                thinkAll[] *= chunk
                if time() - thinkFlushedAt[] >= 0.15 ||
                   ncodeunits(thinkPending[]) >= 400
                    flushThinkingBuf()
                end
                nothing
            end
            # Content streaming: emit answer tokens as they arrive so the chat
            # bubble types live. Coalesced like thinking so we do not eval! once
            # per token. The final `AgentTextEvent` REPLACES this bubble with the
            # parsed answer (see pushChat in the page).
            contentPending = Ref("")
            contentFlushedAt = Ref(0.0)
            function flushContentBuf()
                chunk = contentPending[]
                isempty(chunk) && return 0
                contentPending[] = ""
                wv === nothing || pushAgentEventToWindow(wv,
                    AgentTextDeltaEvent(sess.id, chunk))
                contentFlushedAt[] = time()
                return length(chunk)
            end
            onContent = chunk -> begin
                contentPending[] *= chunk
                if time() - contentFlushedAt[] >= 0.15 ||
                   ncodeunits(contentPending[]) >= 400
                    flushContentBuf()
                end
                nothing
            end
            fn = CHAT_COMPLETE[]
            if fn === nothing
                fn = makeCompleteFn(sessionCfg, sessionCfg.actorModel;
                    onThinking = onThinking, onContent = onContent,
                    onThinkingDone = () -> flushThinkingBuf(),
                    onProgress = s -> (wv === nothing ? nothing :
                        pushAgentEventToWindow(wv, AgentProgressEvent(sess.id, String(s)))))
            end
            msgs = chatTurnMessages(sess)
            isempty(strip(String(pdf_selection))) || push!(msgs, OllamaMessage(role = "system", content = "SELECTED PDF TEXT:\n" * String(pdf_selection)))
            ctxLimit = try
                contextLengthFor(sessionCfg.actorModel)
            catch
                0
            end
            ctxUse = contextUsage(msgs; limit = ctxLimit)
            try
                trajectoryContext!(sess, ctxUse.tokens, ctxUse.limit)
            catch
            end
            wv === nothing || pushAgentEventToWindow(wv,
                AgentContextUsageEvent(sess.id, ctxUse.tokens, ctxUse.limit))
            wv === nothing || pushAgentEventToWindow(
                wv, AgentProgressEvent(sess.id, "thinking…"))
            reply = _offthread(() -> fn(msgs))
            flushThinkingBuf()
            flushContentBuf()
            thinking = strip(extractThinking(reply))
            if !isempty(thinking)
                thinkingSeen[] = true
                wv === nothing || pushAgentEventToWindow(wv,
                    AgentThinkingEvent(sess.id, thinking))
            end
            parsed = parseChatReply(reply)
            # A reasoning-only reply (no JSON, nothing after <thinking>/<think>)
            # is not an answer. Retry ONCE with the reasoning preserved in the
            # assistant channel (dropping it made the model re-derive the same
            # monologue and stop again) plus a schema note. The transcript must
            # never show the raw thinking block as the agent's text.
            if parsed.kind === :chat && isempty(strip(parsed.text))
                retry = copy(msgs)
                prior = strip(stripThinking(reply))
                reasoning = strip(extractThinking(reply))
                if !isempty(prior)
                    push!(retry, OllamaMessage(role = "assistant", content = prior,
                        thinking = isempty(reasoning) ? nothing : reasoning))
                elseif !isempty(reasoning)
                    push!(retry, OllamaMessage(role = "assistant",
                        thinking = reasoning))
                end
                push!(retry, OllamaMessage(role = "user",
                    content = "SYSTEM NOTE: your previous reply contained reasoning " *
                              "only. Emit EXACTLY ONE JSON object now: " *
                              "{\"action\":\"terminal\",\"task\":\"…\"} to open " *
                              "a terminal, {\"action\":\"openFile\",\"path\":\"…\"} to open a workspace file in the editor, or {\"reply\":\"…\"} to answer. " *
                              "Never reply with reasoning only."))
                reply = _offthread(() -> fn(retry))
                flushContentBuf()
                thinking = strip(extractThinking(reply))
                if !isempty(thinking)
                    thinkingSeen[] = true
                    wv === nothing || pushAgentEventToWindow(wv,
                        AgentThinkingEvent(sess.id, thinking))
                end
                parsed = parseChatReply(reply)
            end
            if parsed.kind === :terminal
                task = strip(parsed.task)
                isempty(task) && (task = strip(text))
                # Driver targeting: an existing terminal sibling in the same
                # compound gets the task directly (its agent takes over);
                # anything else launches a new terminal as before.
                targetId = String(get(parsed, :session_id, ""))
                target = isempty(strip(targetId)) ? nothing : sessionForId(targetId)
                sameCompound = false
                if target isa TerminalSession && target.repl !== nothing
                    tc = compoundOf(target)
                    sc = compoundOf(sess)
                    sameCompound = (tc !== nothing && sc !== nothing && tc === sc) ||
                                   (try String(target.parent) == String(sess.id) catch; false end)
                end
                if sameCompound
                    pushAssistPrompt!(target.repl, task)
                    focusSessionInWindow(wv, target.id)
                    base = strip(parsed.text)
                    shown = isempty(base) ?
                            "Working on terminal $(first(String(target.id), 8)) — its agent is taking over." :
                            base * "\n\nWorking on terminal $(first(String(target.id), 8)) — its agent is taking over."
                else
                    launched = launchChatTerminal!(task; parent_id = sess.id)
                    shown = if launched === nothing
                        "I could not open a terminal (no window is available)."
                    else
                        base = strip(parsed.text)
                        isempty(base) ? "Opening a terminal — the agent is taking over." :
                                        base * "\n\nOpening a terminal — the agent is taking over."
                    end
                end
            elseif parsed.kind === :chat_session
                child = launchChildChat!(sess.id; name = parsed.name)
                shown = "Opened a new chat (" * first(child.id, 8) * ")."
            elseif parsed.kind === :switch_tab
                shown = chatSwitchTabReply(sess, parsed, wv)
            elseif parsed.kind === :workspace_search
                shown = chatWorkspaceSearchReply(sess, parsed)
            elseif parsed.kind === :spawn_child || parsed.kind === :spawn_sibling
                shown = chatSpawnReply(sess, parsed)
            elseif parsed.kind === :open_file
                shown = chatOpenFileReply(sess, parsed)
            else
                shown = parsed.text
            end
            # NEVER fall back to the raw reply: a thinking-only reply would be
            # shown as "<thinking>…</thinking>" in the agent's voice.
            wv === nothing || pushAgentEventToWindow(wv, AgentProgressEvent(sess.id, ""))
            shown = isempty(strip(shown)) ?
                    "The model returned no answer. Try again or rephrase the request." :
                    shown
            ev = AgentTextEvent(sess.id, shown)
            recordAgentEvent!(conv, ev)
            wv === nothing || pushAgentEventToWindow(wv, ev)
            setSessionStatus!(sess, "idle")
        catch err
            setSessionStatus!(sess, "error")
            wv === nothing || pushAgentEventToWindow(wv, AgentProgressEvent(sess.id, ""))
            wv === nothing || pushAgentEventToWindow(wv,
                AgentStatusEvent(sess.id, "chat failed: " * sprint(showerror, err), :error))
        end
        return nothing
    end
    return true
end

"""
    chatSessionTurn!(wv, text, tab, session_id) -> Bool

The assist binding's 4-argument handler: route to the requested ChatSession
(child chat tab) or the root.
"""
function chatSessionTurn!(wv, text::AbstractString, tab::AbstractString = "",
                          session_id::AbstractString = "",
                          pdf_selection::AbstractString = "")
    sid = String(session_id)
    root = ensureRootChatSession!()
    (isempty(sid) || sid == root.id) && return chatOnlyTurn!(wv, text, tab, pdf_selection)
    s = sessionForId(sid)
    if s isa ChatSession
        s.kind == :world && return worldChatTurn!(s, wv, text, tab)
        s.kind == :canvas && return canvasChatTurn!(s, wv, text, tab)
        s.kind == :targets && return targetChatTurn!(s, wv, text, tab)
        return chatTurnFor!(s, wv, text, tab, pdf_selection)
    end
    layer = s === nothing ? nothing : FlootyAbstract.session_layer_for_session!(s)
    layer !== nothing && layer.chat !== nothing &&
        return FlootyAbstract.session_chat_turn!(s, wv, text, tab, pdf_selection)
    return chatOnlyTurn!(wv, text, tab, pdf_selection)
end

"Copy the driver chat session's transcript into `sess` (default: root chat)."
function seedChatThreadInto!(sess, from = nothing)
    chat = from === nothing ? rootChatSession() : from
    chat === nothing && return false
    msgs = FlootyAbstract.get_messages(conversationOf(chat))
    isempty(msgs) && return false
    conv = conversationFor(sess)
    copied = 0
    for item in msgs
        m = item.message
        content = something(m.content, "")
        isempty(strip(content)) && continue
        if m.role == "user"
            recordTask!(conv, content)
        else
            recordAgentEvent!(conv, AgentTextEvent(sessionIdFor(sess), content))
        end
        copied += 1
    end
    return copied > 0
end
