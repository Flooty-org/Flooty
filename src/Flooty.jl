module Flooty

using Dates
using Base64
using UUIDs
import FlootyPDF
import FlootyEditor
import FlootyTypst
import FlootyWebViews
using FlootyPTYLayer
import FlootySessions
import FlootyHub
import FlootyMCP
import FlootyAbstract
using FlootyAbstract: AbstractMessage, AbstractPersistable, AbstractPersistenceBackend,
    AbstractSessionLayer, SessionLayerDescriptor, register_session_layer!
using FlootyBase: MessageItem
using FlootyStreams: OllamaMessage, OllamaToolCall, OllamaToolCallFunction
import FlootyStreams
using FlootyPTYLayer: ReplSession, startReplSession, agentWriteAndWait, closeSession!
using StructUtils
using JSON
import FlootyPersistence
using FlootyPersistence: JSONBackend

include("conversation.jl")          # per-session transcript (the app owns it)
include("journal.jl")               # append-only event journal (SQLite now, Arrow later)
include("timeline.jl")             # branch/outcome projections over the journal
include("coreClient.jl")             # headless node client (models, P2P, sharing)
include("flootyModelClient.jl")
include("promptDecision.jl")
include("context.jl")                # model window, usage tracking, compaction
include("flootyAgentTools.jl")
include("flootyAgentLoop.jl")
include("flootyAgentMonitor.jl")
include("flootyAgentRunner.jl")
include("sessions.jl")              # the session tree (root chat session)
include("chatOnly.jl")              # the conversation before any terminal exists
include("browserSession.jl")        # a live web panel + its driver
include("pdfSession.jl")            # PDF session sharing the child panel surface
include("typstSession.jl")          # compound typst editor/PDF session
include("typstTurn.jl")             # typst editor compound agent turn (editor VIEW + actions)
include("fileTreeSession.jl")         # standalone file tree session
include("sessionLayers.jl")        # dynamic layer descriptors for chat/terminal/browser/pdf
include("sessionGraph.jl")          # main/utility roles, ownership and capability edges
include("flootyTrajectoryMonitor.jl")
include("sessionReattach.jl")
include("userPreferences.jl")
include("workspace.jl")
include("worldSession.jl")
include("workspaceUiBindings.jl")
include("preview.jl")
include("sessionUiBindings.jl")
include("pdfUiBindings.jl")
include("documentUiBindings.jl")
include("workspaceProvider.jl")    # local/remote workspace backing
include("workspaceView.jl")          # per-session workspace views
include("remoteFs.jl")              # thin remote filesystem agent/client
include("workspaceRemote.jl")       # remote workspace provider transport
include("workspaceRemoteSession.jl") # remote workspace folders and lazy UI tree
include("mainSession.jl")              # root orchestrator and per-main context
include("logBridge.jl")             # @warn/@error -> chat transcript
include("app.jl")                   # the application: entry point + state

function prewarmSessionTerminalHooks!()
    sess = try
        FlootyPTYLayer.startReplSession(FlootyPTYLayer.defaultTerminalCmd(); waitPrompt = false)
    catch err
        @debug "flooty: terminal hook warmup spawn failed" exception = err
        return nothing
    end
    try
        FlootyPTYLayer.runSessionTerminalHooks!(sess; parent_id = "__warmup__",
                                               kind = :terminal, remote = "")
    catch err
        @debug "flooty: terminal hook warmup failed" exception = err
    finally
        try; FlootyPTYLayer.closeSession!(sess); catch; end
        try; unlinkTerminalSession!(FlootyPTYLayer.sessionIdFor(sess)); catch; end
    end
    return nothing
end

function __init__()
    # EVERY new terminal gets its own ambient monitor + standing agent —
    # including plain "+ New Terminal" tabs spawned from the PAGE (the UI
    # layer fires this hook for every session-backed terminal it creates).
    FlootyPTYLayer.addSessionTerminalHook!() do sess, parent_id, kind, remote, relation
        try
            # The REQUESTING session is the parent (the root chat when the
            # page's plain "new terminal" asked); the tree is what traces/
            # steering use. Explicit SIBLING/CHILD relations are preserved
            # (same-parent peer vs nested child) and never conflated.
            root = ensureRootChatSession!()
            rel = String(relation)
            pid = if rel == "child"
                isempty(parent_id) ? String(root.id) : String(parent_id)
            elseif rel == "sibling"
                isempty(parent_id) ? nothing : String(parent_id)
            elseif !isempty(parent_id)
                String(parent_id)
            elseif mainSessionsEnabled()
                # Main-session mode: every parentless terminal is a top-level
                # main; the chat root stays a utility and is not a parent.
                nothing
            else
                # The FIRST terminal of the chat-only boot adopts the chat's
                # thread (the conversation continues); a later one is a root.
                CHAT_THREAD_ADOPTED[] ? nothing : root.id
            end
            remote = String(remote)
            registerTerminalSession!(sess; parent_id = pid,
                                    kind = :terminal, remote = remote,
                                    relation = rel)
            # The FIRST terminal adopts the chat-only conversation, so its agent
            # continues from what the user already discussed. Later terminals
            # start clean: a copied main chat made a new pane resume an earlier
            # task (e.g. "launch julia repl" leaking into an `ssh` task).
            if !CHAT_THREAD_ADOPTED[] && pid == root.id
                CHAT_THREAD_ADOPTED[] = true
                seedChatThreadInto!(sess)
                # The adopter's Chat rail IS the root thread. One watcher for
                # that surface, now keyed by the terminal id.
                migrateChatMonitor!(root.id,
                    FlootyPTYLayer.sessionIdFor(sess); note_key = sess)
            elseif pid !== nothing || compoundOf(sess) !== nothing
                # Later sibling in the same compound: seed the DRIVER chat's
                # thread so the shared chat facet doesn't blank out on launch.
                comp = compoundOf(sess)
                drv = comp === nothing ? nothing : driverSession(comp)
                if drv isa ChatSession &&
                   String(drv.id) != String(FlootyPTYLayer.sessionIdFor(sess))
                    try
                        seedChatThreadInto!(sess, drv)
                    catch err
                        @debug "driver thread seed failed" exception = err
                    end
                end
            end
            # SSH terminals: register the remote as an Ollama provider so the
            # picker can list models over `ssh user@host ollama list`. Also
            # register a FlootyHub provider for models managed by flootyhub on
            # the remote machine (list via `ssh remote flootyhub list`), and a
            # plain llama.cpp provider when the remote runs llama-server
            # (port auto-detected over ssh; see registerSshLlamaCppRemote!).
            if !isempty(remote)
                # SSH provider/tunnel setup can take seconds (ssh -L, remote
                # port scans, remote model-list probes). It must not block the
                # terminal tab from becoming interactive.
                let remote = String(remote)
                    Threads.@spawn begin
                        while Threads.threadid() == 1
                            sleep(0.001)
                        end
                        try registerSshModelProviders!(remote) catch err
                            @debug "ssh model provider registration failed" exception = err
                        end
                    end
                end
            end
            # Monitor startup scans the terminal tail and pushes UI events.
            # Do it off the terminal-creation thread so a large SSH banner or
            # slow webview cannot make the new tab untypeable.
            @async begin
                try
                    startMonitor!(sess)
                    startTrajectoryMonitor!(sess)
                    startAgentRunner!(sess)
                catch err
                    @debug "Flooty: async monitor attach failed" exception = err
                end
            end
            @debug string("[flooty] queued monitor + standing agent attach for " *
                    "new session (pid ", sess.pty.pid, ")")
        catch err
            @debug "Flooty: auto-attach failed" exception = err
        end
    end
    # The page's model picker: FlootyPTYLayer owns the bindings but knows nothing
    # about models, so the agent side answers for them.
    FlootyPTYLayer.addAgentModelHooks!(agentModelState, selectAgentModel,
                                       selectMonitorModel, selectDecisionModel)
    FlootyPTYLayer.addWebviewHook!(wv -> register_workspace_ui_bindings!(FlootyWebViews.WebViewBridge(wv)))
    FlootyPTYLayer.addWebviewHook!(wv -> register_preview_ui_bindings!(FlootyWebViews.WebViewBridge(wv)))
    FlootyPTYLayer.addSessionCwdHook!((sess, path) -> updateTerminalWorkspaceRoot!(sess, path))
    FlootyPTYLayer.addSessionInputHook!() do id, bytes
        try detectSshCommandInput!(id, bytes) catch err; @debug "ssh command input detection failed" exception = err end
        # Newline-gated: buffers the typed line and only applies on Enter, so it
        # never updates the workspace root mid-typing (the per-keystroke bug was
        # the monitor's tail-scan, now removed). This is the cd-following path.
        try detectRemoteCdInput!(id, bytes) catch err; @debug "remote cd input detection failed" exception = err end
        ts = sessionForId(id)
        if ts isa TerminalSession && ts.repl !== nothing
            try detectRemoteTerminal!(ts.repl) catch err; @debug "ssh detection on input failed" exception = err end
        end
        return nothing
    end
    FlootyPTYLayer.addWebviewHook!(wv -> FlootyEditor.register_ui_bindings!(
        FlootyWebViews.WebViewBridge(wv);
        new_session_handler = newEditorSessionHandler,
        event_handler = editorEventHandler,
        list_handler = editorFileListHandler,
        toggle_handler = editorToggleDirectoryHandler,
        review_handler = editorReviewHandler,
        git_diff_handler = editorGitDiffHandler,
        read_handler = readEditorDocument,
        grep_handler = editorGrepHandler))
    FlootyPTYLayer.addWebviewHook!(wv -> register_pdf_ui_bindings!(FlootyWebViews.WebViewBridge(wv)))
    FlootyPTYLayer.addWebviewHook!(wv -> register_document_ui_bindings!(FlootyWebViews.WebViewBridge(wv)))
    FlootyPTYLayer.addWebviewHook!(wv -> register_session_ui_bindings!(
        FlootyWebViews.WebViewBridge(wv), FlootyPTYLayer.PTYSessionUI(wv)))
    FlootyPTYLayer.addWebviewHook!(wv -> register_model_ui_bindings!(FlootyWebViews.WebViewBridge(wv)))
    # Push live prefill/decode throughput to the taskbar radial dials.
    setThroughputHook!(function (t)
        wv = FlootyPTYLayer.activeTerminalUiWebview()
        wv === nothing && return nothing
        script = "window.flootySetThroughput && window.flootySetThroughput(" *
                 string(round(Int, clamp(t.prefill, 0, 10000))) * ", " *
                 string(round(Int, clamp(t.decode, 0, 10000))) * ", " *
                 string(round(Int, t.tokens)) * ", " *
                 JSON.json(String(t.phase)) * ", " *
                 string(round(t.elapsed; digits = 1)) * ", " *
                 string(round(Int, t.prompt_tokens)) * ");"
        try
            FlootyPTYLayer.Webviews.dispatch(wv) do
                try FlootyPTYLayer.Webviews.eval!(wv, script) catch end
            end
        catch err
            @debug "throughput UI push failed" exception = err
        end
        nothing
    end)
    FlootyPTYLayer.addWebviewHook!(wv -> register_world_ui_bindings!(FlootyWebViews.WebViewBridge(wv)))
    FlootyPTYLayer.addAssetMount!("/viewer/", FlootyPDF.pdf_assets())
    try
        mkpath(PDF_THUMB_ROOT)
        FlootyPTYLayer.addAssetMount!("/pdf-thumbs/", PDF_THUMB_ROOT)
    catch err
        @debug "pdf thumbnail mount failed" exception = err
    end
    FlootyPTYLayer.addAssetMount!("/editor/", FlootyEditor.editor_assets())
    registerSessionLayers!()
    registerSessionGraphMeta!()
    FlootyPTYLayer.addChatSessionProvider!(function ()
        ensureRootChatSession!()
        return rootChatSession().id
    end)
    FlootyPTYLayer.addSessionTerminalCloseHook!(unlinkTerminalSession!)
    # The tree navigation's "make this my parent": the page moved the pane,
    # the app moves the session's edge so its tree agrees.
    FlootyPTYLayer.addSessionReparentHook!() do child_id, parent_id
        try
            setParent!(child_id, parent_id)
        catch err
            @debug "Flooty: re-parent failed" exception = err
        end
    end
    FlootyPTYLayer.addSessionReconnectHook!() do oldSess, newSess
        try
            reattachSession!(oldSess, newSess)
        catch err
            @warn "reconnect reattach failed" exception = err
        end
    end
    @async try prewarmSessionTerminalHooks!() catch err; @debug "flooty: terminal hook prewarm failed" exception = err end
end

export activateReplTool!, activeReplSession, deactivateReplTool!,
    AgentModelConfig, defaultAgentModelConfig, configureAgent!,
    chatCompletion, ollamaReachable, extractThinking,
    listAgentModels, agentModelState, selectAgentModel, selectMonitorModel,
    selectDecisionModel,
    pushMonitorNote!, takeMonitorNotes!, setAgentBrief!, agentBriefFor,
    agentBriefPrompt, chatOnlyTurn!, seedChatThreadInto!,
    ChatSession, TerminalSession, TerminalTransport, LocalTerminalTransport,
    SSHTerminalTransport, terminal_transport, is_ssh_transport,
    BrowserSession, PDFSession, AbstractPanelSession, AbstractSession, ensureRootChatSession!, rootChatSession,
    sessionForId, registerTerminalSession!, unlinkTerminalSession!,
    publishTerminalStatus!,
    SessionTrace, pushTraceToParent!, takeParentNotes!, steerSession!,
    sessionNode, childSessions, childTerminals, childTerminalAt, childChats,
    forwardSplitInsight!, forwardParentInsight!,
    chatInteractionTrace!, chatTurnMessages, CHAT_MONITOR_COMPLETE, CHAT_COMPLETE,
    TrajectoryConfig, TrajectoryMonitor,
    startTrajectoryMonitor!, stopTrajectoryMonitor!, trajectoryToolCall!,
    trajectoryToolResult!, trajectoryStatus!, trajectoryContext!, trajectoryTask!,
    noteUserMessage!, recordUserPreference!, preferencesContext, preferencesPath,
    preferenceProjectName, PREFERENCE_COMPLETE,
    promptDecisionModel, promptStatusDecision, ps2TimeHazard, PROMPT_DECISION_STUB,
    parseChatReply, launchChatTerminal!, launchChildChat!, newRootChatSession!,
    newChatSessionHandler, closeChatSession!, launchBrowserSession!, newBrowserSessionHandler,
    browserNavigateHandler, browserTurnFor!, BROWSER_COMPLETE, chatTurnFor!,
    PDFSession, launchPdfSession!, newPdfSessionHandler, pdfNavigateHandler,
    CanvasSession, WorldSession, launchCanvasSession!, launchWorldSession!,
    sessionRole, sessionContextKind, sessionProviders, registerUtility!, utilityOwner,
    timelineBranchIds, timelineEvents, createTimelineBranch!, timelineOutcome!,
    timelineProjection, timelineContext,
    connectUtilities!, utilityNeighbors, announceCapability!, capabilitiesOf,
    subscribeUtilityEvent!, publishUtilityEvent!, invokeUtility!, mainChildren,
    utilityChildren,
    pdfLoadPathHandler,
    pdfTurnFor!, startPdfMonitor!,
    chatSessionTurn!, RUNNER_COMPLETE,
    Conversation, conversationFor, conversationKey, conversationContext,
    conversationTranscript, recordAgentEvent!, conversations, forgetConversation!,
    enableJournalPersistence!, disableJournalPersistence!, journalStore,
    journalSessionUid, journalBindSession!, journalAppend!, journalConversation,
    journalSessionList, journalDoctor, defaultJournalPath, JournalBinding,
    clearConversation!, ConversationData, conversationStore,
    enableConversationPersistence!, saveConversation!, saveConversations!,
    savedConversations, loadConversation,
    contextLengthFor, contextUsage, estimateTokens, compactMessages!, formatTokens,
    sessionModelConfig, setSessionModel!, forgetSessionModel!,
    resolveProviderForModel, stripProviderPrefix, ProviderSpec, ProviderGroup,
    registerSshOllamaRemote!, registerSshFlootyHubRemote!, listSshOllamaModels,
    listSshFlootyHubModels, registerSshLlamaCppRemote!, listSshLlamaCppModels,
    sshFlootyHubModelEntries, refreshProviderGroups!,
    agentModelGroups, providerGroups,
    CONTEXT_COMPACT_AT, CONTEXT_KEEP_LAST, DEFAULT_CONTEXT_LENGTH,
    AgentApp, agentApp, runAgentApp, appConversation, appConversations,
    runTerminalAgent!, lastAgentTranscript,
    startMonitor!, stopMonitor!, monitorRunning, MonitorConfig,
    AgentFeedback, TerminalSnapshot, agentSnapshot, inputTargetFor,
    InputTarget, pushPopup!,
    resolveSplitTarget,
    startAgentRunner!, stopAgentRunner!, agentRunnerRunning, agentRunnerBusy,
    Workspace, WorkspaceFolder, WorkspaceSession,
    workspaceFor, ensureWorkspace!, addWorkspaceFolder!, removeWorkspaceFolder!,
    listWorkspaceFolders, listWorkspaceFolderInfos, folderPermissions,
    hasFolderPermission, isFolderLocked, toggleWorkspacePermission!,
    workspaceSummary, readWorkspaceFile, writeWorkspaceFile, listWorkspaceFiles,
    searchWorkspaceFiles, workspaceUIState, workspaceUIAdd, workspaceUIAddPath,
    workspaceUIRemove,
    workspaceFilesUI, workspaceChangeStatus,
    workspaceCommandPermitted, ensureDefaultWorkspace!, workspaceLayout,
    workspaceUIToggle, workspaceUISummary, folderInfo, folderInfoPublic,
    workspaceUIStateView, workspaceFilesUIView, recordPdfRecent!, pdfRecentContext,
    RemoteSSHWorkspaceProvider,
    WorkspaceProvider, LocalWorkspaceProvider, RemoteSSHWorkspaceProvider,
    providerKind, providerLabel, registerWorkspaceProvider!, workspaceProviderFor,
    clearWorkspaceProvider!, remoteWorkspaceEnabled, remoteWorkspacePing!,
    remoteWorkspaceDescribe, remoteWorkspaceList, remoteWorkspaceTree,
    remoteWorkspaceRead, remoteWorkspaceWrite,
    RemoteFileSystem, connectRemoteFileSystem, closeRemoteFileSystem,
    remoteFsRequest, remoteFsPing, remoteFsList, remoteFsRead, remoteFsWrite,
    remoteFsWatch, run_remote_fs_agent, run_remote_fs_agent_cli


# Eagerly populate the static provider registry so resolveProviderForModel and
# setSessionModel! work before the first background refreshProviderGroups!().
merge!(KNOWN_PROVIDERS, _buildKnownProviders())

const ACTIVE_SESSION = Ref{Union{Nothing, ReplSession}}(nothing)
const DEFAULT_SIDECAR = joinpath(".warp", "repl-status.md")
const DEFAULT_CMD = FlootyPTYLayer.defaultTerminalCmd()

# Process-wide agent configuration (models + endpoint).
const AGENT_CONFIG = Ref{AgentModelConfig}(defaultAgentModelConfig())
# Per-session transcripts (one agent per session => one transcript each);
# `_LAST_TRANSCRIPT_AT` orders them so the no-arg `lastAgentTranscript()`
# returns whichever session finished MOST RECENTLY.
const LAST_TRANSCRIPTS = IdDict{Any,Vector{String}}()
const _LAST_TRANSCRIPT_AT = IdDict{Any,Float64}()
const _TRANSCRIPTS_LOCK = ReentrantLock()

"""
    configureAgent!(; actorModel, monitorModel, decisionModel, baseUrl, apiKey) :: AgentModelConfig

Update the process-wide remote-model config. Unset kwargs keep current values.
"""
function configureAgent!(; actorModel::Union{Nothing,AbstractString} = nothing,
                         monitorModel::Union{Nothing,AbstractString} = nothing,
                         decisionModel::Union{Nothing,AbstractString} = nothing,
                         baseUrl::Union{Nothing,AbstractString} = nothing,
                         apiKey::Union{Nothing,AbstractString} = nothing)
    cfg = AGENT_CONFIG[]
    if actorModel !== nothing
        cfg.actorModel = String(actorModel)
        # llamacpp models: base URL comes from FlootyStreams.LLAMACPP_BASE_URL,
        # which FlootyHub publishes when it serves. No hardcoded hub calls here.
    end
    if monitorModel !== nothing
        cfg.monitorModel = String(monitorModel)
    end
    if decisionModel !== nothing
        cfg.decisionModel = strip(String(decisionModel))
    end
    if baseUrl !== nothing
        normalized = normalizeOllamaUrl(String(baseUrl))
        cfg.baseUrl = normalized === nothing ? cfg.baseUrl : normalized
    end
    if apiKey !== nothing
        cfg.apiKey = String(apiKey)
    end
    return cfg
end

"Models tagged with `role` in FlootyHub that are actually installed."
function agentModelsForRole(role::AbstractString)
    out = String[]
    try
        entries = FlootyHub.available_models()
        for entry in entries
            roles = isempty(entry.roles) ? ["chat"] : entry.roles
            role in roles || continue
            push!(out, canonicalAgentModelName(String(entry.name)))
        end
    catch err
        @debug "agentModelsForRole: local FlootyHub unavailable" exception = err
    end
    # Remote FlootyHub servers can carry their own role-tagged models. They use
    # the CLI's JSON output so the section headings (`Chat models:`, ...) never
    # leak into the model list; roles default to chat only when untagged.
    # Remote llama.cpp servers carry no tags — their models are offered as chat.
    try
        for r in lock(SSH_REMOTES_LOCK) do
            collect(SSH_HUB_REMOTES)
        end
            for entry in sshFlootyHubModelEntries(r)
                roles = isempty(entry.roles) ? ["chat"] : entry.roles
                role in roles || continue
                push!(out, "sshhub:" * String(r) * ":" * String(entry.name))
            end
        end
    catch err
        @debug "agentModelsForRole: remote FlootyHub unavailable" exception = err
    end
    try
        for r in lock(SSH_REMOTES_LOCK) do
            collect(SSH_LLAMA_REMOTES)
        end
            "chat" == role && append!(out, listSshLlamaCppModels(r))
        end
    catch err
        @debug "agentModelsForRole: remote llama.cpp unavailable" exception = err
    end
    # P2P peers answer /v1/systemone through the node, but P2P does not advertise
    # role tags yet — offer peer models as decision/vision/speech candidates so a
    # remote decision-class model (e.g. d1-3b) is selectable.
    if role in ("decision", "speech", "vision")
        # Filter peer models by the roles they advertise over P2P (propagated
        # from each peer Hub's registry). Falls back to nothing if untagged.
        try
            roles = lock(PEER_MODELS_LOCK) do
                copy(PEER_ROLES_CACHE[])
            end
            for name in peerAgentModels()
                role in get(roles, name, String[]) && push!(out, name)
            end
        catch err
            @debug "agentModelsForRole: peer roles unavailable" exception = err
        end
    end
    return sort!(unique!(out))
end

function _modelTarget(sessionId::AbstractString)
    sid = String(sessionId)
    sess = try FlootyPTYLayer.sessionForTerminalId(sid) catch; nothing end
    sess === nothing && (sess = sessionForId(sid))
    if sess !== nothing && sessionRole(sess) === :utility
        owner = utilityOwner(sid)
        if !isempty(owner)
            main = sessionForId(owner)
            return (main === nothing ? sess : main, owner)
        end
    end
    return (sess, sid)
end

"""
    agentModelState(sessionId = "") :: NamedTuple(current, available)

What the UI's model picker shows FOR ONE TAB: the model that tab's session runs
(`current`) and everything the endpoint offers (`available`). An empty/unknown
id answers with the process default, which is what a tab that never chose one
uses. Per-TAB models: two terminals can run different models at the same time.
"""
# Remote workspace model state is a UI-thread hot path (the model picker reads it
# on every open). Cache it and refresh in the background: a slow SSH bridge must
# never block the picker for up to two 2s timeouts.
const REMOTE_MODEL_STATE_CACHE = Dict{String,Any}()
const REMOTE_MODEL_STATE_AT = Dict{String,Float64}()
const REMOTE_MODEL_STATE_LOCK = ReentrantLock()
const REMOTE_MODEL_STATE_TTL = 5.0

function _refresh_remote_model_state!(sid::String)
    remote = remoteWorkspaceCall(sid, "models",
                                 Dict{String,Any}("session_id" => sid); timeout = 2.0)
    if remote === nothing
        fallback = LAST_REMOTE_WORKSPACE_ID[]
        if isempty(fallback)
            fallback = lock(REMOTE_WORKSPACE_BRIDGE_LOCK) do
                isempty(REMOTE_WORKSPACE_BRIDGES) ? "" : String(first(keys(REMOTE_WORKSPACE_BRIDGES)))
            end
        end
        if !isempty(fallback) && fallback != sid
            remote = remoteWorkspaceCall(fallback, "models",
                                         Dict{String,Any}("session_id" => fallback); timeout = 2.0)
        end
    end
    remote isa AbstractDict && lock(REMOTE_MODEL_STATE_LOCK) do
        REMOTE_MODEL_STATE_CACHE[sid] = remote
        REMOTE_MODEL_STATE_AT[sid] = time()
    end
    return nothing
end

function agentModelState(sessionId::AbstractString = "")
    sid = String(sessionId)
    cached, age = lock(REMOTE_MODEL_STATE_LOCK) do
        (get(REMOTE_MODEL_STATE_CACHE, sid, nothing),
         time() - get(REMOTE_MODEL_STATE_AT, sid, 0.0))
    end
    remote = if cached !== nothing && age < REMOTE_MODEL_STATE_TTL
        cached
    else
        # Never wait on the UI thread: answer with the cached (possibly stale)
        # value and refresh on a worker. The picker watcher re-renders shortly.
        Threads.@spawn begin
            while Threads.threadid() == 1
                sleep(0.001)
            end
            _refresh_remote_model_state!(sid)
        end
        cached
    end
    if remote isa AbstractDict && haskey(remote, "available")
        strvec(key) = let v = get(remote, key, String[])
            v isa AbstractVector ? String[String(x) for x in v] : String[]
        end
        return (current = String(get(remote, "current", "")),
                monitor = String(get(remote, "monitor", "")),
                decision = String(get(remote, "decision", "")),
                available = strvec("available"),
                local_models = strvec("available"),
                peer_models = String[],
                decision_models = strvec("decision_models"),
                speech_models = strvec("speech_models"),
                providers = get(remote, "providers", nothing))
    end
    sess, ctxId = _modelTarget(sid)
    ctx = mainContext(ctxId)
    cfg = if ctx !== nothing && (ctxId == "root" || sess === nothing)
        ctx.agent_config
    elseif sess === nothing
        AGENT_CONFIG[]
    else
        sessionModelConfig(sess)
    end
    # Non-blocking: bindings run on the UI's main thread (see availableAgentModels).
    groups = agentModelGroups()
    # Flat list must include every grouped provider model too (local Ollama
    # beam, OpenRouter, etc.), not just hub/peer extras — otherwise the picker
    # falls back to peer-only models before the groups cache lands.
    all_provider_models = String[]
    for g in groups.providers
        append!(all_provider_models, g.models)
    end
    available = sort!(unique!(vcat(groups.local_models, all_provider_models)))
    return (current = canonicalAgentModelName(cfg.actorModel),
            monitor = canonicalAgentModelName(cfg.monitorModel),
            decision = canonicalAgentModelName(cfg.decisionModel),
            available = available,
            local_models = groups.local_models,
            peer_models = groups.peer_models,
            decision_models = agentModelsForRole("decision"),
            speech_models = agentModelsForRole("speech"),
            providers = groups.providers)
end
"Forward a model choice to a remote workspace bridge WITHOUT blocking the UI thread."
function _forward_model_to_remote_workspace(verb::AbstractString, model::AbstractString,
                                            sid::AbstractString)
    Threads.@spawn begin
        while Threads.threadid() == 1
            sleep(0.001)
        end
        try
            rsid = String(sid)
            if remoteWorkspaceCall(rsid, String(verb),
                    Dict{String,Any}("model" => String(model), "session_id" => rsid);
                    timeout = 2.0) === nothing
                fallback = LAST_REMOTE_WORKSPACE_ID[]
                if isempty(fallback)
                    fallback = lock(REMOTE_WORKSPACE_BRIDGE_LOCK) do
                        isempty(REMOTE_WORKSPACE_BRIDGES) ? "" :
                            String(first(keys(REMOTE_WORKSPACE_BRIDGES)))
                    end
                end
                if !isempty(fallback)
                    remoteWorkspaceCall(fallback, String(verb),
                        Dict{String,Any}("model" => String(model), "session_id" => fallback);
                        timeout = 2.0)
                end
            end
        catch err
            @debug "remote model forward failed" verb exception = err
        end
    end
    return nothing
end

"""
    selectMonitorModel(name, sessionId = "") :: NamedTuple(current, monitor, available)

Switch the AMBIENT MONITOR's model for that tab (or the process default). The actor
keeps its own model: the monitor runs short, frequent checks and is often better on
a different (cheaper or faster) model than the one driving the terminal.
"""
function selectMonitorModel(name::AbstractString, sessionId::AbstractString = "")
    model = canonicalAgentModelName(name)
    sid = String(sessionId)
    _forward_model_to_remote_workspace("setMonitorModel", model, sid)
    sess, ctxId = _modelTarget(sid)
    if sess === nothing
        configureAgent!(monitorModel = model)
        if isempty(sid)
            root = try
                rootChatSession()
            catch
                nothing
            end
            root === nothing || setSessionMonitorModel!(root, model)
        end
    else
        setSessionMonitorModel!(sess, model)
        ctx = mainContext(ctxId)
        ctx === nothing || (ctx.agent_config = sessionModelConfig(sess))
    end
    state = agentModelState(sid)
    return merge(state, (monitor = model,))
end

"""
    selectDecisionModel(name, sessionId = "") :: NamedTuple(current, monitor, decision, available)

Choose the prompt-state decision model for that tab, independently of the
driver and monitor. An empty name disables the decision-model fallback.
"""
function selectDecisionModel(name::AbstractString, sessionId::AbstractString = "")
    model = strip(name)
    isempty(model) || (model = canonicalAgentModelName(model))
    sess, ctxId = _modelTarget(String(sessionId))
    if sess === nothing
        configureAgent!(decisionModel = model)
    else
        setSessionDecisionModel!(sess, model)
        ctx = mainContext(ctxId)
        ctx === nothing || (ctx.agent_config = sessionModelConfig(sess))
    end
    return agentModelState(String(sessionId))
end

"""
    selectAgentModel(name, sessionId = "") :: NamedTuple(current, available)

Switch the model FOR THAT TAB and report the resulting state. A run reads the
config when it STARTS, so the choice applies to the next commissioned task — the
one already running keeps the model it began with. Without a session id this
changes the process default (headless runs, and tabs that never chose one).
"""
function selectAgentModel(name::AbstractString, sessionId::AbstractString = "")
    model = canonicalAgentModelName(name)
    sid = String(sessionId)
    _forward_model_to_remote_workspace("setModel", model, sid)
    sess, ctxId = _modelTarget(sid)
    original = sessionForId(String(sessionId))
    if sess === nothing
        # The monitor has its OWN picker now: choosing an agent model must not
        # silently overwrite an explicit monitor choice.
        configureAgent!(actorModel = model)
        if isempty(sid)
            root = try
                rootChatSession()
            catch
                nothing
            end
            if root !== nothing
                setSessionModel!(root, model)
                try
                    root.model = model
                catch
                end
            end
        end
    else
        setSessionModel!(sess, model)
        ctx = mainContext(ctxId)
        ctx === nothing || (ctx.agent_config = sessionModelConfig(sess))
        try
            (original === nothing ? sess : original).model = model
        catch err
            @debug "selectAgentModel: conversation tag failed" exception = err
        end
    end
    state = agentModelState(sid)
    return merge(state, (current = model,))
end

"""
Build the FlootySessions-compatible executor closure for `sess`.

Contract (`f(code)::String -> (Bool, String)`): run `code` through the PTY via
`agentWriteAndWait`; on success return `(true, raw terminal excerpt)`; on
failure return `(false, excerpt)` when the excerpt carries an "ERROR:" line,
otherwise synthesize `"ERROR: evaluation failed (<errorKind>)"` so downstream
tool consumers always see an actionable error string.
"""
function makeExecutor(sess::ReplSession, timeout::Float64)
    return function (code::String)
        outcome = agentWriteAndWait(sess, code; timeout = timeout)
        if outcome.ok
            return (true, outcome.excerpt)
        else
            msg = isempty(strip(outcome.excerpt)) ?
                "ERROR: evaluation failed ($(outcome.errorKind))" :
                outcome.excerpt
            if !occursin("ERROR:", msg)
                msg = "ERROR: " * msg
            end
            return (false, msg)
        end
    end
end

"""
    activateReplTool!(; cmd = defaultTerminalCmd(), timeout = 60.0,
                      rows = 24, cols = 80,
                      sidecarPath = ".warp/repl-status.md") :: ReplSession

Start a REAL PTY-backed REPL session running `cmd` (via `FlootyPTYLayer`),
store it module-side, and register it as the FlootySessions `repl` tool
executor, replacing the in-process `Core.eval` fallback.

Calling it twice closes and replaces the previous session.
"""
function activateReplTool!(; cmd::Cmd = DEFAULT_CMD,
                           timeout::Real = 60.0,
                           rows::Int = 24,
                           cols::Int = 80,
                           sidecarPath::AbstractString = DEFAULT_SIDECAR)
    # Replace any previously active session (close the old one first).
    if ACTIVE_SESSION[] !== nothing
        try
            closeSession!(ACTIVE_SESSION[])
        catch
            # best effort: never block re-activation on teardown errors
        end
        ACTIVE_SESSION[] = nothing
    end

    waitPrompt = occursin(r"\bjulia\b|\bpython3?\b|\bipython3?\b|\bnode\b", string(cmd))
    sess = startReplSession(cmd; rows = rows, cols = cols,
                            sidecarPath = String(sidecarPath),
                            waitPrompt = waitPrompt)
    FlootySessions.set_repl_executor!(makeExecutor(sess, Float64(timeout)))
    ACTIVE_SESSION[] = sess
    return sess
end

"""
    activeReplSession() :: Union{Nothing, ReplSession}

The session installed by the most recent `activateReplTool!` call, or
`nothing` if none is active.
"""
activeReplSession() = ACTIVE_SESSION[]

"""
    deactivateReplTool!()

Close the active session (if any) and reset `FlootySessions.REPL_EXECUTOR`
back to `nothing`, restoring the in-process fallback executor.
Idempotent.
"""
function deactivateReplTool!()
    if ACTIVE_SESSION[] !== nothing
        try
            closeSession!(ACTIVE_SESSION[])
        catch
        end
        ACTIVE_SESSION[] = nothing
    end
    FlootySessions.REPL_EXECUTOR[] = nothing
    return nothing
end

# ---- terminal-use agent entry points ------------------------------------------

"""
    runTerminalAgent!(sess_or_nothing, task::AbstractString;
                      maxTurns = 12, evalTimeoutS = 60.0,
                      onEvent = popupEventBridge, cmd = DEFAULT_CMD,
                      waitTimeoutS = 300.0) ->
                      NamedTuple(ok, turns, summary, transcript)

Run the autonomous terminal-use loop against `sess`. When called with
`nothing`, a fresh headless session is started first (and closed afterwards).
Events flow to `onEvent(::AgentFeedback)`; the default bridge pushes glass
popups into the live WebView UI (stdout fallback when no window). The final
transcript is also kept in `lastAgentTranscript()`.
"""
function runTerminalAgent!(sessOrNothing::Union{Nothing,ReplSession},
                           task::AbstractString;
                           maxTurns::Int = 0,
                           evalTimeoutS::Real = 60.0,
                           onEvent::Function = popupEventBridge,
                           completeFn::Union{Nothing,Function} = nothing,
                           cmd::Cmd = DEFAULT_CMD,
                           waitTimeoutS::Real = 300.0,
                           contextLimit::Integer = 0)
    owned = sessOrNothing === nothing
    sess = owned ? startReplSession(cmd) : sessOrNothing
    try
        result = runAgentLoop!(sess, task;
                               completeFn = completeFn,
                               maxTurns = maxTurns,
                               onEvent = onEvent,
                               evalTimeoutS = evalTimeoutS,
                               waitTimeoutS = waitTimeoutS,
                               contextLimit = contextLimit)
        lock(_TRANSCRIPTS_LOCK) do
            key = owned ? :owned : sess          # headless runs share one slot
            LAST_TRANSCRIPTS[key] = result.transcript
            _LAST_TRANSCRIPT_AT[key] = time()
        end
        return (ok = result.ok, turns = result.turns,
                summary = result.summary, transcript = result.transcript)
    finally
        owned && try
            closeSession!(sess)
        catch
        end
    end
end

"""
    lastAgentTranscript([sess]) :: Vector{String}

Per-session transcripts: with `sess`, THAT session's latest agent transcript
(concurrent agents never overwrite each other). Without, whichever session
finished most recently.
"""
function lastAgentTranscript(sess::Union{Nothing,ReplSession} = nothing)
    lock(_TRANSCRIPTS_LOCK) do
        if isempty(LAST_TRANSCRIPTS)
            return String[]
        elseif sess === nothing
            best = argmax(kv -> kv[2], _LAST_TRANSCRIPT_AT)[1]
            return copy(get(LAST_TRANSCRIPTS, best, String[]))
        else
            return copy(get(LAST_TRANSCRIPTS, sess, String[]))
        end
    end
end

"""
    popupEventBridge(fb::AgentFeedback)

Default event sink: WebView popup when the UI is live, stdout otherwise.
"""
popupEventBridge(fb::AgentFeedback) = defaultMonitorEventBridge!(fb)

"""
    pushPopup!(title, body; kind = "info")

Manually surface an agent popup (same channel the loop/monitor use).
"""
function pushPopup!(title::AbstractString, body::AbstractString;
                    kind::AbstractString = "info")
    defaultMonitorEventBridge!(
        AgentFeedback(title = String(title), body = String(body),
                      kind = String(kind)))
    return nothing
end

end # module Flooty
