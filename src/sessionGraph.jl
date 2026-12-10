# sessionGraph.jl — roles, utility ownership and capability edges.
#
# The tree in sessions.jl is the MAIN-session tree. Utilities (chat, workspace,
# file tree, editor, browser) attach to an owning main and may connect to their
# siblings; those sibling edges are a graph, not a tree. This file keeps that
# metadata beside the existing tree without changing the session structs.

const UTILITY_OWNER = Dict{String,String}()
const UTILITY_CAPABILITIES = Dict{String,Set{Symbol}}()
const UTILITY_EDGES = Set{Tuple{String,String}}()
const UTILITY_SUBSCRIPTIONS = Dict{Tuple{String,String},Vector{Function}}()
const SESSION_GRAPH_LOCK = ReentrantLock()

function sessionKindOf(sess)::Symbol
    descriptor = try
        FlootyAbstract.session_layer_for_session!(sess)
    catch
        nothing
    end
    descriptor === nothing ? :custom : descriptor.kind
end

sessionRole(sess) = FlootyAbstract.session_role(sessionKindOf(sess))
sessionContextKind(sess) = FlootyAbstract.session_context_kind(sessionKindOf(sess))
sessionProviders(sess) = FlootyAbstract.session_providers(sessionKindOf(sess))

sessionRole(id::AbstractString) = begin
    sess = sessionForId(String(id))
    sess === nothing ? :unknown : sessionRole(sess)
end

sessionContextKind(id::AbstractString) = begin
    sess = sessionForId(String(id))
    sess === nothing ? :conversation : sessionContextKind(sess)
end

"Register a utility session's owning main session."
function registerUtility!(utility::AbstractString, owner::AbstractString)
    utility = String(utility)
    owner = String(owner)
    lock(SESSION_GRAPH_LOCK) do
        isempty(owner) ? delete!(UTILITY_OWNER, utility) :
            (UTILITY_OWNER[utility] = owner)
    end
    if !isempty(owner)
        ctx = try mainContext(owner) catch; nothing end
        ctx === nothing || lock(MAIN_CONTEXTS_LOCK) do
            utility in ctx.utility_ids || push!(ctx.utility_ids, utility)
        end
    end
    return utility
end

"The owning main session id of a utility, or an empty string when it has none."
function utilityOwner(id::AbstractString)::String
    id = String(id)
    held = lock(() -> get(UTILITY_OWNER, id, nothing), SESSION_GRAPH_LOCK)
    held !== nothing && return String(held)
    sess = sessionForId(id)
    (sess === nothing || sessionRole(sess) !== :utility) && return ""
    parent = sess.parent
    parent === nothing && return ""
    parent = String(parent)
    sessionRole(parent) === :main ? parent : ""
end

"Connect two utilities under one main session (bidirectional)."
function connectUtilities!(main::AbstractString, a::AbstractString, b::AbstractString)
    main = String(main)
    a = String(a)
    b = String(b)
    a == b && return false
    ownerA = utilityOwner(a)
    ownerB = utilityOwner(b)
    isempty(ownerA) && registerUtility!(a, main)
    isempty(ownerB) && registerUtility!(b, main)
    ownerA = utilityOwner(a)
    ownerB = utilityOwner(b)
    (ownerA == main && ownerB == main) || return false
    lock(SESSION_GRAPH_LOCK) do
        push!(UTILITY_EDGES, minmax(a, b))
    end
    return true
end

"Utilities connected directly to `id`."
function utilityNeighbors(id::AbstractString)::Vector{String}
    id = String(id)
    return lock(SESSION_GRAPH_LOCK) do
        out = String[]
        for (a, b) in UTILITY_EDGES
            a == id && push!(out, b)
            b == id && push!(out, a)
        end
        return out
    end
end

"Announce an extra capability for a utility session."
function announceCapability!(id::AbstractString, capability::Symbol)
    id = String(id)
    sessionRole(id) === :utility || return false
    lock(SESSION_GRAPH_LOCK) do
        push!(get!(Set{Symbol}, UTILITY_CAPABILITIES, id), capability)
    end
    return true
end

"Capabilities declared by the session layer plus any announced extras."
function capabilitiesOf(id::AbstractString)::Set{Symbol}
    id = String(id)
    sess = sessionForId(id)
    out = Set{Symbol}()
    descriptor = sess === nothing ? nothing :
        (try FlootyAbstract.session_layer_for_session!(sess) catch; nothing end)
    descriptor === nothing || union!(out, descriptor.capabilities)
    lock(SESSION_GRAPH_LOCK) do
        union!(out, get(UTILITY_CAPABILITIES, id, Set{Symbol}()))
    end
    return out
end

"Subscribe a utility to another utility's event stream."
function subscribeUtilityEvent!(id::AbstractString, event::AbstractString,
                                handler::Function)
    id = String(id)
    sessionRole(id) === :utility || return false
    lock(SESSION_GRAPH_LOCK) do
        push!(get!(Vector{Function}, UTILITY_SUBSCRIPTIONS, (id, String(event))), handler)
    end
    return true
end

"Emit an event to the subscribers of `(id, event)`."
function publishUtilityEvent!(id::AbstractString, event::AbstractString, payload = nothing)
    handlers = lock(SESSION_GRAPH_LOCK) do
        copy(get(UTILITY_SUBSCRIPTIONS, (String(id), String(event)), Function[]))
    end
    for handler in handlers
        try
            Base.invokelatest(handler, payload)
        catch err
            @debug "sessionGraph: subscriber failed" exception = err
        end
    end
    return length(handlers)
end

"""
Invoke a utility command on another utility. Both must share an owner (or be
directly connected); the call goes through the session-layer command contract.
"""
function invokeUtility!(caller::AbstractString, callee::AbstractString,
                        command::Symbol; payload::Dict{String,Any} = Dict{String,Any}())
    caller = String(caller)
    callee = String(callee)
    caller == callee && return false
    owner = utilityOwner(callee)
    isempty(owner) && return false
    connected = caller in utilityNeighbors(callee)
    sameOwner = !isempty(utilityOwner(caller)) && utilityOwner(caller) == owner
    (connected || sameOwner) || return false
    target = sessionForId(callee)
    target === nothing && return false
    return FlootyAbstract.session_command!(target, command; payload = payload)
end

"Main-session children of `id`."
function mainChildren(id::AbstractString)::Vector{String}
    id = String(id)
    sess = sessionForId(id)
    sess === nothing && return String[]
    return String[cid for cid in sess.children if sessionRole(cid) === :main]
end

"Utility sessions owned by `id`."
function utilityChildren(id::AbstractString)::Vector{String}
    id = String(id)
    sess = sessionForId(id)
    sess === nothing && return String[]
    return String[cid for cid in sess.children if sessionRole(cid) === :utility]
end

function registerSessionGraphMeta!()
    FlootyAbstract.register_session_layer_meta!(:terminal; role = :main,
        providers = [:local, :ssh])
    FlootyAbstract.register_session_layer_meta!(:pdf; role = :main,
        providers = [:local])
    FlootyAbstract.register_session_layer_meta!(:typst; role = :main,
        providers = [:local])
    FlootyAbstract.register_session_layer_meta!(:chat; role = :utility)
    FlootyAbstract.register_session_layer_meta!(:browser; role = :utility)
    FlootyAbstract.register_session_layer_meta!(:filetree; role = :utility)
    return nothing
end