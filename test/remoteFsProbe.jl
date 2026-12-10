# remoteFsProbe.jl — thin remote FS agent + JSON client.
import Flooty
import HTTP

failures = String[]
function check(name::String, ok::Bool, detail = "")
    println(ok ? "PASS  " : "FAIL  ", name, isempty(detail) ? "" : "  [" * detail * "]")
    ok || push!(failures, name)
end

root = mktempdir()
write(joinpath(root, "a.txt"), "hello remote")
mkpath(joinpath(root, "src"))
write(joinpath(root, "src", "b.txt"), "nested")

server, port = Flooty.run_remote_fs_agent("127.0.0.1", 0; root = root)
fs = Flooty.connectRemoteFileSystem("127.0.0.1", port)
check("ping", Flooty.remoteFsPing(fs)["result"] == "pong")

list = Flooty.remoteFsList(fs, root)
check("list ok", list["ok"] === true, string(list))
tree = list["result"]
check("list has src", any(c["name"] == "src" for c in tree["children"]), string(tree))
check("list has file", any(c["name"] == "a.txt" for c in tree["children"]), string(tree))
check("list is first depth", !any(c["name"] == "b.txt" for c in tree["children"]), string(tree))
deep = Flooty.remoteFsList(fs, root; max_depth = 3)
check("deep list expands", any(c["name"] == "b.txt" for c in deep["result"]["children"][1]["children"]),
      string(deep["result"]))

ok, content = Flooty.remoteFsRead(fs, joinpath(root, "a.txt"))
check("read", ok && content == Vector{UInt8}(codeunits("hello remote")), string(content))

ok, info = Flooty.remoteFsWrite(fs, joinpath(root, "new.txt"), "written")
check("write", ok && info["size"] == 7, string(info))
ok, content = Flooty.remoteFsRead(fs, joinpath(root, "new.txt"))
check("read back", ok && content == Vector{UInt8}(codeunits("written")), string(content))

events = Any[]
id = Flooty.remoteFsWatch(fs, root, ev -> push!(events, ev); max_depth = 3)
sleep(1.0)
write(joinpath(root, "a.txt"), "changed")
deadline = time() + 3
while isempty(events) && time() < deadline
    sleep(0.1)
end
check("watch event", !isempty(events) && events[1]["kind"] in ("modified", "changed"), string(events))

provider = Flooty.RemoteSSHWorkspaceProvider("agent", "/remote")
provider.port = port
oldRemote = get(ENV, "FLOOTY_REMOTE", nothing)
ENV["FLOOTY_REMOTE"] = "1"
ok, entries = Flooty.remoteWorkspaceList(provider, root)
check("provider list", ok && length(entries) >= 2, string(entries))
check("provider list is first depth", !any(e.path == joinpath(root, "src", "b.txt") for e in entries),
      string(entries))
ok, content = Flooty.remoteWorkspaceRead(provider, root, joinpath(root, "new.txt"))
check("provider read", ok && content == "written", string(content))
ok, rel = Flooty.remoteWorkspaceWrite(provider, root, joinpath(root, "provider.txt"), "provider")
check("provider write", ok && rel == "provider.txt", string(rel))
if oldRemote === nothing; delete!(ENV, "FLOOTY_REMOTE"); else; ENV["FLOOTY_REMOTE"] = oldRemote; end

Flooty.closeRemoteFileSystem(fs)
try; HTTP.WebSockets.forceclose(server); catch; end

if isempty(failures)
    println("REMOTE_FS_PROBE_OK")
else
    println("FAILED CHECKS: ", join(failures, ", "))
    exit(1)
end