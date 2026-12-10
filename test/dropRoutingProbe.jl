# dropRoutingProbe.jl — dropped paths route to the right handler.
#
# Covers the backend half of the drop router: a folder is added as a folder, a
# file adds its parent and reports the selected path, and a PDF path opens a PDF
# session. The page-level routeDrop is exercised manually with FlootyComputerUse.
import Flooty
import FlootyPDF

failures = String[]
function check(name::String, ok::Bool, detail = "")
    println(ok ? "PASS  " : "FAIL  ", name, isempty(detail) ? "" : "  [" * detail * "]")
    ok || push!(failures, name)
    return ok
end

dir = mktempdir()
file = joinpath(dir, "drop.pdf")
write(file, "%PDF-1.4\n% drop probe\n")

folder = Flooty.workspaceUIAddPath("", dir)
check("folder add succeeds", folder.success === true, string(folder))
check("folder add reports folder", folder.kind === "folder", string(folder.kind))

fileResult = Flooty.workspaceUIAddPath("", file)
check("file add succeeds", fileResult.success === true, string(fileResult))
check("file add reports file", fileResult.kind === "file", string(fileResult.kind))
check("file add selects the file", fileResult.selected == file, string(get(fileResult, :selected, "")))

pdf = Flooty.pdfLoadPathHandler("", file)
check("pdf load succeeds", pdf.success === true, string(pdf))
check("pdf load returns a session", startswith(String(get(pdf, :session_id, "")), "pdf-"),
      string(get(pdf, :session_id, "")))

try
    FlootyPDF.close_pdf!(FlootyPDF.pdf_session(String(pdf.session_id)))
catch
end

if isempty(failures)
    println("DROP_ROUTING_PROBE_OK")
else
    println("FAILED CHECKS: ", join(failures, ", "))
    exit(1)
end