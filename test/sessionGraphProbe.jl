# sessionGraphProbe.jl — roles, utility ownership and capability edges.
#
# Headless: no UI. The roles come from the session-layer metadata; the graph
# functions are exercised with two registered chat utilities under a synthetic
# main session.
import Flooty
import FlootyPDF

failures = String[]
function check(name::String, ok::Bool, detail = "")
    println(ok ? "PASS  " : "FAIL  ", name, isempty(detail) ? "" : "  [" * detail * "]")
    ok || push!(failures, name)
    return ok
end

term = Flooty.TerminalSession(id = "term-1")
pdf = FlootyPDF.open_pdf("")
typst = Flooty.TypstSession(id = "typst-1")
browser = Flooty.BrowserSession()
filetree = Flooty.FileTreeSession()

check("terminal is main", Flooty.sessionRole(term) === :main, string(Flooty.sessionRole(term)))
check("pdf is main", Flooty.sessionRole(pdf) === :main, string(Flooty.sessionRole(pdf)))
check("typst is main", Flooty.sessionRole(typst) === :main, string(Flooty.sessionRole(typst)))
check("browser is utility", Flooty.sessionRole(browser) === :utility, string(Flooty.sessionRole(browser)))
check("file tree is utility", Flooty.sessionRole(filetree) === :utility, string(Flooty.sessionRole(filetree)))
check("terminal context is conversation", Flooty.sessionContextKind(term) === :conversation,
      string(Flooty.sessionContextKind(term)))
check("terminal providers include ssh", :ssh in Flooty.sessionProviders(term),
      string(Flooty.sessionProviders(term)))

a = Flooty.ChatSession()
b = Flooty.ChatSession()
Flooty.registerSession!(a)
Flooty.registerSession!(b)
Flooty.registerUtility!(a.id, "main-1")
Flooty.registerUtility!(b.id, "main-1")

check("utility owner resolves", Flooty.utilityOwner(a.id) == "main-1", Flooty.utilityOwner(a.id))
check("connect utilities", Flooty.connectUtilities!("main-1", a.id, b.id) === true)
check("neighbors are bidirectional", b.id in Flooty.utilityNeighbors(a.id),
      string(Flooty.utilityNeighbors(a.id)))
check("announce capability", Flooty.announceCapability!(a.id, Symbol("chat.turn")) === true)
check("capability set includes announcement",
      Symbol("chat.turn") in Flooty.capabilitiesOf(a.id),
      string(Flooty.capabilitiesOf(a.id)))

seen = Ref(0)
check("subscribe event", Flooty.subscribeUtilityEvent!(a.id, "ping", _ -> (seen[] += 1)) === true)
check("publish event", Flooty.publishUtilityEvent!(a.id, "ping", 1) == 1 && seen[] == 1)
check("invoke connected utility", Flooty.invokeUtility!(a.id, b.id, :open) === true)
check("invoke unconnected utility rejected",
      Flooty.invokeUtility!(a.id, "missing", :open) === false)

if isempty(failures)
    println("SESSION_GRAPH_PROBE_OK")
else
    println("FAILED CHECKS: ", join(failures, ", "))
    exit(1)
end