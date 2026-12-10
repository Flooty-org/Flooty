# workspaceRemoteUiProbe.jl — remote folders in the workspace tree, lazily.
import Flooty
import HTTP

failures = String[]
function check(name, ok, detail = "")
    println(ok ? "PASS  " : "FAIL  ", name, isempty(detail) ? "" : "  [" * detail * "]")
    ok || push!(failures, name)
end

root = mktempdir()
write(joinpath(root, "a.txt"), "hello")
mkpath(joinpath(root, "src"))
write(joinpath(root, "src", "b.txt"), "nested")

server, port = Flooty.run_remote_fs_agent("127.0.0.1", 0; root = root)
provider = Flooty.RemoteSSHWorkspaceProvider("agent", "/remote"; port = port)

chat = Flooty.ensureRootChatSession!()
key = chat.id
ws = Flooty.ensureWorkspace!(key)
Flooty.addWorkspaceFolder!(key, root)
folderId = first(ws.folder_order)
Flooty.registerWorkspaceProvider!(folderId, provider)

oldRemote = get(ENV, "FLOOTY_REMOTE", nothing)
ENV["FLOOTY_REMOTE"] = "1"

res = Flooty.workspaceFilesUIRemote(key, string(folderId))
check("remote tree ok", res.success === true, string(res))
entry = isempty(res.tree) ? nothing : res.tree[1]
check("remote tree marked", entry !== nothing && entry.remote === true, string(entry))
names = entry === nothing ? String[] : [String(c.name) for c in entry.children]
check("remote tree first depth", "a.txt" in names && "src" in names && !("b.txt" in names), string(names))

expanded = Flooty.workspaceFilesUIRemote(key, joinpath(root, "src"))
check("expand path", expanded.success === true && length(expanded.tree) == 1, string(expanded))
childNames = isempty(expanded.tree) ? String[] : [String(c.name) for c in expanded.tree[1].children]
check("expanded children", "b.txt" in childNames, string(childNames))

readResult = Flooty.workspaceReadUIRemote(key, string(folderId), joinpath(root, "a.txt"))
check("remote read", readResult.success === true && readResult.content == "hello", string(readResult))
ok, written = Flooty.workspaceWriteRemote(key, folderId, joinpath(root, "out.txt"), "remote write")
check("remote write", ok === true && written == "out.txt", string(written))
readResult = Flooty.workspaceReadUIRemote(key, string(folderId), joinpath(root, "out.txt"))
check("remote write readback", readResult.success === true && readResult.content == "remote write", string(readResult))

if oldRemote === nothing; delete!(ENV, "FLOOTY_REMOTE"); else; ENV["FLOOTY_REMOTE"] = oldRemote; end
try; HTTP.WebSockets.forceclose(server); catch; end

if isempty(failures)
    println("WORKSPACE_REMOTE_UI_PROBE_OK")
else
    println("FAILED CHECKS: ", join(failures, ", "))
    exit(1)
end
