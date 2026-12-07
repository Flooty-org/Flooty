# mainSession.jl — synthetic root, per-main context and role registration.
#
# A main session owns a context and may have main children (tree) and utility
# neighbors (graph). The root orchestrator is a synthetic node: it owns root
# utilities and routes cross-main calls. This is additive; FLOOTY_MAIN_SESSIONS
# gates registration so existing behavior is unchanged until the migration.

mainSessionsEnabled() = lowercase(strip(get(ENV, "FLOOTY_MAIN_SESSIONS", ""))) in ("1", "true", "yes", "on")

Base.@kwdef mutable struct MainContext
    id::String
    conversation_id::String = ""
    agent_config::AgentModelConfig = AGENT_CONFIG[]
    workspace_id::String = ""
    context_kind::Symbol = :conversation
    branch_id::String = "root"
    utility_ids::Vector{String} = String[]
    child_summaries::Vector{String} = String[]
    created_at::Float64 = time()
end

struct RootOrchestrator
    id::String
    main_ids::Vector{String}
    utility_ids::Vector{String}
end

const MAIN_CONTEXTS = Dict{String,MainContext}()
const MAIN_CONTEXTS_LOCK = ReentrantLock()
const ROOT = Ref{Union{Nothing,RootOrchestrator}}(nothing)
const ROOT_LOCK = ReentrantLock()
const ROOT_CHILD_SUMMARIES = String[]

ensureRootOrchestrator!() = lock(ROOT_LOCK) do
    held = ROOT[]
    held === nothing || return held
    held = RootOrchestrator("root", String[], String[])
    ROOT[] = held
    return held
end

rootOrchestrator() = ROOT[] === nothing ? ensureRootOrchestrator!() : ROOT[]

function ensureMainContext!(sess)
    id = String(sess.id)
    return lock(MAIN_CONTEXTS_LOCK) do
        held = get(MAIN_CONTEXTS, id, nothing)
        held === nothing || return held
        cfg = try sessionModelConfig(sess) catch; AGENT_CONFIG[] end
        ws = try string(workspaceFor(sess).id) catch; "" end
        ctx = MainContext(id = id, conversation_id = id, agent_config = cfg,
                          workspace_id = ws,
                          context_kind = sessionContextKind(sess))
        MAIN_CONTEXTS[id] = ctx
        return ctx
    end
end

mainContext(id::AbstractString) = lock(MAIN_CONTEXTS_LOCK) do
    get(MAIN_CONTEXTS, String(id), nothing)
end

mainAgentConfig(id::AbstractString) = begin
    ctx = mainContext(id)
    ctx === nothing ? AGENT_CONFIG[] : ctx.agent_config
end

function registerMainSession!(sess)
    mainSessionsEnabled() || return nothing
    ensureRootOrchestrator!()
    id = String(sess.id)
    lock(ROOT_LOCK) do
        root = ROOT[]
        id in root.main_ids || push!(root.main_ids, id)
    end
    ensureMainContext!(sess)
    return id
end

function registerRootUtility!(sess)
    mainSessionsEnabled() || return nothing
    root = ensureRootOrchestrator!()
    id = String(sess.id)
    lock(ROOT_LOCK) do
        id in root.utility_ids || push!(root.utility_ids, id)
    end
    registerUtility!(id, root.id)
    return id
end

function registerUtilitySession!(sess, owner::AbstractString)
    mainSessionsEnabled() || return nothing
    id = registerUtility!(String(sess.id), String(owner))
    ctx = mainContext(owner)
    ctx === nothing || lock(MAIN_CONTEXTS_LOCK) do
        id in ctx.utility_ids || push!(ctx.utility_ids, id)
    end
    return id
end

mainChildIds(id::AbstractString)::Vector{String} = begin
    if String(id) == "root"
        root = ROOT[]
        return root === nothing ? String[] : copy(root.main_ids)
    end
    sess = sessionForId(String(id))
    sess === nothing && return String[]
    return String[cid for cid in sess.children if sessionRole(cid) === :main]
end

utilityIds(id::AbstractString)::Vector{String} = begin
    ctx = mainContext(id)
    ctx === nothing ? String[] : copy(ctx.utility_ids)
end

function addChildSummary!(parent_id::AbstractString, summary::AbstractString)
    isempty(strip(String(summary))) && return false
    if String(parent_id) == "root"
        lock(ROOT_LOCK) do
            push!(ROOT_CHILD_SUMMARIES, String(summary))
        end
        return true
    end
    ctx = mainContext(parent_id)
    ctx === nothing && return false
    lock(MAIN_CONTEXTS_LOCK) do
        push!(ctx.child_summaries, String(summary))
    end
    return true
end

childSummaries(id::AbstractString)::Vector{String} = begin
    if String(id) == "root"
        return lock(ROOT_LOCK) do
            copy(ROOT_CHILD_SUMMARIES)
        end
    end
    ctx = mainContext(id)
    ctx === nothing ? String[] : copy(ctx.child_summaries)
end

"""
Delete a main session's context and conversation. The root is never deleted.
The parent is expected to have already received an LLM summary.
"""
function closeMainContext!(id::AbstractString)
    id = String(id)
    id == "root" && return false
    ctx = lock(MAIN_CONTEXTS_LOCK) do
        pop!(MAIN_CONTEXTS, id, nothing)
    end
    ctx === nothing && return false
    try; forgetConversation!(id); catch; end
    return true
end

function _registerGraphSession!(sess)
    mainSessionsEnabled() || return nothing
    if sessionRole(sess) === :main
        registerMainSession!(sess)
        ensureWorkspaceSession!(sess)
    else
        parent = sess isa AbstractSession ? sess.parent : nothing
        parent === nothing && return nothing
        sessionRole(parent) === :main && registerUtilitySession!(sess, parent)
    end
    return nothing
end

# ---- close-time summary ------------------------------------------------------

const CONTEXT_SUMMARY_FN = Ref{Union{Nothing,Function}}(nothing)

function _childContextText(id::AbstractString; limit::Integer = 20)::String
    conv = try conversationFor(id) catch; return "" end
    items = try FlootyAbstract.get_messages(conv) catch; MessageItem[] end
    start = max(1, length(items) - Int(limit) + 1)
    parts = String[]
    for item in items[start:end]
        m = item.message
        role = String(m.role)
        content = strip(something(m.content, ""))
        isempty(content) && continue
        push!(parts, role * ": " * content)
    end
    return join(parts, "\n")
end

function _summarizeChild!(parent_id::AbstractString, child_id::AbstractString,
                          text::AbstractString, fallback::AbstractString)
    summary = try
        stub = CONTEXT_SUMMARY_FN[]
        if stub !== nothing
            String(stub(text))
        else
            cfg = mainAgentConfig(parent_id)
            fn = makeCompleteFn(cfg, cfg.actorModel)
            msgs = OllamaMessage[
                OllamaMessage(role = "system", content =
                    "Summarize the child session for its parent in at most 3 sentences. " *
                    "Mention what it did, the outcome, and anything the parent needs."),
                OllamaMessage(role = "user", content = text),
            ]
            strip(String(_offthread(() -> fn(msgs))))
        end
    catch err
        @debug "main session summary failed" child = child_id exception = err
        fallback
    end
    isempty(strip(summary)) && (summary = fallback)
    addChildSummary!(parent_id, "[child " * child_id * "] " * summary)
    return summary
end

"""
Capture the child's conversation, delete its context, and asynchronously store
an LLM summary in the parent's context. The session close path remains
responsible for stopping/killing the child.
"""
function captureAndCloseMainContext!(sess)
    mainSessionsEnabled() || return false
    id = sess isa ReplSession ? sessionIdFor(sess) : String(sess.id)
    mainContext(id) === nothing && return false
    parent = if sess isa AbstractSession
        sess.parent
    else
        held = sessionForId(id)
        held isa AbstractSession ? held.parent : nothing
    end
    text = _childContextText(id)
    fallback = isempty(strip(text)) ? "(no transcript)" : text
    closeMainContext!(id)
    parent === nothing && return true
    @async try
        _summarizeChild!(String(parent), id, text, fallback)
    catch err
        @debug "child summary task failed" child = id exception = err
    end
    return true
end

"""
Create the root orchestrator's context. The root chat is its utility; the root
context owns the driver/monitor/decision models for that shared chat.
"""
function ensureRootContext!(chat)
    mainSessionsEnabled() || return nothing
    ensureRootOrchestrator!()
    return lock(MAIN_CONTEXTS_LOCK) do
        held = get(MAIN_CONTEXTS, "root", nothing)
        held === nothing || return held
        cfg = try sessionModelConfig(chat) catch; AGENT_CONFIG[] end
        ws = try string(workspaceFor(chat).id) catch; "" end
        ctx = MainContext(id = "root", conversation_id = String(chat.id),
                          agent_config = cfg, workspace_id = ws)
        MAIN_CONTEXTS["root"] = ctx
        return ctx
    end
end

"""
Root-mediated invoke. Utilities under different top-level mains may call each
other through the root; same-owner calls use the direct utility path.
"""
function rootInvoke!(caller::AbstractString, callee::AbstractString,
                     command::Symbol; payload::Dict{String,Any} = Dict{String,Any}())
    ownerA = utilityOwner(caller)
    ownerB = utilityOwner(callee)
    if !isempty(ownerA) && ownerA == ownerB
        return invokeUtility!(caller, callee, command; payload = payload)
    end
    root = ensureRootOrchestrator!()
    topMain(id::AbstractString) = isempty(String(id)) || String(id) == "root" ||
                                  String(id) in root.main_ids
    (topMain(ownerA) && topMain(ownerB)) || return false
    target = sessionForId(String(callee))
    target === nothing && return false
    return FlootyAbstract.session_command!(target, command; payload = payload)
end

_workspaceKey(sess::WorkspaceSession) = isempty(sess.path) ? sess.id : sess.path

"""
Create (once) the workspace utility owned by a main session. The utility owns
the Workspace sidecar; FileTreeSession is a view of it.
"""
function ensureWorkspaceSession!(main)
    mainId = String(main.id)
    for cid in main.children
        child = sessionForId(cid)
        child isa WorkspaceSession && return child
    end
    ws = WorkspaceSession(parent = mainId, path = mainId)
    registerSession!(ws)
    lock(SESSIONS_LOCK) do
        held = sessionForId(mainId)
        held isa AbstractSession || return nothing
        ws.id in held.children || push!(held.children, ws.id)
    end
    return ws
end

launchWorkspaceSession!(parent_id::AbstractString = ""; name::AbstractString = "Workspace") =
    ensureWorkspaceSession!(sessionForId(String(parent_id)))
