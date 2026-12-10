# mainSessionProbe.jl — synthetic root, roles and per-main context.
import Flooty

failures = String[]
function check(name, ok, detail = "")
    println(ok ? "PASS  " : "FAIL  ", name, isempty(detail) ? "" : "  [" * detail * "]")
    ok || push!(failures, name)
end

ENV["FLOOTY_MAIN_SESSIONS"] = "1"
root = Flooty.ensureRootOrchestrator!()
check("root orchestrator", root.id == "root")
chat = Flooty.ensureRootChatSession!()
check("root chat is utility", Flooty.sessionRole(chat) === :utility)
check("root owns chat", chat.id in root.utility_ids, string(root.utility_ids))
check("root context exists", Flooty.mainContext("root") !== nothing)
Flooty.selectAgentModel("root/model", chat.id)
check("root driver follows root", occursin("root/model", Flooty.agentModelState(chat.id).current),
      Flooty.agentModelState(chat.id).current)
check("root context updated", occursin("root/model", Flooty.mainContext("root").agent_config.actorModel),
      Flooty.mainContext("root").agent_config.actorModel)

term = Flooty.TerminalSession(id = "main-1")
Flooty.registerSession!(term)
check("terminal is main", Flooty.sessionRole(term) === :main)
check("root sees main", "main-1" in root.main_ids, string(root.main_ids))
ctx = Flooty.mainContext("main-1")
check("main context exists", ctx !== nothing)
check("main context id", ctx !== nothing && ctx.id == "main-1")
check("main context kind", ctx !== nothing && ctx.context_kind === :conversation, string(ctx !== nothing ? ctx.context_kind : :none))
check("main child ids", "main-1" in Flooty.mainChildIds("root"))

childChat = Flooty.ChatSession(parent = "main-1")
Flooty.registerSession!(childChat)
check("child chat is utility", Flooty.sessionRole(childChat) === :utility)
check("utility owner", Flooty.utilityOwner(childChat.id) == "main-1", Flooty.utilityOwner(childChat.id))
ctx = Flooty.mainContext("main-1")
check("utility tracked in context", childChat.id in ctx.utility_ids, string(ctx.utility_ids))
check("utility neighbors context", Flooty.utilityIds("main-1") == ctx.utility_ids)

Flooty.selectAgentModel("test/model", childChat.id)
check("chat driver follows main", occursin("test/model", Flooty.agentModelState(childChat.id).current),
      Flooty.agentModelState(childChat.id).current)
check("main driver context updated", occursin("test/model", Flooty.mainContext("main-1").agent_config.actorModel),
      Flooty.mainContext("main-1").agent_config.actorModel)
Flooty.selectMonitorModel("test/monitor", childChat.id)
check("main monitor context updated", occursin("test/monitor", Flooty.mainContext("main-1").agent_config.monitorModel),
      Flooty.mainContext("main-1").agent_config.monitorModel)
Flooty.selectDecisionModel("test/decision", childChat.id)
check("main decision context updated", occursin("test/decision", Flooty.mainContext("main-1").agent_config.decisionModel),
      Flooty.mainContext("main-1").agent_config.decisionModel)

Flooty.addChildSummary!("root", "child summary")
check("root summary stored", "child summary" in Flooty.childSummaries("root"))

parent = Flooty.TerminalSession(id = "main-parent")
Flooty.registerSession!(parent)
child = Flooty.TerminalSession(id = "main-child", parent = "main-parent")
Flooty.registerSession!(child)
Flooty.CONTEXT_SUMMARY_FN[] = _ -> "stub summary"
check("capture child context", Flooty.captureAndCloseMainContext!(child) === true)
sleep(0.2)
check("parent summary stored", any(occursin("stub summary", s) for s in Flooty.childSummaries("main-parent")),
      string(Flooty.childSummaries("main-parent")))
check("child context gone", Flooty.mainContext("main-child") === nothing)

check("close main context", Flooty.closeMainContext!("main-1") === true)
check("context gone", Flooty.mainContext("main-1") === nothing)

if isempty(failures)
    println("MAIN_SESSION_PROBE_OK")
else
    println("FAILED CHECKS: ", join(failures, ", "))
    exit(1)
end
