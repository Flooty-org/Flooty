# typstTurn.jl — the typst compound session's own agent turn.
#
# Common visibility, mirroring the terminal sessions: every turn embeds an
# EDITOR VIEW block that is exactly what the user sees (the mounted
# CodeMirror document), plus the compiler's diagnostics (the "outcomes" of
# the previous turn). There is no separate hidden state to consult; when the
# agent "edits", the editor and the PDF visibly change in front of both.
#
# Actions the model may emit (one JSON object per turn):
#   {"action":"setDocument","content":"<entire new document>"}  replace all
#   {"action":"save"}                                            persist + compile + refresh PDF
#   {"action":"gotoLine","line":<1-based>}                        jump the user's caret
#   {"action":"reply","text":"<answer>"}                          answer the user
#   {"action":"done","summary":"<what happened>"}

# Byte cap for the VIEW's document body. Documents in this surface are small;
# when one balloons we keep the tail (where the edits are) cut at a line
# boundary, exactly like _lineAlignedTail.
const TYPST_VIEW_TRUNC_BYTES = 60000

function editorViewSnapshot(editor::FlootyEditor.EditorSession,
                            project::FlootyTypst.TypstProject)
    body = editor.content
    if ncodeunits(body) > TYPST_VIEW_TRUNC_BYTES
        # keep the tail (where the edits are), cut at a line boundary —
        # the same policy as the terminal's outputTail on a budget
        truncated = true
        pos = lastindex(body)
        acc = 0
        while true
            acc += ncodeunits(string(body[pos]))
            acc >= TYPST_VIEW_TRUNC_BYTES && break
            p = prevind(body, pos)
            p == pos && break
            pos = p
        end
        nl = findnext(==('\n'), body, pos)
        body = nl === nothing ? body[pos:end] : body[nextind(body, nl):end]
    else
        truncated = false
    end
    lines = count(==('\n'), editor.content) + 1
    diags = project.diagnostics
    io = IOBuffer()
    println(io, "EDITOR VIEW (you see exactly this; the user sees the same document):")
    println(io, "file=", editor.path, " language=", editor.language,
            " lines=", lines, " bytes=", ncodeunits(editor.content),
            " caret=line ", editor.line, " col ", editor.column,
            " selection=", editor.selection_start, "..", editor.selection_end,
            " dirty=", editor.dirty)
    println(io, "typst=", project.status, " diagnostics=", length(diags))
    for diag in diags[1:min(end, 8)]
        println(io, "  ", isempty(diag.file) ? editor.path : diag.file,
                ":", diag.line, ":", diag.column, " ", diag.severity, " ", diag.message)
    end
    tabs = try FlootyEditor.editor_tabs_snapshot() catch; "" end
    isempty(tabs) || println(io, tabs)
    if truncated
        println(io, "*** document truncated to the last ", TYPST_VIEW_TRUNC_BYTES,
                " bytes at a line boundary; the beginning is not shown ***")
    end
    println(io, "document:")
    print(io, body)
    return String(take!(io))
end

const TYPST_SYSTEM_PROMPT = """
You are Flooty driving a TYPST SESSION: a live Typst document open in an
editor the user is watching, with a PDF preview beside it. The user and you
see the SAME document; your edits appear in their editor and the PDF refreshes
automatically. You are NOT in a terminal: there is no shell, nothing to run,
no pager. Do not emit shell commands.

Each turn you receive (or have already received) an EDITOR VIEW: the file
name, caret, dirty flag, the compiler's diagnostics, and the full document.
Reply with EXACTLY ONE JSON object and nothing else:
{"action":"setDocument","content":"<the ENTIRE new document>"}   replace all text
{"action":"save"}                                                persist + compile + refresh PDF
{"action":"gotoLine","line":<1-based line number>}                move the user's caret there
{"action":"spawnSibling","session_type":"terminal|chat|editor|browser|pdf|filetree","task":"<optional task>","path":"<file/url>"}  spawn a sibling interface of THIS session, sharing its space/workspace
{"action":"spawnChild","session_type":"terminal|chat|editor|browser|pdf|filetree","task":"<precise task>","path":"<file/url>"}  delegate to a child subagent session (own context, reports back)
{"action":"reply","text":"<answer to the user>"}                  answer, still open
{"action":"done","summary":"<what happened>"}                     finish the task

CONTEXT BUDGET: the document in the EDITOR VIEW is your canvas. A survey, an
article or a report is EXPECTED to be written with setDocument — write the
whole document, complete and self-contained, in one or a few actions. Working
section-by-section with setDocument is fine; do not dribble single characters.
Each setDocument is saved, compiled and the PDF preview is refreshed before
your next turn; the next EDITOR VIEW (and its `diagnostics=` line) is the
result of what you wrote — iterate until diagnostics=0.

Comments may appear as MONITOR NOTE lines, e.g. "[pdf] note: <text> [on: <quoted>]".
They are the user's annotations on the PDF preview — they can be a reminder to
themselves, a suggestion, or a question/request for you. When asked to address
comments (or when a comment clearly requests a change), edit the document to
address it and say what you did. If a comment is not addressed to you, leave it
alone. User edits in the editor arrive as [editor] notes; the EDITOR VIEW
already reflects the current document — trust it over memory.
Tool results appear as TOOL RESULT user messages. Unsupported actions change
nothing and are reported as such. Never claim a write happened unless a
setDocument action returned a TOOL RESULT ok line.
"""

function parseTypstAction(reply::AbstractString)
    raw = stripThinking(String(reply))
    act = extractActionJson(raw)
    if act === nothing
        try
            jsonObj = JSON.parse(strip(raw))
            jsonObj isa JSON.Object && (act = jsonObj)
        catch
        end
    end
    act === nothing && return (kind = :chat, line = 0, text = String(strip(stripProviderMarkup(raw))))
    kind = lowercase(strip(String(getstr(act, "action", ""))))
    if kind == "setdocument" || kind == "set_document" || kind == "write"
        content = String(get(act, :content, get(act, "content", "")))
        return (kind = :setDocument, line = 0, text = content)
    elseif kind == "save"
        return (kind = :save, line = 0, text = String(getstr(act, "path", getstr(act, "file", ""))))
    elseif kind == "gotoline" || kind == "goto"
        n = try
            Int(get(act, :line, get(act, "line", 1)))
        catch
            1
        end
        return (kind = :gotoLine, line = n, text = "")
    elseif kind == "switchtab" || kind == "switch_tab" || kind == "activatetab"
        n = try Int(get(act, :line, get(act, "line", 0))) catch; 0 end
        return (kind = :switchTab, line = n, text = String(getstr(act, "path", getstr(act, "file", ""))),
                path = String(getstr(act, "path", getstr(act, "file", ""))),
                end_line = 0, parent_id = "")
    elseif kind == "openfile" || kind == "open_file" || kind == "open"
        p = String(getstr(act, "path", getstr(act, "file", "")))
        return (kind = :openFile, line = 0, text = p, path = p,
                end_line = 0, parent_id = String(getstr(act, "folder_id", "")))
    elseif kind == "workspacesearch" || kind == "search" || kind == "find"
        return (kind = :workspaceSearch, line = 0,
                text = String(getstr(act, "query", getstr(act, "text", getstr(act, "pattern", "")))),
                path = "", end_line = 0, parent_id = "")
    elseif kind == "comment" || kind == "review_comment"
        firstLine = try Int(get(act, :line, get(act, "line", 1))) catch; 1 end
        lastLine = try Int(get(act, :end_line, get(act, "end_line", firstLine))) catch; firstLine end
        return (kind = :comment, line = firstLine, text = String(getstr(act, "body", getstr(act, "text", ""))),
                path = String(getstr(act, "path", "")), end_line = lastLine,
                parent_id = String(getstr(act, "parent_id", getstr(act, "parent", ""))))
    elseif kind == "spawnchild" || kind == "spawn_child" || kind == "child"
        return (kind = :spawnChild, line = 0, text = String(getstr(act, "task", "")),
                path = String(getstr(act, "path", "")),
                end_line = 0, parent_id = String(getstr(act, "session_type", getstr(act, "type", "chat"))))
    elseif kind == "spawnsibling" || kind == "spawn_sibling" || kind == "sibling"
        return (kind = :spawnSibling, line = 0, text = String(getstr(act, "task", "")),
                path = String(getstr(act, "path", "")),
                end_line = 0, parent_id = String(getstr(act, "session_type", getstr(act, "type", "editor"))))
    elseif kind == "reply"
        return (kind = :chat, line = 0, text = String(getstr(act, "text", get(act, "reply", ""))))
    elseif kind == "done"
        return (kind = :done, line = 0, text = String(getstr(act, "summary", get(act, "text", ""))))
    end
    (kind = :unsupported, line = 0, text = kind)
end

function pushEditorToolEvent(wv, sess, tool::AbstractString, detail::AbstractString; ok::Bool = true)
    try
        trajectoryToolCall!(sess, String(tool), String(detail))
        trajectoryToolResult!(sess, ok, String(detail))
    catch err
        @debug "typst trajectory tool failed" exception = err
    end
    if wv !== nothing
        id = string(uuid4())
        pushAgentEventToWindow(wv, AgentToolCallEvent(sess.id, id, String(tool), String(detail)))
        pushAgentEventToWindow(wv, AgentToolResultEvent(sess.id, id, ok, String(detail)))
    end
end

"Push the Julia-side document into the visible CodeMirror (user sees it immediately)."
function pushEditorDocumentToWindow(wv, editor::FlootyEditor.EditorSession; saved::Bool = true)
    wv === nothing && return false
    payload = Dict(
        "session" => editor.id,
        "path" => editor.path,
        "projectRoot" => editor.project_root,
        "content" => editor.content,
        "language" => editor.language,
        "saved" => saved)
    script = "if (window.editorLayer && typeof window.editorLayer.open === 'function') window.editorLayer.open(\"" * FlootyPTYLayer.escapeJsString(editor.id) *
             "\", JSON.parse(\"" * FlootyPTYLayer.escapeJsString(JSON.json(payload)) * "\"));"
    FlootyPTYLayer.Webviews.dispatch(wv) do
        FlootyPTYLayer.Webviews.eval!(wv, script)
    end
    return true
end

function pushEditorCaretToWindow(wv, line::Integer)
    wv === nothing && return false
    n = max(1, Int(line))
    script = "(function(){var v=window.editorLayer&&window.editorLayer.api&&window.editorLayer.api()&&window.editorLayer.api().view;" *
             "if(!v){return;}var d=v.state.doc;var n=Math.min(" * string(n) * ",d.lines);var l=d.line(n);" *
             "v.dispatch({selection:{anchor:l.from},scrollIntoView:true});})()"
    FlootyPTYLayer.Webviews.dispatch(wv) do
        FlootyPTYLayer.Webviews.eval!(wv, script)
    end
    return true
end

function pushEditorReviewRefresh(wv)
    wv === nothing && return false
    script = "(function(){var a=window.editorLayer&&window.editorLayer.api&&window.editorLayer.api();" *
             "if(a&&typeof a.refreshReview==='function'){a.refreshReview();}})()"
    FlootyPTYLayer.Webviews.dispatch(wv) do
        FlootyPTYLayer.Webviews.eval!(wv, script)
    end
    return true
end

"Drive one typst/editor turn: execute actions, then reply. Mirrors pdfTurnFor!."
function typstTurnFor!(sess::TypstSession, wv, text::AbstractString,
                       tab::AbstractString = "", pdf_selection::AbstractString = "")
    project = try
        FlootyTypst.typst_project(sess.id)
    catch err
        wv === nothing || pushAgentEventToWindow(wv, AgentStatusEvent(sess.id,
            "typst project not found: " * sprint(showerror, err), :error))
        return false
    end
    editor = try
        FlootyEditor.editor_session(project.editor_id)
    catch err
        wv === nothing || pushAgentEventToWindow(wv, AgentStatusEvent(sess.id,
            "editor not found: " * sprint(showerror, err), :error))
        return false
    end
    startTypstMonitor!(sess, wv)
    trajectoryTask!(sess, text)
    noteUserMessage!(sess, text)
    conv = conversationFor(sess.id)
    recordTask!(conv, text)
    sessionCfg = sessionModelConfig(sess)
    conv.model = sessionCfg.actorModel
    setSessionStatus!(sess, "thinking")
    @async begin
        try
            fn = BROWSER_COMPLETE[]
            if fn === nothing
                thinkAll = Ref("")
                fn = makeCompleteFn(sessionCfg, sessionCfg.actorModel;
                    onThinking = chunk -> begin
                        thinkAll[] *= String(chunk)
                        return wv === nothing ? nothing :
                            pushAgentEventToWindow(wv,
                                AgentThinkingDeltaEvent(sess.id, thinkAll[]))
                    end)
            end
            msgs = OllamaMessage[OllamaMessage(role = "system",
                content = TYPST_SYSTEM_PROMPT * "\n\n" * editorViewSnapshot(editor, project))]
            isempty(strip(String(pdf_selection))) || push!(msgs,
                OllamaMessage(role = "system",
                    content = "SELECTED PDF TEXT:\n" * String(pdf_selection)))
            for n in takeParentNotes!(sess.id)
                push!(msgs, OllamaMessage(role = "user", content = "STEER: " * n))
            end
            # Monitor notes: the ambient/user-facing monitors drain what the
            # user did on this surface since the last turn (typst source edits,
            # PDF annotations/navigation) — same channel as [terminal] notes.
            for n in takeMonitorNotes!(sess)
                push!(msgs, OllamaMessage(role = "user", content = "MONITOR NOTE: " * n))
            end
            for child in sess.children
                cchild = try
                    sessionForId(child)
                catch
                    nothing
                end
                cchild isa PDFSession || continue
                for n in takeMonitorNotes!(cchild)
                    push!(msgs, OllamaMessage(role = "user", content = "MONITOR NOTE: " * n))
                end
            end
            append!(msgs, conversationContext(conv))
            push!(msgs, OllamaMessage(role = "user", content = "TASK: " * text))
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
            wv === nothing || pushAgentEventToWindow(
                wv, AgentContextUsageEvent(sess.id, ctxUse.tokens, ctxUse.limit))
            finalText = ""
            complete = false
            for step in 1:12
                wv === nothing || pushAgentEventToWindow(
                    wv, AgentProgressEvent(sess.id, "agent editing…"))
                reply = _offthread(() -> fn(msgs))
                thinking = extractThinking(reply)
                if !isempty(strip(thinking))
                    wv === nothing || pushAgentEventToWindow(
                        wv, AgentThinkingEvent(sess.id, strip(thinking)))
                end
                parsed = parseTypstAction(reply)
                local detail = ""
                local toolOk = true
                if parsed.kind === :setDocument
                    content = String(parsed.text)
                    if isempty(strip(content))
                        detail = "setDocument received empty content — tool NOT applied"
                        toolOk = false
                    else
                        FlootyEditor.set_content!(editor, content; source = "agent")
                        try
                            pushEditorDocumentToWindow(wv, editor; saved = true)
                        catch err
                            @debug "typst editor push failed" exception = err
                        end
                        try
                            FlootyTypst.compile_project!(project)
                        catch err
                            @debug "typst agent compile failed" exception = err
                        end
                        try
                            pushPdfBytesToWindow(project; wv = wv)
                        catch err
                            @debug "typst agent PDF push failed" exception = err
                        end
                        ndiag = length(project.diagnostics)
                        dstr = String[]
                        for diag in project.diagnostics[1:min(end, 8)]
                            push!(dstr, string(diag.line, ":", diag.column, " ", diag.severity, " ", diag.message))
                        end
                        detail = "document replaced (" * string(ncodeunits(content)) * " bytes); " *
                                 (ndiag == 0 ? "compiled clean" : "diagnostics=" * string(ndiag) * ": " * join(dstr, " | "))
                        toolOk = true
                    end
                elseif parsed.kind === :save
                    try
                        FlootyTypst.compile_project!(project)
                        try
                            pushPdfBytesToWindow(project; wv = wv)
                        catch err
                            @debug "typst agent PDF push failed" exception = err
                        end
                        ndiag = length(project.diagnostics)
                        dstr = String[]
                        for diag in project.diagnostics[1:min(end, 8)]
                            push!(dstr, string(diag.line, ":", diag.column, " ", diag.severity, " ", diag.message))
                        end
                        detail = ndiag == 0 ? "saved and compiled clean" :
                                 "saved; diagnostics=" * string(ndiag) * ": " * join(dstr, " | ")
                        toolOk = ndiag == 0
                    catch err
                        detail = "save failed: " * sprint(showerror, err)
                        toolOk = false
                    end
                elseif parsed.kind === :gotoLine
                    n = max(1, Int(parsed.line))
                    try
                        FlootyEditor.set_selection!(editor, 0, 0; line = n, column = 1)
                    catch err
                        @debug "typst gotoLine (Julia) failed" exception = err
                    end
                    try
                        pushEditorCaretToWindow(wv, n)
                    catch err
                        @debug "typst gotoLine (JS) failed" exception = err
                    end
                    detail = "caret line " * string(n)
                    toolOk = true
                elseif parsed.kind === :spawnChild || parsed.kind === :spawnSibling
                    rel = parsed.kind === :spawnSibling ? :sibling : :child
                    child = spawnRelativeSession!(sess; relation = rel,
                        kind = _spawn_kind(parsed.parent_id), task = parsed.text, path = parsed.path)
                    if child === nothing
                        detail = "could not spawn " * String(parsed.parent_id) * " " * String(rel)
                        toolOk = false
                    else
                        detail = "spawned " * String(parsed.parent_id) * " " * String(rel) * " " * String(child.id)
                    end
                elseif parsed.kind === :chat || parsed.kind === :done
                    finalText = strip(String(parsed.text))
                    complete = true
                    detail = strip(String(parsed.text))
                    toolOk = true
                else
                    detail = "unsupported action: " * String(parsed.text)
                    toolOk = false
                    finalText = "The typst agent returned an unsupported action: " * String(parsed.text)
                    complete = true
                end
                if !complete
                    push!(msgs, OllamaMessage(role = "assistant", content = String(reply)))
                    push!(msgs, OllamaMessage(role = "user", content = "TOOL RESULT: " * detail))
                end
                pushEditorToolEvent(wv, sess, parsed.kind == :chat ? "agent" : String(parsed.kind), detail; ok = toolOk)
                if parsed.kind === :setDocument || parsed.kind === :save
                    # next turn sees the fresh document/diagnostics
                    push!(msgs, OllamaMessage(role = "user",
                        content = "EDITOR VIEW:\n" * editorViewSnapshot(editor, project)))
                end
                complete && break
            end
            if !complete
                finalText = "The typst agent stopped after too many actions."
            end
            isempty(strip(String(finalText))) && (finalText = "Done.")
            wv === nothing || pushAgentEventToWindow(wv, AgentProgressEvent(sess.id, ""))
            ev = AgentTextEvent(sess.id, String(finalText))
            recordAgentEvent!(conv, ev)
            wv === nothing || pushAgentEventToWindow(wv, ev)
            setSessionStatus!(sess, "idle")
        catch err
            try
                @error "typst turn failed" exception = (err, catch_backtrace())
            catch
            end
            setSessionStatus!(sess, "error")
            wv === nothing || pushAgentEventToWindow(wv, AgentProgressEvent(sess.id, ""))
            wv === nothing || pushAgentEventToWindow(wv,
                AgentStatusEvent(sess.id, "typst failed: " * sprint(showerror, err), :error))
        end
        return nothing
    end
    return true
end

function startTypstMonitor!(sess::TypstSession, wv = nothing)
    try
        startChatMonitor!(sess.id; note_key = sess, wv = wv)
    catch err
        @debug "typst chat monitor attach failed" exception = err
    end
    try
        startTrajectoryMonitor!(sess)
    catch err
        @debug "typst trajectory monitor attach failed" exception = err
    end
    return true
end

# ---- standalone editor turns ------------------------------------------------
# The generic editor uses the same document-visible contract as Typst, minus
# the compiler/PDF. This keeps chat in an Editor tab on that tab's own session
# instead of silently falling back to the root chat.

function editorViewSnapshot(editor::FlootyEditor.EditorSession)
    body = editor.content
    if ncodeunits(body) > TYPST_VIEW_TRUNC_BYTES
        truncated = true
        pos = lastindex(body)
        acc = 0
        while true
            acc += ncodeunits(string(body[pos]))
            acc >= TYPST_VIEW_TRUNC_BYTES && break
            p = prevind(body, pos)
            p == pos && break
            pos = p
        end
        nl = findnext(==('\n'), body, pos)
        body = nl === nothing ? body[pos:end] : body[nextind(body, nl):end]
    else
        truncated = false
    end
    lines = count(==('\n'), editor.content) + 1
    io = IOBuffer()
    println(io, "EDITOR VIEW (you see exactly this; the user sees the same document):")
    println(io, "file=", editor.path, " language=", editor.language,
            " lines=", lines, " bytes=", ncodeunits(editor.content),
            " caret=line ", editor.line, " col ", editor.column,
            " selection=", editor.selection_start, "..", editor.selection_end,
            " dirty=", editor.dirty)
    tabs = try FlootyEditor.editor_tabs_snapshot() catch; "" end
    isempty(tabs) || println(io, tabs)
    if truncated
        println(io, "*** document truncated to the last ", TYPST_VIEW_TRUNC_BYTES,
                " bytes at a line boundary; the beginning is not shown ***")
    end
    println(io, "document:")
    print(io, body)
    return String(take!(io))
end

const EDITOR_SYSTEM_PROMPT = """
You are Flooty driving a TEXT EDITOR SESSION: a live document open in an editor
the user is watching. The user and you see the SAME document; your edits appear
in their editor. You are NOT in a terminal: there is no shell, nothing to run,
no pager. Do not emit shell commands.

Each turn you receive (or have already received) an EDITOR VIEW: the file name,
caret, dirty flag, and the full document. Reply with EXACTLY ONE JSON object
and nothing else:
{"action":"setDocument","content":"<the ENTIRE new document>"}   replace all text
{"action":"save","path":"<optional relative/absolute path>"}    persist the document (save-as when path differs)
{"action":"comment","path":"<file>","line":N,"end_line":N,"parent_id":"<optional>","body":"<text>"}
                                                                 add an inline review comment/reply
{"action":"gotoLine","line":<1-based line number>}                move the user's caret
{"action":"switchTab","path":"<open tab path>","line":<optional 1-based>}  switch to an already-open editor tab (the EDITOR VIEW lists them under EDITOR TABS), optionally jumping to a line — use this to visit a comment's file, e.g. switchTab to a comment's path then gotoLine
{"action":"openFile","path":"<relative/absolute/bare filename>","folder_id":"<optional>"}  open a workspace file in a new tab (resolves across ALL workspace folders; bare filenames are searched everywhere)
{"action":"workspaceSearch","query":"<string>"}                   search workspace file CONTENTS for a string; the TOOL RESULT lists folder_id + path matches — openFile the hits to inspect them
{"action":"spawnSibling","session_type":"terminal|chat|editor|browser|pdf|filetree","task":"<optional task>","path":"<file/url>"}  spawn a sibling interface of THIS session, sharing its space/workspace
{"action":"spawnChild","session_type":"terminal|chat|editor|browser|pdf|filetree","task":"<precise task>","path":"<file/url>"}  delegate to a child subagent session (own context, reports back)
{"action":"reply","text":"<answer to the user>"}                  answer, still open
{"action":"done","summary":"<what happened>"}                     finish the task

Comments may appear as MONITOR NOTE lines. User edits arrive as [editor] notes;
the EDITOR VIEW already reflects the current document — trust it over memory.
Tool results appear as TOOL RESULT user messages. Unsupported actions change
nothing and are reported as such. Never claim a write happened unless a save
action returned a TOOL RESULT ok line.
"""

function startEditorMonitor!(sess::FlootyEditor.EditorSession, wv = nothing)
    try
        startChatMonitor!(sess.id; note_key = sess, wv = wv)
    catch err
        @debug "editor chat monitor attach failed" exception = err
    end
    try
        startTrajectoryMonitor!(sess)
    catch err
        @debug "editor trajectory monitor attach failed" exception = err
    end
    return true
end

function editorTurnFor!(sess::FlootyEditor.EditorSession, wv, text::AbstractString,
                        tab::AbstractString = "", selection::AbstractString = "")
    startEditorMonitor!(sess, wv)
    trajectoryTask!(sess, text)
    noteUserMessage!(sess, text)
    conv = conversationFor(sess.id)
    recordTask!(conv, text)
    sessionCfg = sessionModelConfig(sess)
    conv.model = sessionCfg.actorModel
    sess.status = "thinking"
    @async begin
        try
            fn = BROWSER_COMPLETE[]
            if fn === nothing
                thinkAll = Ref("")
                fn = makeCompleteFn(sessionCfg, sessionCfg.actorModel;
                    onThinking = chunk -> begin
                        thinkAll[] *= String(chunk)
                        return wv === nothing ? nothing :
                            pushAgentEventToWindow(wv,
                                AgentThinkingDeltaEvent(sess.id, thinkAll[]))
                    end)
            end
            msgs = OllamaMessage[OllamaMessage(role = "system",
                content = EDITOR_SYSTEM_PROMPT * "\n\n" * editorViewSnapshot(sess))]
            isempty(strip(String(selection))) || push!(msgs,
                OllamaMessage(role = "system",
                    content = "SELECTED TEXT:\n" * String(selection)))
            reviewNote = try
                workspaceReviewCommentsForSession(sess)
            catch
                ""
            end
            isempty(reviewNote) || push!(msgs, OllamaMessage(
                role = "user",
                content = "REVIEW COMMENTS (address these before finishing):\n" * reviewNote))
            for n in takeParentNotes!(sess.id)
                push!(msgs, OllamaMessage(role = "user", content = "STEER: " * n))
            end
            for n in takeMonitorNotes!(sess)
                push!(msgs, OllamaMessage(role = "user", content = "MONITOR NOTE: " * n))
            end
            append!(msgs, conversationContext(conv))
            push!(msgs, OllamaMessage(role = "user", content = "TASK: " * text))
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
            wv === nothing || pushAgentEventToWindow(
                wv, AgentContextUsageEvent(sess.id, ctxUse.tokens, ctxUse.limit))
            finalText = ""
            complete = false
            for step in 1:12
                wv === nothing || pushAgentEventToWindow(
                    wv, AgentProgressEvent(sess.id, "agent editing…"))
                reply = _offthread(() -> fn(msgs))
                thinking = extractThinking(reply)
                if !isempty(strip(thinking))
                    wv === nothing || pushAgentEventToWindow(
                        wv, AgentThinkingEvent(sess.id, strip(thinking)))
                end
                parsed = parseTypstAction(reply)
                local detail = ""
                local toolOk = true
                if parsed.kind === :setDocument
                    content = String(parsed.text)
                    if isempty(strip(content))
                        detail = "setDocument received empty content — tool NOT applied"
                        toolOk = false
                    else
                        FlootyEditor.set_content!(sess, content; source = "agent")
                        try
                            pushEditorDocumentToWindow(wv, sess; saved = false)
                        catch err
                            @debug "editor push failed" exception = err
                        end
                        detail = "document replaced (" * string(ncodeunits(content)) * " bytes)"
                    end
                elseif parsed.kind === :save
                    content = sess.content
                    requested = strip(String(parsed.text))
                    target = isempty(requested) ? sess.path : requested
                    if !isempty(sess.project_root) && !isabspath(target)
                        target = joinpath(sess.project_root, target)
                    end
                    if isempty(target) || isdir(target)
                        detail = "save failed: no file path"
                        toolOk = false
                    else
                        ok, info = _write_editor_file!(sess, target, content)
                        if ok
                            written = abspath(String(info))
                            if written != sess.path
                                FlootyEditor.set_file!(sess, written; read_content = false, allow_missing = true)
                                FlootyEditor.set_content!(sess, content; source = "viewer")
                            end
                            FlootyEditor.mark_saved!(sess; path = written)
                            try
                                pushEditorDocumentToWindow(wv, sess; saved = true)
                            catch err
                                @debug "editor push after save failed" exception = err
                            end
                            notifyParentOfChild!(sess, "save", "saved " * written; source = :editor)
                            detail = "saved " * written
                        else
                            detail = "save failed: " * String(info)
                            toolOk = false
                        end
                    end
                elseif parsed.kind === :gotoLine
                    n = max(1, Int(parsed.line))
                    try
                        FlootyEditor.set_selection!(sess, 0, 0; line = n, column = 1)
                    catch err
                        @debug "editor gotoLine (Julia) failed" exception = err
                    end
                    try
                        pushEditorCaretToWindow(wv, n)
                    catch err
                        @debug "editor gotoLine (JS) failed" exception = err
                    end
                    detail = "caret line " * string(n)
                elseif parsed.kind === :comment
                    path = isempty(strip(String(parsed.path))) ? sess.path : String(parsed.path)
                    if !isempty(sess.project_root) && !isabspath(path)
                        path = joinpath(sess.project_root, path)
                    end
                    try
                        FlootyEditor.add_review_comment!(sess, path, parsed.line, parsed.text;
                            end_line = parsed.end_line,
                            parent_id = parsed.parent_id,
                            author = "agent")
                        pushEditorReviewRefresh(wv)
                        notifyParentOfChild!(sess, "comment",
                            "review comment at " * path * ":" * string(parsed.line) * " — " * parsed.text;
                            source = :editor)
                        detail = "review comment added at " * path * ":" * string(parsed.line)
                    catch err
                        detail = "review comment failed: " * sprint(showerror, err)
                        toolOk = false
                    end
                elseif parsed.kind === :switchTab
                    target = String(parsed.path)
                    switched = try
                        switchEditorTabInWindow(target)
                    catch err
                        @debug "editor switchTab failed" exception = err
                        false
                    end
                    if switched
                        sleep(0.5)   # let the JS 'select' event sync this session's file/content
                        n = Int(parsed.line)
                        if n > 0
                            try
                                FlootyEditor.set_selection!(sess, 0, 0; line = n, column = 1)
                            catch err
                                @debug "editor switchTab gotoLine (Julia) failed" exception = err
                            end
                            try
                                pushEditorCaretToWindow(wv, n)
                            catch err
                                @debug "editor switchTab gotoLine (JS) failed" exception = err
                            end
                            detail = "switched to tab " * target * " at line " * string(n)
                        else
                            detail = "switched to tab " * target
                        end
                    else
                        detail = "could not switch to tab " * target *
                                 " (no editor window, or tab not open — openFile it first)"
                        toolOk = false
                    end
                elseif parsed.kind === :openFile
                    okA, contentA, resolved = readWorkspaceFileAnyFolder(_workspaceKey(sess), parsed.path;
                        preferredFolderId = String(parsed.parent_id))
                    if !okA
                        detail = "could not find " * String(parsed.path) * " in any workspace folder"
                        toolOk = false
                    else
                        try
                            FlootyEditor.set_file!(sess, resolved; read_content = false, allow_missing = true)
                            FlootyEditor.set_content!(sess, contentA; source = "agent")
                            FlootyEditor.mark_saved!(sess; path = resolved)
                            pushEditorDocumentToWindow(wv, sess; saved = true)
                            detail = "opened " * resolved
                        catch err
                            detail = "open failed: " * sprint(showerror, err)
                            toolOk = false
                        end
                    end
                elseif parsed.kind === :workspaceSearch
                    okS, hits = try
                        searchWorkspaceFiles(_workspaceKey(sess), parsed.text)
                    catch err
                        (false, Any[])
                    end
                    if !okS || isempty(hits)
                        detail = "no matches for \"" * String(parsed.text) * "\" in workspace files"
                    else
                        lines = String[]
                        for h in hits[1:min(end, 50)]
                            push!(lines, "  " * string(get(h, "folder_id", "?")) * ": " * string(get(h, "file", "?")))
                        end
                        detail = "matches (folder_id: path — openFile to inspect):\n" * join(lines, "\n")
                    end
                elseif parsed.kind === :spawnChild || parsed.kind === :spawnSibling
                    rel = parsed.kind === :spawnSibling ? :sibling : :child
                    child = spawnRelativeSession!(sess; relation = rel,
                        kind = _spawn_kind(parsed.parent_id), task = parsed.text, path = parsed.path)
                    if child === nothing
                        detail = "could not spawn " * String(parsed.parent_id) * " " * String(rel)
                        toolOk = false
                    else
                        detail = "spawned " * String(parsed.parent_id) * " " * String(rel) * " " * String(child.id)
                    end
                elseif parsed.kind === :chat || parsed.kind === :done
                    finalText = strip(String(parsed.text))
                    complete = true
                    detail = strip(String(parsed.text))
                else
                    detail = "unsupported action: " * String(parsed.text)
                    toolOk = false
                    finalText = "The editor agent returned an unsupported action: " * String(parsed.text)
                    complete = true
                end
                if !complete
                    push!(msgs, OllamaMessage(role = "assistant", content = String(reply)))
                    push!(msgs, OllamaMessage(role = "user", content = "TOOL RESULT: " * detail))
                end
                pushEditorToolEvent(wv, sess, parsed.kind == :chat ? "agent" : String(parsed.kind), detail; ok = toolOk)
                if parsed.kind === :setDocument || parsed.kind === :save ||
                   parsed.kind === :switchTab || parsed.kind === :openFile
                    push!(msgs, OllamaMessage(role = "user",
                        content = "EDITOR VIEW:\n" * editorViewSnapshot(sess)))
                end
                complete && break
            end
            if !complete
                finalText = "The editor agent stopped after too many actions."
            end
            isempty(strip(String(finalText))) && (finalText = "Done.")
            wv === nothing || pushAgentEventToWindow(wv, AgentProgressEvent(sess.id, ""))
             ev = AgentTextEvent(sess.id, String(finalText))
             recordAgentEvent!(conv, ev)
             wv === nothing || pushAgentEventToWindow(wv, ev)
             notifyParentOfChild!(sess, "summary", String(finalText); source = :editor)
             sess.status = "idle"
        catch err
            try
                @error "editor turn failed" exception = (err, catch_backtrace())
            catch
            end
            sess.status = "error"
            wv === nothing || pushAgentEventToWindow(wv, AgentProgressEvent(sess.id, ""))
            wv === nothing || pushAgentEventToWindow(wv,
                AgentStatusEvent(sess.id, "editor failed: " * sprint(showerror, err), :error))
        end
        return nothing
    end
    return true
end
