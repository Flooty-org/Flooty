# workspaceProviderProbe.jl — provider metadata and remote gating.
import Flooty

failures = String[]
function check(name::String, ok::Bool, detail = "")
    println(ok ? "PASS  " : "FAIL  ", name, isempty(detail) ? "" : "  [" * detail * "]")
    ok || push!(failures, name)
end

localProvider = Flooty.workspaceProviderFor("missing-folder")
check("missing folder is local", localProvider isa Flooty.LocalWorkspaceProvider, string(typeof(localProvider)))
check("local kind", Flooty.providerKind(localProvider) === :local)

remote = Flooty.RemoteSSHWorkspaceProvider("user@host", "/home/user")
Flooty.registerWorkspaceProvider!("folder-1", remote)
held = Flooty.workspaceProviderFor("folder-1")
check("remote provider registered", held === remote)
check("remote kind", Flooty.providerKind(held) === :ssh, string(Flooty.providerKind(held)))
check("remote label", occursin("user@host", Flooty.providerLabel(held)))

old = get(ENV, "FLOOTY_REMOTE", nothing)
ENV["FLOOTY_REMOTE"] = "1"
check("remote enabled", Flooty.remoteWorkspaceEnabled())
ENV["FLOOTY_REMOTE"] = "0"
check("remote disabled", !Flooty.remoteWorkspaceEnabled())
if old === nothing; delete!(ENV, "FLOOTY_REMOTE"); else; ENV["FLOOTY_REMOTE"] = old; end

Flooty.clearWorkspaceProvider!("folder-1")
check("provider cleared", Flooty.workspaceProviderFor("folder-1") isa Flooty.LocalWorkspaceProvider)

if isempty(failures)
    println("WORKSPACE_PROVIDER_PROBE_OK")
else
    println("FAILED CHECKS: ", join(failures, ", "))
    exit(1)
end
