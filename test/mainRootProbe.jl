# mainRootProbe.jl — main-session root registration.
import Flooty

failures = String[]
function check(name, ok, detail = "")
    println(ok ? "PASS  " : "FAIL  ", name, isempty(detail) ? "" : "  [" * detail * "]")
    ok || push!(failures, name)
end

ENV["FLOOTY_MAIN_SESSIONS"] = "1"
root = Flooty.ensureRootOrchestrator!()
chat = Flooty.ensureRootChatSession!()
check("root chat is utility", Flooty.sessionRole(chat) === :utility)
check("root owns chat", chat.id in root.utility_ids, string(root.utility_ids))
check("root context exists", Flooty.mainContext("root") !== nothing)

term = Flooty.TerminalSession(id = "root-term")
Flooty.registerSession!(term)
check("terminal is main", Flooty.sessionRole(term) === :main)
check("terminal is a root main", "root-term" in root.main_ids, string(root.main_ids))
check("terminal context exists", Flooty.mainContext("root-term") !== nothing)
check("root main children", "root-term" in Flooty.mainChildIds("root"))

a = Flooty.TerminalSession(id = "main-a")
b = Flooty.TerminalSession(id = "main-b")
Flooty.registerSession!(a)
Flooty.registerSession!(b)
ca = Flooty.ChatSession(parent = "main-a")
cb = Flooty.ChatSession(parent = "main-b")
Flooty.registerSession!(ca)
Flooty.registerSession!(cb)
check("cross-main root invoke", Flooty.rootInvoke!(ca.id, cb.id, :open) === true)

if isempty(failures)
    println("MAIN_ROOT_PROBE_OK")
else
    println("FAILED CHECKS: ", join(failures, ", "))
    exit(1)
end