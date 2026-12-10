# workspaceSessionProbe.jl — workspace utility ownership.
import Flooty

failures = String[]
function check(name, ok, detail = "")
    println(ok ? "PASS  " : "FAIL  ", name, isempty(detail) ? "" : "  [" * detail * "]")
    ok || push!(failures, name)
end

ENV["FLOOTY_MAIN_SESSIONS"] = "1"
main = Flooty.TerminalSession(id = "ws-main")
Flooty.registerSession!(main)
ws = Flooty.ensureWorkspaceSession!(main)
check("workspace is utility", Flooty.sessionRole(ws) === :utility, string(Flooty.sessionRole(ws)))
check("workspace parent main", ws.parent == "ws-main", string(ws.parent))
check("workspace owner", Flooty.utilityOwner(ws.id) == "ws-main", Flooty.utilityOwner(ws.id))
check("workspace tracked", ws.id in Flooty.utilityIds("ws-main"), string(Flooty.utilityIds("ws-main")))
check("workspace sidecar keyed", Flooty.workspaceFor(ws).name == "ws-main",
      string(Flooty.workspaceFor(ws).name))
again = Flooty.ensureWorkspaceSession!(main)
check("workspace idempotent", again.id == ws.id, string(again.id))

autoMain = Flooty.TerminalSession(id = "ws-auto")
Flooty.registerSession!(autoMain)
autoWs = [id for id in Flooty.utilityIds("ws-auto") if Flooty.sessionForId(id) isa Flooty.WorkspaceSession]
check("main auto-gets workspace utility", length(autoWs) == 1, string(autoWs))

if isempty(failures)
    println("WORKSPACE_SESSION_PROBE_OK")
else
    println("FAILED CHECKS: ", join(failures, ", "))
    exit(1)
end