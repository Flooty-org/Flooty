# remoteWorkspaceProbe.jl — direct-SSH fallback with a fake ssh on PATH.
import Flooty

failures = String[]
function check(name::String, ok::Bool, detail = "")
    println(ok ? "PASS  " : "FAIL  ", name, isempty(detail) ? "" : "  [" * detail * "]")
    ok || push!(failures, name)
end

dir = mktempdir()
fake = joinpath(dir, "ssh")
write(fake, raw"""#!/bin/sh
case "$*" in
  *"type d"*) printf '/remote\n/remote/src\n' ;;
  *"type f"*) printf '/remote/src/a.jl\n' ;;
  *"wc -c"*) printf '11\n' ;;
  *"head -c"*) printf 'hello world' ;;
  *"mkdir -p"*) exit 0 ;;
  *"cat >"*) cat >/dev/null; exit 0 ;;
  *) exit 0 ;;
esac
""")
chmod(fake, 0o755)
oldPath = ENV["PATH"]
oldRemote = get(ENV, "FLOOTY_REMOTE", nothing)
ENV["PATH"] = dir * ":" * oldPath
ENV["FLOOTY_REMOTE"] = "1"

provider = Flooty.RemoteSSHWorkspaceProvider("fake-host", "/remote")
ok, entries = Flooty.remoteWorkspaceList(provider, "/remote"; maxDepth = 2)
check("remote list ok", ok && length(entries) == 2, string(entries))

tree = Flooty.remoteWorkspaceTree(provider, "/remote"; maxDepth = 2)
check("remote tree has src", length(tree.children) == 1 && tree.children[1].name == "src",
      string(tree.children))
check("remote tree has file", length(tree.children[1].children) == 1 &&
      tree.children[1].children[1].name == "a.jl", string(tree.children))

ok, content = Flooty.remoteWorkspaceRead(provider, "/remote", "/remote/src/a.jl")
check("remote read", ok && content == "hello world", string(content))
ok, bad = Flooty.remoteWorkspaceRead(provider, "/remote", "/etc/passwd")
check("remote read rejects outside root", !ok, string(bad))

ok, rel = Flooty.remoteWorkspaceWrite(provider, "/remote", "/remote/src/b.jl", "data")
check("remote write", ok && rel == "src/b.jl", string(rel))

ENV["PATH"] = oldPath
if oldRemote === nothing; delete!(ENV, "FLOOTY_REMOTE"); else; ENV["FLOOTY_REMOTE"] = oldRemote; end

if isempty(failures)
    println("REMOTE_WORKSPACE_PROBE_OK")
else
    println("FAILED CHECKS: ", join(failures, ", "))
    exit(1)
end
