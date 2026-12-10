# workspaceViewProbe.jl — PDF recents workspace view.
import Flooty

failures = String[]
function check(name, ok, detail = "")
    println(ok ? "PASS  " : "FAIL  ", name, isempty(detail) ? "" : "  [" * detail * "]")
    ok || push!(failures, name)
end

dir = mktempdir()
pdf = joinpath(dir, "sample.pdf")
write(pdf, "%PDF-1.4\n% sample\n1 0 obj<</Type/Catalog>>endobj\ntrailer<</Root 1 0 R>>\n%%EOF\n")

sess = Flooty.launchPdfSession!(""; path = pdf, name = "PDF")
state = Flooty.workspaceUIStateView(sess.id)
check("pdf workspace kind", get(state, :kind, "") == "pdf-recents", string(get(state, :kind, "")))
check("pdf workspace has recents folder", any(get(f, :name, "") == "Recent PDFs" for f in state.folders),
      string(state.folders))

matches = filter(f -> get(f, :name, "") == "Recent PDFs", state.folders)
folder = isempty(matches) ? nothing : first(matches)
check("recents folder found", folder !== nothing)
if folder !== nothing
    files = Flooty.workspaceFilesUIView(sess.id, string(folder.id))
    names = isempty(files.tree) ? String[] : [String(c.name) for c in files.tree[1].children]
    check("recent pdf listed", "sample.pdf" in names, string(names))
    check("pdf view kind", get(files, :kind, "") == "pdf-recents", string(get(files, :kind, "")))
end

if isempty(failures)
    println("WORKSPACE_VIEW_PROBE_OK")
else
    println("FAILED CHECKS: ", join(failures, ", "))
    exit(1)
end
