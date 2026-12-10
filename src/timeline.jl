# timeline.jl — branch-aware projections over the append-only journal.
#
# A session is a projection of events; a branch is a named sub-stream rooted at
# an event. The root branch is "root". Context is assembled from the branch path
# plus a query filter; retrieval/ranking comes later, but the storage contract is
# the same.

const TIMELINE_ROOT = "root"

function _timelineJournal()
    j = journalStore()
    j === nothing && throw(ArgumentError("journaling is off; enableJournalPersistence! first"))
    return j
end

"Branch ids seen for a session, in first-seen order (root first when present)."
function timelineBranchIds(uid::AbstractString)::Vector{String}
    j = _timelineJournal()
    out = String[]
    seen = Set{String}()
    for ev in FlootyPersistence.journal_events(j; session_uid = String(uid))
        b = isempty(ev.branch_id) ? TIMELINE_ROOT : ev.branch_id
        b in seen && continue
        push!(seen, b)
        push!(out, b)
    end
    return out
end

"Events on one branch, in journal order."
function timelineEvents(uid::AbstractString, branch_id::AbstractString;
                        limit::Integer = 0)::Vector{FlootyPersistence.JournalEvent}
    j = _timelineJournal()
    return FlootyPersistence.journal_events(j; session_uid = String(uid),
        branch_id = isempty(String(branch_id)) ? TIMELINE_ROOT : String(branch_id),
        limit = Int(limit))
end

"""
Create a task branch rooted at `parent_event_id` and return its branch id.
The branch id defaults to the task id; both are recorded on the event.
"""
function createTimelineBranch!(uid::AbstractString, parent_event_id::Integer;
                               task_id::AbstractString = string(uuid4()),
                               branch_id::AbstractString = "")::String
    j = _timelineJournal()
    branch = isempty(String(branch_id)) ? String(task_id) : String(branch_id)
    payload = JSON.json(Dict("parent_event_id" => Int64(parent_event_id),
                             "task_id" => String(task_id)))
    FlootyPersistence.append_event!(j; kind = "branch_created",
        session_uid = String(uid), branch_id = branch,
        parent_event_id = Int64(parent_event_id), task_id = String(task_id),
        payload = payload)
    return branch
end

"Record a branch outcome (pass/fail/abandoned/...) as a timeline event."
function timelineOutcome!(uid::AbstractString, branch_id::AbstractString,
                          outcome::AbstractString; task_id::AbstractString = "",
                          parent_event_id::Union{Nothing,Integer} = nothing)
    j = _timelineJournal()
    return FlootyPersistence.append_event!(j; kind = "branch_outcome",
        session_uid = String(uid), branch_id = String(branch_id),
        parent_event_id = parent_event_id, task_id = String(task_id),
        outcome = String(outcome))
end

"One branch event as a plain projection row."
timelineEventRow(ev::FlootyPersistence.JournalEvent) = (
    id = ev.id, at = ev.ts_wall, kind = ev.kind, role = ev.role,
    content = ev.content, thinking = ev.thinking,
    tool_name = ev.tool_name, tool_call_id = ev.tool_call_id, ok = ev.ok,
    branch_id = ev.branch_id, parent_event_id = ev.parent_event_id,
    task_id = ev.task_id, outcome = ev.outcome)

"Timeline projection: branch events as plain rows."
timelineProjection(uid::AbstractString, branch_id::AbstractString;
                   limit::Integer = 0)::Vector{NamedTuple} =
    NamedTuple[timelineEventRow(ev) for ev in timelineEvents(uid, branch_id; limit = limit)]

"""
A simple branch context string: events whose text matches `query`, then the
latest tail. This is the seed contract for the model; ranking/RAG replaces the
substring filter later without changing the branch/projection layer.
"""
function timelineContext(uid::AbstractString, branch_id::AbstractString;
                         query::AbstractString = "", limit::Integer = 50)::String
    parts = String[]
    if isempty(strip(String(query)))
        evs = timelineEvents(uid, branch_id)
        picked = evs[end-min(length(evs), Int(limit))+1:end]
        for ev in picked
            text = something(ev.content, "")
            isempty(strip(text)) && continue
            push!(parts, "[" * ev.branch_id * " " * ev.kind * "] " * text)
        end
        return join(parts, "\n")
    end
    rows = timelineSearch(uid, query; branch_id = branch_id, limit = limit)
    for row in rows
        text = something(row.content, "")
        isempty(strip(text)) && continue
        push!(parts, "[" * row.branch_id * " " * row.kind * "] " * text)
    end
    return join(parts, "\n")
end

# ---- branch path and ranked context ------------------------------------------

"One branch's branch_created event, or nothing."
function _branchCreatedEvent(uid::AbstractString, branch_id::AbstractString)
    for ev in timelineEvents(uid, branch_id; limit = 1)
        ev.kind == "branch_created" && return ev
    end
    return nothing
end

"""
The branch path from `branch_id` back to the root, nearest first. Each row is
`(branch_id, task_id, parent_event_id)`; the root branch has no parent.
"""
function timelineBranchPath(uid::AbstractString, branch_id::AbstractString)::Vector{NamedTuple}
    branch = isempty(String(branch_id)) ? TIMELINE_ROOT : String(branch_id)
    out = NamedTuple[]
    seen = Set{String}()
    while !isempty(branch) && !(branch in seen)
        push!(seen, branch)
        ev = _branchCreatedEvent(uid, branch)
        if ev === nothing
            push!(out, (branch_id = branch, task_id = "", parent_event_id = nothing))
            break
        end
        push!(out, (branch_id = branch, task_id = ev.task_id,
                    parent_event_id = ev.parent_event_id))
        parent = ev.parent_event_id
        parent === nothing && break
        parentBranch = nothing
        for candidate in FlootyPersistence.journal_events(_timelineJournal(); session_uid = String(uid))
            candidate.id == parent || continue
            parentBranch = candidate.branch_id
            break
        end
        parentBranch === nothing && break
        branch = parentBranch
    end
    return out
end

"Events on the branch and its ancestor branches, nearest branch first."
function _timelineBranchPathEvents(uid::AbstractString, branch_id::AbstractString)
    branches = [row.branch_id for row in timelineBranchPath(uid, branch_id)]
    out = FlootyPersistence.JournalEvent[]
    for b in branches
        append!(out, timelineEvents(uid, b))
    end
    return out
end

function _timelineTokens(query::AbstractString)::Vector{String}
    [lowercase(t) for t in split(String(query)) if length(t) >= 2]
end

function _timelineScoreText(ev::FlootyPersistence.JournalEvent, tokens::Vector{String})::Int
    text = lowercase(something(ev.content, "") * " " * something(ev.thinking, "") * " " *
                     something(ev.tool_name, ""))
    score = 0
    for token in tokens
        start = firstindex(text)
        while start <= lastindex(text)
            idx = findnext(token, text, start)
            idx === nothing && break
            score += 1
            start = nextind(text, last(idx))
        end
    end
    return score
end

"One ranked search row for the timeline."
timelineSearchRow(ev::FlootyPersistence.JournalEvent, score::Int) = merge(
    timelineEventRow(ev), (; score = score))

"""
Search a branch (or the whole session when `branch_id` is empty) by query.
Ranking is term frequency over content/thinking/tool name, then newest id.
This is the retrieval seed; embeddings replace the scorer later.
"""
function timelineSearch(uid::AbstractString, query::AbstractString;
                        branch_id::AbstractString = "", limit::Integer = 20)::Vector{NamedTuple}
    tokens = _timelineTokens(query)
    isempty(tokens) && return NamedTuple[]
    evs = isempty(String(branch_id)) ?
        FlootyPersistence.journal_events(_timelineJournal(); session_uid = String(uid)) :
        _timelineBranchPathEvents(uid, branch_id)
    scored = NamedTuple[]
    for ev in evs
        score = _timelineScoreText(ev, tokens)
        score > 0 || continue
        push!(scored, timelineSearchRow(ev, score))
    end
    sort!(scored; by = row -> (row.score, row.id), rev = true)
    return scored[1:min(length(scored), Int(limit))]
end
