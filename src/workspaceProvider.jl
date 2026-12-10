# workspaceProvider.jl — local vs remote workspace backing.
#
# A workspace folder is local by default. Remote SSH folders will use a
# RemoteSSHWorkspaceProvider once the remote agent is enabled; until then the
# existing pending-marker behavior in workspace.jl stays authoritative.

abstract type WorkspaceProvider end

struct LocalWorkspaceProvider <: WorkspaceProvider end

mutable struct RemoteSSHWorkspaceProvider <: WorkspaceProvider
    remote::String
    root::String
    port::Int
    connected::Bool
end

RemoteSSHWorkspaceProvider(remote::AbstractString, root::AbstractString; port::Integer = 0) =
    RemoteSSHWorkspaceProvider(String(remote), String(root), Int(port), false)

providerKind(::LocalWorkspaceProvider) = :local
providerKind(::RemoteSSHWorkspaceProvider) = :ssh

providerLabel(::LocalWorkspaceProvider) = "local"
providerLabel(p::RemoteSSHWorkspaceProvider) = "ssh:" * p.remote

const FOLDER_PROVIDERS = Dict{String,WorkspaceProvider}()
const WORKSPACE_PROVIDER_LOCK = ReentrantLock()

registerWorkspaceProvider!(folder_id::AbstractString, provider::WorkspaceProvider) =
    lock(WORKSPACE_PROVIDER_LOCK) do
        FOLDER_PROVIDERS[String(folder_id)] = provider
    end

registerWorkspaceProvider!(folder_id::UUID, provider::WorkspaceProvider) =
    registerWorkspaceProvider!(string(folder_id), provider)

workspaceProviderFor(folder_id::AbstractString)::WorkspaceProvider =
    lock(WORKSPACE_PROVIDER_LOCK) do
        get(FOLDER_PROVIDERS, String(folder_id), LocalWorkspaceProvider())
    end

workspaceProviderFor(folder::FlootyWorkspaces.WorkspaceFolder)::WorkspaceProvider =
    workspaceProviderFor(string(folder.id))

clearWorkspaceProvider!(folder_id::AbstractString) =
    lock(WORKSPACE_PROVIDER_LOCK) do
        delete!(FOLDER_PROVIDERS, String(folder_id))
    end

clearWorkspaceProvider!(folder_id::UUID) = clearWorkspaceProvider!(string(folder_id))

remoteWorkspaceEnabled() =
    lowercase(strip(get(ENV, "FLOOTY_REMOTE", "1"))) in ("1", "true", "yes", "on")

"""
Check a remote provider with a bounded non-interactive SSH command. Does not
start an agent or tunnel; that is the next phase. Returns false when remote
workspaces are disabled.
"""
function remoteWorkspacePing!(provider::RemoteSSHWorkspaceProvider)::Bool
    remoteWorkspaceEnabled() || return false
    ok = try
        run(`ssh -o BatchMode=yes -o ConnectTimeout=6 -o StrictHostKeyChecking=accept-new $(provider.remote) true`)
        true
    catch err
        @debug "remote workspace ping failed" remote = provider.remote exception = err
        false
    end
    if ok != provider.connected
        provider.connected = ok
    end
    return ok
end

remoteWorkspaceDescribe(provider::RemoteSSHWorkspaceProvider) =
    (remote = provider.remote, root = provider.root, port = provider.port,
     connected = provider.connected)