# sessions.jl — the session tree. Phase 1: the ROOT chat session.
#
# The app launches as a ChatSession: it owns a conversation, one interface (the
# chat window), a layout, a driver (the chat responder) and a chat monitor that
# observes user interaction (typing bursts / pauses). Spawned sessions (terminals
# today, Typst/browser later) are CHILDREN: they carry their own interfaces,
# monitors and driver, and report traces to their parent so the parent driver can
# steer them. With one root session the parent links are inert but real.

using UUIDs

# ONE session root: Flooty's sessions and the FlootyEditor/PDF/Canvas layers
# must be visible to the same tree walks (parent/children, trace, steer).
# Previously EditorSession et al. descended from FlootyAbstract.AbstractSession
# while these types descended from a separate local abstract type, so an editor
# child was invisible to `isa AbstractSession` everywhere.
abstract type AbstractSession <: FlootyAbstract.AbstractSession end
abstract type AbstractPanelSession <: AbstractSession end

"One user-visible session. `:chat` today; `:terminal`/`:typst` become children."
Base.@kwdef mutable struct ChatSession <: AbstractSession
    id::String = string("chat-", uuid4())
    kind::Symbol = :chat
    parent::Union{Nothing,String} = nothing
    children::Vector{String} = String[]
    interfaces::Vector{Symbol} = Symbol[:chat]
    layout::Symbol = :chat
    status::String = "idle"
    created_at::Float64 = time()
end

"Session-owned transcript (the app's store, keyed by the session id)."
conversationOf(s::ChatSession) = conversationFor(s.id)

"""
A spawned TERMINAL session: the root chat's child. Two interfaces (the terminal
pane and its chat rail), so two monitors; its driver is the terminal agent loop.
"""
Base.@kwdef mutable struct TerminalSession <: AbstractSession
    id::String
    kind::Symbol = :terminal          # terminal transport; remote != "" means SSH
    remote::String = ""               # ssh target (user@host)
    relation::String = ""             # "sibling" | "child" ("" legacy)
    parent::Union{Nothing,String} = nothing
    children::Vector{String} = String[]
    repl::Union{Nothing,ReplSession} = nothing
    interfaces::Vector{Symbol} = Symbol[:terminal, :chat]
    layout::Symbol = :split
    status::String = "idle"
    created_at::Float64 = time()
end

abstract type TerminalTransport end
struct LocalTerminalTransport <: TerminalTransport end
struct SSHTerminalTransport <: TerminalTransport end

terminal_transport(ts::TerminalSession) =
    isempty(strip(ts.remote)) ? LocalTerminalTransport() : SSHTerminalTransport()
terminal_transport(::Any) = LocalTerminalTransport()
is_ssh_transport(x) = terminal_transport(x) isa SSHTerminalTransport

abstract type AbstractBrowserSession end
Base.@kwdef mutable struct BrowserSession <: AbstractPanelSession
    id::String = string("browser-", uuid4())
    parent::Union{Nothing,String} = nothing
    children::Vector{String} = String[]
    url::String = "about:blank"
    status::String = "idle"
    interfaces::Vector{Symbol} = Symbol[:browser, :chat]
    layout::Symbol = :browser
    created_at::Float64 = time()
end

Base.@kwdef mutable struct TypstSession <: AbstractPanelSession
    id::String = string("typst-", uuid4())
    parent::Union{Nothing,String} = nothing
    children::Vector{String} = String[]
    path::String = ""
    project_root::String = ""
    editor_id::String = ""
    pdf_id::String = ""
    url::String = ""
    status::String = "editing"
    interfaces::Vector{Symbol} = Symbol[:typst, :editor, :pdf, :chat]
    layout::Symbol = :typst
    created_at::Float64 = time()
end

Base.@kwdef mutable struct WorkspaceSession <: AbstractPanelSession
    id::String = string("workspace-", uuid4())
    parent::Union{Nothing,String} = nothing
    children::Vector{String} = String[]
    path::String = ""
    status::String = "idle"
    interfaces::Vector{Symbol} = Symbol[:workspace, :chat]
    layout::Symbol = :workspace
    created_at::Float64 = time()
end

abstract type AbstractFileTreeSession end
Base.@kwdef mutable struct FileTreeSession <: AbstractPanelSession
    id::String = string("filetree-", uuid4())
    parent::Union{Nothing,String} = nothing
    children::Vector{String} = String[]
    folder_id::String = ""
    status::String = "idle"
    interfaces::Vector{Symbol} = Symbol[:filetree, :chat]
    layout::Symbol = :filetree
    created_at::Float64 = time()
end

"""
Top-level empty container: parent of compound sessions, owns no panels
and no driver. The phantom pane is its only UI. First launch from empty
creates a CompoundSession child (template-driven).
"""
Base.@kwdef mutable struct EmptySession <: AbstractSession
    id::String = string("empty-", uuid4())
    kind::Symbol = :empty
    parent::Union{Nothing,String} = nothing
    children::Vector{String} = String[]
    interfaces::Vector{Symbol} = Symbol[:phantom]
    layout::Symbol = :empty
    status::String = "idle"
    created_at::Float64 = time()
end

"""
Compound session: an ordered sibling group with a driver and a template.
Child of EmptySession (top compound) or of a session in a parent compound
(nested compound = child session, inset in the parent's center). Siblings
are its children; chat/workspace siblings are the sharable facets bound to
`driver_session_id`. Templates declare siblings+driver+facets explicitly
(no hidden defaults beyond the named default template).
"""
Base.@kwdef mutable struct CompoundSession <: AbstractSession
    id::String = string("compound-", uuid4())
    kind::Symbol = :compound
    parent::Union{Nothing,String} = nothing
    children::Vector{String} = String[]
    driver_session_id::String = ""
    template::String = "chat+workspace"
    interfaces::Vector{Symbol} = Symbol[:chat, :workspace]
    layout::Symbol = :compound
    status::String = "idle"
    created_at::Float64 = time()
end

const SESSIONS = Dict{String,Any}()
const SESSIONS_LOCK = ReentrantLock()
const CHAT_SESSION = Ref{Union{Nothing,ChatSession}}(nothing)

function registerSession!(s)
    lock(SESSIONS_LOCK) do
        SESSIONS[String(s.id)] = s
        try
            ensureDefaultWorkspace!(s)
        catch err
            @debug "Flooty workspace auto-register failed" exception = err
        end
        # Link to the parent generically for EVERY session type (including
        # Editor/PDF/Canvas layers), so spawn code never needs ad-hoc pushes.
        parent_id = try getproperty(s, :parent) catch; nothing end
        if parent_id !== nothing
            parent = get(SESSIONS, String(parent_id), nothing)
            if parent !== nothing && hasproperty(parent, :children)
                child_id = String(s.id)
                kids = getproperty(parent, :children)
                child_id in kids || push!(kids, child_id)
            end
        end
        try
            _registerGraphSession!(s)
        catch err
            @debug "graph session registration failed" exception = err
        end
        return s
    end
end

sessionForId(id::AbstractString) = lock(SESSIONS_LOCK) do
    get(SESSIONS, String(id), nothing)
end

"Register the TERMINAL session behind `repl` (id = its terminal id), linked to `parent_id`."
function registerTerminalSession!(repl; parent_id::Union{Nothing,AbstractString} = nothing,
                                 kind::Symbol = :terminal,
                                 remote::AbstractString = "",
                                 relation::AbstractString = "")
    id = FlootyPTYLayer.sessionIdFor(repl)
    isempty(id) && return nothing
    return lock(SESSIONS_LOCK) do
        held = get(SESSIONS, id, nothing)
        if held !== nothing
            ensureDefaultWorkspace!(held)
            held isa TerminalSession && !isempty(strip(held.remote)) &&
                Threads.@spawn try registerRemoteWorkspaceSession!(held; force_root = true) catch err; @debug "remote workspace registration failed" exception = err end
            return held
        end
        given = parent_id === nothing || isempty(parent_id) ? nothing : String(parent_id)
        rel = String(relation)
        comp = ensureTopCompound!()
        # SIBLING vs CHILD are different edges:
        #  * sibling = same parent as the asking node; a parentless/root
        #    sibling lives directly under the compound (never nested as child)
        #  * child = nested under the asking session; keep the driver chat as
        #    its parent too (do NOT remap it to a compound sibling)
        #  * legacy (no relation): parentless/root-adopting terminals parent
        #    under the top compound.
        parent = if rel == "child"
            given === nothing ? String(comp.driver_session_id) : given
        elseif rel == "sibling"
            given === nothing ? String(comp.id) : given
        else
            p0 = given
            if p0 === nothing || p0 == comp.driver_session_id
                p0 = String(comp.id)
            end
            p0
        end
        # Explicit child/sibling edges under an ordinary session belong to
        # that session's nested compound (own driver chat + own workspace).
        if (rel == "child" || rel == "sibling") && parent !== nothing
            parent = spawnParentId(parent, rel)
        end
        ts = TerminalSession(id = id, parent = parent, repl = repl,
                             kind = :terminal, remote = String(remote),
                             relation = rel)
        SESSIONS[id] = ts
        _registerGraphSession!(ts)
        if parent !== nothing && haskey(SESSIONS, parent)
            p = SESSIONS[parent]
            if p isa AbstractSession
                id in p.children || push!(p.children, id)
            end
        end
        ensureDefaultWorkspace!(ts)
        !isempty(strip(remote)) &&
            Threads.@spawn try registerRemoteWorkspaceSession!(ts; force_root = true) catch err; @debug "remote workspace registration failed" exception = err end
        return ts
    end
end

"""
    setParent!(id, newParentId) -> Bool

Move a session under a new parent ("" makes it a root). The old parent's
child list loses it, the new one gains it, and the session's `parent` field
follows — the tree the page draws and the tree the app drives stay the same
tree.

Returns false when the move is impossible: an unknown session, an unknown
parent, a move onto itself, or a move that would put a session under one of
its own descendants.
"""
function setParent!(id::AbstractString, newParentId::AbstractString)
    child = String(id)
    parent = String(newParentId)
    return lock(SESSIONS_LOCK) do
        sess = get(SESSIONS, child, nothing)
        sess === nothing && return false
        if !isempty(parent)
            get(SESSIONS, parent, nothing) === nothing && return false
            parent == child && return false
            descendant = false
            # A session cannot hang under its own descendant: moving a under
            # c (c already hangs under a) would make a its own descendant.
            for cid in descendantsOf(child)
                if cid == parent
                    descendant = true
                    break
                end
            end
            descendant && return false
        end
        old = sess.parent
        if old !== nothing
            p = get(SESSIONS, old, nothing)
            if p isa AbstractSession
                filter!(!=(child), p.children)
            end
        end
        sess.parent = isempty(parent) ? nothing : parent
        if !isempty(parent)
            p = get(SESSIONS, parent, nothing)
            if p isa AbstractSession
                child in p.children || push!(p.children, child)
            end
        end
        return true
    end
end

"Every session id below `id` (the subtree, without `id` itself)."
function descendantsOf(id::AbstractString)
    out = String[]
    stack = String[String(id)]
    while !isempty(stack)
        cur = pop!(stack)
        node = get(SESSIONS, cur, nothing)
        node === nothing && continue
        kids = (node isa AbstractSession) ? node.children : String[]
        for cid in kids
            cid in out || push!(out, cid)
            push!(stack, cid)
        end
    end
    return out
end

"Remove one session id from the registry and its parent's child list."
function detachSession!(sess)
    parent = sess.parent
    if parent !== nothing
        p = sessionForId(parent)
        if p isa AbstractSession
            filter!(!=(sess.id), p.children)
        end
    end
    lock(SESSIONS_LOCK) do
        delete!(SESSIONS, sess.id)
    end
    return nothing
end

"Close descendants first, then the session itself; collect ids for the page."
function closeSessionSubtree!(sess, closed::Vector{String})
    captureAndCloseMainContext!(sess)
    for cid in copy(sess.children)
        child = sessionForId(cid)
        child === nothing && continue
        closeSessionSubtree!(child, closed)
    end
    if sess isa TerminalSession
        # Headless children have no UI registry entry; close the PTY directly
        # first, then let the UI kill path unlink/teardown if it owns the id.
        sess.repl === nothing || try
            closeSession!(sess.repl)
        catch err
            @debug "closeSessionSubtree!: closeSession! failed" exception = err
        end
        try
            FlootyPTYLayer.handleTerminalKill(String(sess.id); force = true)
        catch err
            @debug "closeSessionSubtree!: terminal kill failed" exception = err
        end
    end
    layer = sess === nothing || sess isa TerminalSession ? nothing : FlootyAbstract.session_layer_for_session!(sess)
    if layer !== nothing
        try
            layer.close(sess)
        catch err
            @debug "closeSessionSubtree!: layer close failed" exception = err
            detachSession!(sess)
        end
    else
        stopChatMonitor!(String(sess.id))
        try
            stopTrajectoryMonitor!(sess isa TerminalSession && sess.repl !== nothing ? sess.repl : sess)
        catch
        end
        detachSession!(sess)
    end
    push!(closed, String(sess.id))
    return nothing
end

"Collect a subtree's ids, children before parents, for the page."
function collectSessionSubtreeIds!(sess, out::Vector{String})
    for cid in copy(sess.children)
        child = sessionForId(cid)
        child === nothing && continue
        collectSessionSubtreeIds!(child, out)
    end
    push!(out, String(sess.id))
    return out
end

"""
    closeChatSession!(session_id) -> closed_ids

Close a user-visible ChatSession and its descendants. The PRIMARY root chat is
the app's home surface and is never closed. Returns every session id the page
must remove (terminal children are gone too).

The ids are returned IMMEDIATELY and the teardown runs in a task: killing a
terminal pushes exit events to the same WebView, and doing that inside the
`flootyCloseChat` binding would deadlock waiting for the binding's response.
"""
function closeChatSession!(session_id::AbstractString)::Vector{String}
    sess = sessionForId(session_id)
    sess isa ChatSession || return String[]
    sess === rootChatSession() && return String[]
    closed = String[]
    collectSessionSubtreeIds!(sess, closed)
    @async begin
        try
            closeSessionSubtree!(sess, String[])
        catch err
            @debug "closeChatSession!: teardown failed" exception = err
        end
    end
    return closed
end

"Unlink a dead terminal session from the tree (close hook)."
function unlinkTerminalSession!(repl)
    id = FlootyPTYLayer.sessionIdFor(repl)
    isempty(id) && return false
    stopChatMonitor!(id)
    try
        stopTrajectoryMonitor!(repl)
    catch
    end
    captureAndCloseMainContext!(repl)
    return lock(SESSIONS_LOCK) do
        ts = get(SESSIONS, id, nothing)
        ts === nothing && return false
        # A REVIVED terminal: the tree entry now belongs to the NEW session
        # (the revive swapped the repl behind the same id). Unlinking it here
        # would drop the LIVE terminal from the tree — the agent's traces,
        # steering and parent lookups would stop seeing it.
        if ts isa TerminalSession && ts.repl !== repl
            return false
        end
        pop!(SESSIONS, id, nothing)
        if ts isa TerminalSession && ts.parent !== nothing &&
           haskey(SESSIONS, ts.parent)
            p = SESSIONS[ts.parent]
            if p isa AbstractSession
                filter!(!=(id), p.children)
            end
        end
        return true
    end
end

"Create (once) and return the root chat session."
function ensureRootChatSession!()
    s = CHAT_SESSION[]
    s === nothing || return s
    s = registerSession!(ChatSession())
    CHAT_SESSION[] = s
    registerRootUtility!(s)
    ensureRootContext!(s)
    return s
end

rootChatSession() = CHAT_SESSION[]

const EMPTY_SESSION = Ref{Union{Nothing,EmptySession}}(nothing)
const TOP_COMPOUND = Ref{Union{Nothing,CompoundSession}}(nothing)

"Create (once) and return the top-level empty container session."
function ensureEmptySession!()
    s = EMPTY_SESSION[]
    s === nothing || return s
    s = registerSession!(EmptySession())
    EMPTY_SESSION[] = s
    return s
end

emptySession() = EMPTY_SESSION[]
topCompoundSession() = TOP_COMPOUND[]

"""
    ensureTopCompound!() -> CompoundSession

Create (once) the top compound under Empty from the default template
`chat+workspace`: the root ChatSession becomes its driver sibling and a
WorkspaceSession sibling is added. Called lazily on first launch from
empty (root-chat creation via ensureRootChatSession! callers that need a
compound, and first parentless terminal spawns) — never at boot, so an
empty container stays truly empty (phantom only) until first launch.
"""
function ensureTopCompound!()
    c = TOP_COMPOUND[]
    c !== nothing && return c
    empty = ensureEmptySession!()
    chat = ensureRootChatSession!()
    c = registerSession!(CompoundSession(parent = empty.id,
                                         driver_session_id = String(chat.id),
                                         template = "chat+workspace"))
    try
        setParent!(String(chat.id), String(c.id))
    catch
        try chat.parent = c.id catch end
    end
    # Merge folders granted under the root chat's legacy per-session key
    # into the compound workspace so pre-compound grants carry over.
    try
        oldWs = ensureWorkspace!(String(chat.id))
        compWs = ensureWorkspace!(String(c.id))
        for fid in oldWs.folder_order
            of = get(oldWs.folders, fid, nothing)
            of === nothing && continue
            nf = FlootyWorkspaces.add_pending_folder_to_workspace!(compWs, String(of.path);
                name = folderDisplayName(String(of.path)), added_by = WORKSPACE_OWNER_ID[],
                recursive = true, readonly = Bool(of.readonly),
                permissions = copy(of.permissions))
            prov = workspaceProviderFor(of)
            providerKind(prov) === :ssh && registerWorkspaceProvider!(nf.id, prov)
        end
    catch err
        @debug "compound workspace merge failed" exception = err
    end
    registerSession!(WorkspaceSession(parent = c.id))
    TOP_COMPOUND[] = c
    return c
end

"""
    ensureChildCompound!(parent) -> CompoundSession

Return the nested compound session under `parent` (creating it once): a
CompoundSession whose parent is the ordinary session `parent`, with its own
driver ChatSession and WorkspaceSession siblings. Child/sibling spawns under
`parent` attach to this compound, so they share their own chat/workspace only
with each other — never with the parent compound.
"""
function ensureChildCompound!(parent)
    # A nested child compound lives inside the top compound's tree.
    ensureTopCompound!()
    lock(SESSIONS_LOCK) do
        pid = String(parent.id)
        for cid in parent.children
            c = sessionForId(String(cid))
            c isa CompoundSession && return c
        end
        q = registerSession!(CompoundSession(parent = pid,
                                             template = "chat+workspace"))
        d = registerSession!(ChatSession(parent = String(q.id), layout = :chat))
        q.driver_session_id = String(d.id)
        registerSession!(WorkspaceSession(parent = String(q.id)))
        return q
    end
end

"""
    spawnParentId(parent_id, relation) -> String

Resolve the backend container for a spawn: child/sibling edges under an
ordinary session are routed into that session's nested compound; edges from
a compound attach directly to it. Other relations/legacy keep the given id.
"""
function spawnParentId(parent_id::AbstractString, relation::AbstractString)
    rel = lowercase(strip(String(relation)))
    pid = String(parent_id)
    (rel == "child" || rel == "sibling") || return pid
    if isempty(pid)
        return rel == "sibling" ? String(ensureTopCompound!().id) : ""
    end
    p = sessionForId(pid)
    p === nothing && return pid
    p isa EmptySession && return pid
    return p isa CompoundSession ? String(p.id) : String(ensureChildCompound!(p).id)
end

"""
    uiParentForSpawn(requested, relation, mapped) -> String

Frontend tree parent for a spawn. The page groups nested siblings under the
requesting session (or under the parent of a nested compound); top-level
compound spawns remain parented to the compound.
"""
function uiParentForSpawn(requested::AbstractString, relation::AbstractString,
                          mapped::AbstractString)
    req = String(requested)
    rel = lowercase(strip(String(relation)))
    if (rel == "child" || rel == "sibling") && !isempty(req)
        r = sessionForId(req)
        if r isa CompoundSession
            if r.parent !== nothing
                pp = sessionForId(String(r.parent))
                pp isa EmptySession && return String(r.id)
                return String(r.parent)
            end
            return String(r.id)
        end
        return req
    end
    return isempty(req) ? String(mapped) : req
end

"Nearest CompoundSession ancestor of `sess` (itself included), or nothing."
function compoundOf(sess)
    cur = sess
    for _ in 1:32
        cur === nothing && return nothing
        cur isa CompoundSession && return cur
        pid = try getproperty(cur, :parent) catch; nothing end
        pid === nothing && return nothing
        cur = sessionForId(String(pid))
    end
    return nothing
end

"Driver session of a compound (resolved from driver_session_id), or nothing."
driverSession(comp::CompoundSession) = sessionForId(comp.driver_session_id)
driverSessionFor(sess) = (c = compoundOf(sess); c === nothing ? nothing : driverSession(c))

"Ordered siblings of a compound, driver first."
function compoundSiblings(comp::CompoundSession)
    out = Any[]
    for id in comp.children
        s = sessionForId(String(id))
        s === nothing && continue
        push!(out, s)
    end
    drv = driverSession(comp)
    if drv !== nothing
        filter!(s -> s !== drv, out)
        pushfirst!(out, drv)
    end
    return out
end

"One roster line: kind/id/status (+ remote, path/url, terminal tail)."
function siblingRosterLine(s, me = nothing)
    kind = try String(s.kind) catch; String(nameof(typeof(s))) end
    st = try String(s.status) catch; "" end
    extra = ""
    if s isa TerminalSession
        isempty(strip(String(s.remote))) || (extra *= " remote=$(s.remote)")
        tail = try
            t = FlootyPTYLayer.tailText(s.repl.tail)
            ls = [strip(x) for x in split(t, '\n') if !isempty(strip(x))]
            isempty(ls) ? "" : join(ls[max(1, end - 3):end], " | ")
        catch
            ""
        end
        isempty(tail) || (extra *= " tail: " * first(tail, 240))
    elseif hasproperty(s, :path) && !isempty(try String(s.path) catch; "" end)
        extra *= " path=$(s.path)"
    elseif hasproperty(s, :url) && !isempty(try String(s.url) catch; "" end)
        extra *= " url=$(first(String(s.url), 80))"
    end
    you = (me !== nothing && s === me) ? " (you)" : ""
    return "- $kind $(s.id) status=$st$extra$you"
end

"""
    compoundRosterContext(sess) -> String

Driver-visible roster of the session's compound for prompt context. The
driver agent (usually the chat session) sees every sibling, its state,
and terminal tails, and can work on siblings directly (targeted actions)
or spawn new ones. Empty when the session is in no compound.
"""
function compoundRosterContext(sess)
    comp = compoundOf(sess)
    comp === nothing && return ""
    drv = driverSession(comp)
    isDriver = drv !== nothing && String(drv.id) == String(sess.id)
    header = isDriver ?
             "COMPOUND (you are the DRIVER agent for compound $(comp.id)):" :
             "COMPOUND (driver=$(comp.driver_session_id)):"
    lines = String[header]
    for s in compoundSiblings(comp)
        push!(lines, siblingRosterLine(s, sess))
    end
    if isDriver
        push!(lines, "Work on an existing terminal sibling with " *
                     "{\"action\":\"terminal\",\"session_id\":\"<id above>\",\"task\":\"...\"}; " *
                     "spawnSibling/spawnChild for new sessions; openFile/switchTab act in editor siblings.")
    end
    return join(lines, "\n")
end

"""
    compoundContextPacket(sess) -> String

Context attached to a spawned sibling/child at spawn time (roster +
workspace folders), so the new session's agent starts oriented in the
compound hierarchy instead of with a bare task string.
"""
function compoundContextPacket(sess)
    lines = String[]
    comp = compoundOf(sess)
    if comp !== nothing
        push!(lines, "COMPOUND $(comp.id) template=$(comp.template) driver=$(comp.driver_session_id):")
        for s in compoundSiblings(comp)
            push!(lines, siblingRosterLine(s, sess))
        end
    else
        sibs = sessionSiblings(sess)
        if !isempty(sibs)
            push!(lines, "SIBLINGS:")
            for s in sibs
                push!(lines, siblingRosterLine(s, sess))
            end
        end
    end
    try
        infos = listWorkspaceFolderInfos(_workspaceKey(sess))
        paths = String[]
        for i in infos
            p = try String(i.path) catch; "" end
            isempty(p) || push!(paths, p)
        end
        isempty(paths) || push!(lines, "WORKSPACE FOLDERS: " * join(paths, ", "))
    catch
    end
    return join(lines, "\n")
end

# ---- traces / steering ------------------------------------------------------
"An observation from one interface's monitor (advisory, never an action)."
struct SessionTrace
    session_id::String
    interface::Symbol
    kind::String
    text::String
    at::Float64
end
SessionTrace(id, interface, kind, text) =
    SessionTrace(String(id), Symbol(interface), String(kind), String(text), time())

const PARENT_NOTES = Dict{String,Vector{String}}()
const PARENT_NOTES_LOCK = ReentrantLock()

"Record a child trace for its parent's driver. Root sessions have no parent."
function pushTraceToParent!(sess, tr::SessionTrace)
    parent = sess isa AbstractSession ? sess.parent : nothing
    parent === nothing && return false
    lock(PARENT_NOTES_LOCK) do
        push!(get!(Vector{String}, PARENT_NOTES, String(parent)),
              string(sess.id, "/", tr.interface, "/", tr.kind, ": ", tr.text))
    end
    return true
end

"Drain a session's incoming traces/steering notes."
takeParentNotes!(id::AbstractString) = lock(PARENT_NOTES_LOCK) do
    pop!(PARENT_NOTES, String(id), String[])
end

"""
    forwardSplitInsight!(child, body) :: Bool

A split child's monitor and its main driver share observations: the insight goes
to the CHILD's driver (its own note) and to the MAIN driver, prefixed `split
pane:`. That is the shared monitor the main agent needs to notice the user
working in the temporary pane.
"""
function forwardSplitInsight!(child, body::AbstractString)
    isempty(strip(String(body))) && return false
    parent = try
        FlootyPTYLayer.splitParentSession(child)
    catch
        nothing
    end
    parent === nothing && return false
    pushMonitorNote!(parent, "split pane: " * String(body); source = :terminal)
    return true
end

"""
    forwardParentInsight!(child, body) :: Bool

A CHILD terminal's monitor insight becomes a trace for its parent driver —
except for the root chat's own first terminal (the ambient monitor stays in its
tab) and split children (which use the split-pane MONITOR NOTE channel).
"""
function forwardParentInsight!(child, body::AbstractString)
    isempty(strip(String(body))) && return false
    id = FlootyPTYLayer.sessionIdFor(child)
    isempty(id) && return false
    ts = sessionForId(id)
    ts isa TerminalSession || return false
    ts.parent === nothing && return false
    root = rootChatSession()
    (root !== nothing && ts.parent == root.id) && return false
    return pushTraceToParent!(ts, SessionTrace(ts.id, :terminal, "insight",
                                               String(body)))
end

# ---- child sessions (one abstraction; split is only a presentation) --------
"Session object for a ReplSession's TerminalSession, or itself."
function sessionNode(sess)
    sess isa ReplSession && return sessionForId(FlootyPTYLayer.sessionIdFor(sess))
    return sess
end

"Child session objects (TerminalSession/ChatSession) in creation order."
function childSessions(sess)
    node = sessionNode(sess)
    (node isa AbstractSession) ||
        return Any[]
    out = Any[]
    for id in copy(node.children)
        c = sessionForId(id)
        c === nothing || push!(out, c)
    end
    return out
end

"Terminal children (split panes AND terminal tabs) in creation order."
function childTerminals(sess)
    [c for c in childSessions(sess) if c isa TerminalSession && c.repl !== nothing]
end

"Terminal child `n` (1-based), or nothing."
function childTerminalAt(sess, n::Integer)
    kids = childTerminals(sess)
    1 <= n <= length(kids) ? kids[Int(n)] : nothing
end

"Chat children in creation order."
function childChats(sess)
    [c for c in childSessions(sess) if c isa ChatSession]
end

"Durably steer a session (parent driver -> child driver)."
function steerSession!(to_id::AbstractString, kind::AbstractString,
                       text::AbstractString)
    lock(PARENT_NOTES_LOCK) do
        push!(get!(Vector{String}, PARENT_NOTES, String(to_id)),
              "STEER " * String(kind) * ": " * String(text))
    end
    return true
end

# ---- compound sessions / children ------------------------------------------
"Interfaces declared by a session (a compound session declares several)."
function sessionInterfaces(sess)
    try
        v = getproperty(sess, :interfaces)
        return v isa AbstractVector ? Symbol[Symbol(String(x)) for x in v] : Symbol[]
    catch
        return Symbol[]
    end
end

isCompoundSession(sess) = sess isa CompoundSession

"Siblings of a session: other children of the same parent, or utility edges."
function sessionSiblings(sess)
    out = Any[]
    parent_id = try getproperty(sess, :parent) catch; nothing end
    if parent_id !== nothing
        parent = sessionForId(String(parent_id))
        if parent !== nothing && hasproperty(parent, :children)
            for id in getproperty(parent, :children)
                id == String(sess.id) && continue
                s = sessionForId(String(id))
                s !== nothing && push!(out, s)
            end
        end
    end
    return out
end

"""
    notifyParentOfChild!(child, kind, text; source) -> Bool

The child→parent channel for compound/subagent sessions: a concrete child
status/advice event reaches the parent's DRIVER note queue and the durable
parent-trace store. User or agent actions in a child editor use the same path.
"""
function notifyParentOfChild!(child, kind::AbstractString, text::AbstractString;
                             source::Symbol = :child)
    parent_id = try getproperty(child, :parent) catch; nothing end
    parent_id === nothing && return false
    parent = sessionForId(String(parent_id))
    parent === nothing && return false
    body = string(String(child.id), "/", source, "/", String(kind), ": ", String(text))
    pushMonitorNote!(parent, body; source = source)
    pushTraceToParent!(child, SessionTrace(String(child.id), source, String(kind), String(text)))
    return true
end

"""
    commissionChildSession!(parent, child; task, name) -> child

Attach `child` to `parent` as a subagent: parent link, a fresh task/advice
channel, and a spawned trace back to the parent so it can report on the child.
"""
function commissionChildSession!(parent, child; task::AbstractString = "",
                                 name::AbstractString = "")
    try
        setParent!(String(child.id), String(parent.id))
    catch
        try
            child.parent = parent.id
        catch
        end
    end
    lock(PARENT_NOTES_LOCK) do
        delete!(PARENT_NOTES, String(child.id))
    end
    if !isempty(strip(String(task)))
        steerSession!(String(child.id), "task", String(task))
        pushMonitorNote!(child, "TASK: " * String(task); source = :parent)
    end
    notifyParentOfChild!(child, "spawned",
        (isempty(strip(String(name))) ? String(child.id) : String(name)) *
        (isempty(strip(String(task))) ? "" : " — " * first(String(task), 160)))
    return child
end

"Driver-published, concrete session status (mirrored to the parent)."
function setSessionStatus!(sess, status::AbstractString)
    (sess isa AbstractSession) ||
        return nothing
    sess.status = String(status)
    return nothing
end

"Status + parent trace for the terminal driver (called by the agent loop)."
function publishTerminalStatus!(repl, status::AbstractString)
    id = FlootyPTYLayer.sessionIdFor(repl)
    isempty(id) && return false
    ts = sessionForId(id)
    ts isa TerminalSession || return false
    setSessionStatus!(ts, status)
    pushTraceToParent!(ts, SessionTrace(ts.id, :terminal, "status", String(status)))
    return true
end

# ---- chat monitor -----------------------------------------------------------
# A STANDING watcher of the CHAT interface: the page reports typing/pauses, the
# loop samples the settled draft, and a cooldown gates model calls. Its insight
# is advisory: a MONITOR NOTE for the chat driver.
Base.@kwdef mutable struct ChatMonitor
    session_id::String
    cooldown_s::Float64 = 20.0
    pause_s::Float64 = 2.0
    poll_s::Float64 = 0.5
    min_chars::Int = 3
    insights::Int = 0
    announced::Bool = false
    # STANDING watcher state (like the terminal monitor): the page reports the
    # draft/typing, the loop samples it, and only a settled draft reaches the
    # model. Nothing here is one-shot.
    draft::String = ""
    paused_draft::String = ""
    paused_idle::Float64 = 0.0
    last_evaluated::String = ""
    last_eval_at::Float64 = 0.0
    inflight::Bool = false
    note_key::Any = nothing
    task::Union{Nothing,Task} = nothing
    stop::Bool = false
end

const CHAT_MONITORS = Dict{String,ChatMonitor}()
const CHAT_MONITORS_LOCK = ReentrantLock()
# Test hook: probes inject a completion instead of calling a model.
const CHAT_MONITOR_COMPLETE = Ref{Union{Nothing,Function}}(nothing)

const CHAT_MONITOR_PROMPT = """
You are the ambient USER MONITOR of the input draft. The user typed in the
assistant's chat box, then PAUSED. Judge ONLY that draft: its intent, clarity,
and whether it is worth clarifying before it is sent.
Do NOT discuss the terminal, shell, commands, files, or the agent's actions.
You do not receive a terminal snapshot; do not speculate about one.
Reply with EXACTLY ONE JSON object, no markdown:
{"decision":"observe","confidence":0.0}                 nothing worth saying
{"decision":"insight","title":"<t>","body":"<b>","confidence":0.0} a short useful observation
Speak only when useful: a destructive/irreversible action is being prepared, a
clear question is half-formed, or a concrete detail is missing. Never restate
the draft. Be terse.
"""

function chatMonitorFor(id::AbstractString)::ChatMonitor
    key = String(id)
    return lock(CHAT_MONITORS_LOCK) do
        get!(CHAT_MONITORS, key) do
            ChatMonitor(session_id = key)
        end
    end
end

"Resolve the session whose model/notes this chat monitor uses."
function chatMonitorNoteKey(sess)
    sess isa ChatSession && return sess
    if sess isa TerminalSession && sess.repl !== nothing
        return sess.repl
    end
    return try
        FlootyPTYLayer.sessionForTerminalId(String(sess.id))
    catch
        nothing
    end
end

"""
    announceChatMonitor!(session_id, wv)

The Chat tab is a monitor surface: it must say it is alive before it has an
insight. Once per session.
"""
function announceChatMonitor!(session_id::AbstractString, wv)::Bool
    wv === nothing && return false
    m = chatMonitorFor(session_id)
    m.announced && return false
    m.announced = true
    pushAgentEventToWindow(wv, AgentMonitorThinkingEvent(
        String(session_id), "user monitor attached — watching user intent"))
    return true
end

"""
    startChatMonitor!(session_id; note_key = nothing, wv = nothing)

Start the STANDING chat watcher for a session. Idempotent: one loop per chat
session, exactly like `startMonitor!` for a terminal. The loop samples the
page-reported draft; a settled draft is the episode that reaches the model.
"""
function startChatMonitor!(session_id::AbstractString;
                           note_key = nothing, wv = nothing)::Bool
    monitorsEnabled() || return false
    m = chatMonitorFor(session_id)
    note_key === nothing || (m.note_key = note_key)
    m.stop = false
    announceChatMonitor!(String(session_id), wv)
    if m.task === nothing || istaskdone(m.task)
        m.task = @async chatMonitorLoop(m)
    end
    return true
end

"Stop a chat watcher (session closed / test teardown)."
function stopChatMonitor!(session_id::AbstractString)
    m = lock(CHAT_MONITORS_LOCK) do
        pop!(CHAT_MONITORS, String(session_id), nothing)
    end
    m === nothing && return false
    m.stop = true
    return true
end

"""
    migrateChatMonitor!(old_id, new_id; note_key = nothing)

The FIRST terminal adopts the chat-only thread; its Chat tab is the same
surface, now keyed by the terminal id. Transfer the watcher (including the
`announced` flag) so both a root monitor and a terminal monitor cannot attach
to one transcript.
"""
function migrateChatMonitor!(old_id::AbstractString, new_id::AbstractString;
                             note_key = nothing)::Bool
    String(old_id) == String(new_id) && return false
    old = lock(CHAT_MONITORS_LOCK) do
        pop!(CHAT_MONITORS, String(old_id), nothing)
    end
    old === nothing && return false
    old.stop = true
    m = chatMonitorFor(new_id)
    m.note_key = note_key === nothing ? old.note_key : note_key
    m.announced = old.announced
    m.insights = old.insights
    m.draft = old.draft
    m.paused_draft = old.paused_draft
    m.paused_idle = old.paused_idle
    m.last_evaluated = old.last_evaluated
    m.last_eval_at = old.last_eval_at
    startChatMonitor!(String(new_id); note_key = m.note_key,
                      wv = FlootyPTYLayer.activeTerminalUiWebview())
    return true
end

"""
    chatMonitorLoop(m)

Standing sampler, the chat-side analogue of `monitorLoop`: every `poll_s` it
looks at the latest page-reported draft. Only a draft that has been idle for
`pause_s`, has not been evaluated, and is outside the cooldown reaches the
model. The model call runs in its own task, so sampling never blocks.
"""
function chatMonitorLoop(m::ChatMonitor)
    while !m.stop
        sleep(m.poll_s)
        m.stop && break
        try
            sess = sessionForId(m.session_id)
            sess === nothing && (m.stop = true; break)
            wv = FlootyPTYLayer.activeTerminalUiWebview()
            wv === nothing && continue
            announceChatMonitor!(m.session_id, wv)
            now = time()
            draft = strip(m.paused_draft)
            length(draft) < m.min_chars && continue
            # Only a PAUSE event marks a draft settled. A late "typing" report
            # must not erase that state (page calls can arrive out of order).
            draft == strip(m.draft) || continue
            draft == m.last_evaluated && continue
            m.inflight && continue
            now - m.last_eval_at < m.cooldown_s && continue
            m.last_evaluated = draft
            m.last_eval_at = now
            m.inflight = true
            @async begin
                try
                    evaluateChatMonitor!(m, sess, draft, m.paused_idle)
                finally
                    m.inflight = false
                end
            end
        catch err
            @debug "chat monitor sample failed" exception = err
        end
    end
    return nothing
end

"""
    evaluateChatMonitor!(m, sess, draft, idle_s)

One model-backed chat-monitor decision. Extracted from the old one-shot trace;
the standing loop now calls it.
"""
function evaluateChatMonitor!(m::ChatMonitor, sess, draft::AbstractString,
                              idle_s::Real)
    wv = FlootyPTYLayer.activeTerminalUiWebview()
    wv === nothing && return nothing
    note_key = m.note_key === nothing ? chatMonitorNoteKey(sess) : m.note_key
    try
        fn = CHAT_MONITOR_COMPLETE[]
        if fn === nothing
            # Honor the tab's MONITOR model, not the process global.
            fn = monitorCompleteFn(sessionModelConfig(note_key))
        end
        reply = _offthread() do
            fn(OllamaMessage[
                OllamaMessage(role = "system", content = CHAT_MONITOR_PROMPT),
                OllamaMessage(role = "user",
                    content = "The user paused after typing (idle " *
                              string(round(Float64(idle_s); digits = 1)) *
                              "s). Current draft:\n" * draft),
            ])
        end
        # The monitor's REASONING is its visible voice in the Monitor tab.
        thinking = strip(extractThinking(reply))
        if !isempty(thinking)
            pushAgentEventToWindow(wv,
                AgentMonitorThinkingEvent(String(m.session_id), thinking))
        end
        dec = extractActionJson(stripThinking(reply))
        dec === nothing || publishMonitorConfidence!(
            String(m.session_id), dec, :chat)
        if dec === nothing
            pushAgentEventToWindow(wv, AgentMonitorThinkingEvent(
                String(m.session_id), "observe — no structured insight"))
            return nothing
        end
        decword = lowercase(String(get(dec, "decision", "observe")))
        if decword != "insight"
            pushAgentEventToWindow(wv, AgentMonitorThinkingEvent(
                String(m.session_id), "observe — " * decword))
            return nothing
        end
        body = strip(String(get(dec, "body", "")))
        isempty(body) && return nothing
        pushMonitorNote!(note_key, body; source = :chat)
        m.insights += 1
        pushAgentEventToWindow(wv,
            AgentInsightEvent(String(m.session_id), body; monitor = :chat))
        if sess isa TerminalSession || sess isa ChatSession
            pushTraceToParent!(sess, SessionTrace(sess.id, :chat, "insight", body))
        end
    catch err
        @debug "chat monitor failed" exception = err
        try
            pushAgentEventToWindow(wv, AgentMonitorThinkingEvent(
                String(m.session_id),
                "monitor error — " * first(sprint(showerror, err), 160)))
        catch
        end
    end
    return nothing
end

"""
    chatInteractionTrace!(session_id, kind, text, idle_s) :: Bool

The chat INTERFACE reports interaction. `typing` updates the standing watcher's
draft and activity; `pause` marks it settled; `attach` starts the watcher. The
loop decides when the draft is model-worthy.
"""
function pdfInteractionTrace!(session_id::AbstractString, kind::AbstractString,
                                text::AbstractString)::Bool
    sess = sessionForId(session_id)
    sess === nothing && return false
    eventKind = lowercase(strip(String(kind)))
    eventText = strip(String(text))
    isempty(eventText) && (eventText = eventKind)
    # Notes carry user comments and the quoted text they anchor to; keep the
    # payload bounded so a long comment cannot flood the agent's context.
    eventText = String(first(eventText, 300))
    pushMonitorNote!(sess, eventKind * ": " * eventText; source = :pdf)
    wv = FlootyPTYLayer.activeTerminalUiWebview()
    if wv !== nothing
        try
            pushAgentEventToWindow(wv, AgentMonitorThinkingEvent(
                String(session_id), "pdf: " * eventText; monitor = :pdf))
        catch
        end
    end
    return true
end

function chatInteractionTrace!(session_id::AbstractString, kind::AbstractString,
                               text::AbstractString, idle_s::Real)::Bool
    sess = sessionForId(session_id)
    sess === nothing && begin
        repl = FlootyPTYLayer.sessionForTerminalId(String(session_id))
        repl === nothing && return false
        sess = registerTerminalSession!(repl)
        sess === nothing && return false
    end
    note_key = chatMonitorNoteKey(sess)
    wv = FlootyPTYLayer.activeTerminalUiWebview()
    if kind == "attach"
        return startChatMonitor!(String(session_id); note_key = note_key, wv = wv)
    end
    if kind == "submit"
        m = chatMonitorFor(sess.id)
        m.draft = ""
        m.paused_draft = ""
        return true
    end
    (kind == "typing" || kind == "pause") || return false
    draft = strip(String(text))
    length(draft) < 3 && return false
    m = chatMonitorFor(sess.id)
    m.draft = draft
    if kind == "pause"
        m.paused_draft = draft
        m.paused_idle = Float64(idle_s)
    end
    startChatMonitor!(String(session_id); note_key = note_key, wv = wv)
    return true
end

# ---- chat driver ------------------------------------------------------------
"Messages for one chat turn: system + steering/monitor notes + transcript."
function chatTurnMessages(sess::ChatSession)::Vector{OllamaMessage}
    conv = conversationOf(sess)
    msgs = OllamaMessage[OllamaMessage(role = "system", content = CHAT_SYSTEM_PROMPT)]
    gpuNote = try
        gpuUsageBrief()
    catch
        ""
    end
    isempty(gpuNote) || push!(msgs, OllamaMessage(
        role = "system", content = "CURRENT GPU STATE: " * gpuNote))
    roster = try compoundRosterContext(sess) catch; "" end
    isempty(roster) || push!(msgs, OllamaMessage(role = "system", content = roster))
    for n in takeParentNotes!(sess.id)
        push!(msgs, OllamaMessage(role = "user", content = "STEER: " * n))
    end
    for n in takeMonitorNotes!(sess)
        push!(msgs, OllamaMessage(role = "user", content = "MONITOR NOTE: " * n))
    end
    append!(msgs, conversationContext(conv))
    return msgs
end
