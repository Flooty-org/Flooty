# timelineProbe.jl — branch/outcome projections over the journal.
#
# Headless. Uses a temporary journal; no UI.
import Flooty
import FlootyPersistence

failures = String[]
function check(name::String, ok::Bool, detail = "")
    println(ok ? "PASS  " : "FAIL  ", name, isempty(detail) ? "" : "  [" * detail * "]")
    ok || push!(failures, name)
    return ok
end

dir = mktempdir()
Flooty.enableJournalPersistence!(dir)
j = Flooty.journalStore()
uid = "timeline-test"

root = FlootyPersistence.append_event!(j; kind = "user_instruction",
    session_uid = uid, content = "root task", branch_id = "root")
branch = Flooty.createTimelineBranch!(uid, root; task_id = "task-1")
FlootyPersistence.append_event!(j; kind = "assistant_text", session_uid = uid,
    branch_id = branch, parent_event_id = root, task_id = "task-1",
    content = "branch work")
FlootyPersistence.append_event!(j; kind = "tool_result", session_uid = uid,
    branch_id = branch, parent_event_id = root, task_id = "task-1",
    content = "needle result")
Flooty.timelineOutcome!(uid, branch, "pass"; task_id = "task-1")

branches = Flooty.timelineBranchIds(uid)
check("root branch exists", "root" in branches, string(branches))
check("task branch exists", branch in branches, string(branches))

events = Flooty.timelineEvents(uid, branch)
check("branch events recorded", length(events) == 4, string(length(events)))
check("branch id matches", all(ev.branch_id == branch for ev in events),
      string(unique(ev.branch_id for ev in events)))
check("parent link recorded", events[2].parent_event_id == root,
      string(events[2].parent_event_id))

projection = Flooty.timelineProjection(uid, branch)
check("projection has rows", length(projection) == 4, string(length(projection)))
check("outcome recorded", any(row.kind == "branch_outcome" && row.outcome == "pass"
                              for row in projection))

path = Flooty.timelineBranchPath(uid, branch)
check("branch path nearest first", length(path) == 2 && path[1].branch_id == branch &&
      path[2].branch_id == "root", string(path))

search = Flooty.timelineSearch(uid, "needle"; branch_id = branch)
check("timeline search finds branch event", length(search) == 1 && search[1].branch_id == branch,
      string(search))

ctx = Flooty.timelineContext(uid, branch; query = "needle")
check("context filters by query", occursin("needle result", ctx), ctx)

rootConv = Flooty.journalConversation(uid)
check("root conversation excludes branch events", length(rootConv.messages) == 1,
      string(length(rootConv.messages)))

Flooty.disableJournalPersistence!()

if isempty(failures)
    println("TIMELINE_PROBE_OK")
else
    println("FAILED CHECKS: ", join(failures, ", "))
    exit(1)
end