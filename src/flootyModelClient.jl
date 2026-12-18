# flootyOllamaClient.jl — inference client for the Flooty agent.
#
# Talks an OpenAI-compatible inference endpoint (default: Poolside AI)
# (/v1/chat/completions, non-streaming). Models and endpoint are
# user-configurable via env vars with a remote default:
#   base URL = https://inference.poolside.ai/v1
#   actor    model = configurable via FLOOTY_ACTOR_MODEL
#   monitor  model = configurable via FLOOTY_MONITOR_MODEL
#   api key       = configurable via FLOOTY_API_KEY (falls back to POOLSIDE_API_KEY)
#
# Everything downstream takes an injectable `completeFn(messages)::String`
# so probes run deterministically WITHOUT a live endpoint; these helpers
# are just the default implementation of that seam.
#
using HTTP
using BufferedStreams: BufferedInputStream
using Sockets
import FlootyStreams

# Optional hook for live token throughput (tokens/sec, generated tokens). The
# UI sets it to update the taskbar; the stream client stays UI-agnostic.
const THROUGHPUT_HOOK = Ref{Union{Nothing,Function}}(nothing)
setThroughputHook!(f::Union{Nothing,Function}) = (THROUGHPUT_HOOK[] = f; nothing)
|
"""
Config for remote agent models. Construct via `defaultAgentModelConfig()` so
env overrides (`FLOOTY_INFERENCE_URL`, `FLOOTY_ACTOR_MODEL`,
`FLOOTY_MONITOR_MODEL`, `FLOOTY_DECISION_MODEL`, `FLOOTY_API_KEY` or
`POOLSIDE_API_KEY`) are honored;
fields stay mutable for `configureAgent!`.
"""
Base.@kwdef mutable struct AgentModelConfig
    baseUrl::String = ""
    actorModel::String = ""
    monitorModel::String = ""
    # Prompt-state decision model (separate from the driver and monitor).
    # Empty disables the decision-model fallback; it is never chosen implicitly.
    decisionModel::String = ""
    apiKey::String = ""
    # Which JSON field carries an assistant turn's REASONING on the REQUEST side.
    # Providers disagree (DeepSeek/Poolside/OpenRouter `reasoning_content`,
    # Ollama `thinking`); "" disables it. The response side already reads all
    # three back — see `providerReasoning` — so the request side is the only
    # half that needs configuring.
    reasoningField::String = "reasoning_content"
    # Output budget per completion. Thinking models spend tokens on reasoning
    # BEFORE the JSON action; a small default truncated the action mid-string
    # (ShadowTerm run: five "unparseable" turns in a row, then a 3-strike stop).
    # Laguna S 2.1's theoretical max output is 131072, but the PoolSide API
    # currently enforces max_tokens <= 32768 (free developer tier; documented
    # range is 1–262144). 32768 is the largest value the live endpoint accepts.
    maxOutputTokens::Int = 32768
    # P2P: when true, route completions through FlootyCompute peers instead of
    # talking to a remote endpoint over HTTP.
    p2p::Bool = false
    discoveryTopic::String = "flooty"
    bootstrapPeers::Vector{String} = String[]
    p2pPort::Int = 0
    p2pApiPort::Int = 0
end
const DEFAULT_BASE_URL = ""
const DEFAULT_ACTOR_MODEL = "ollama:beam:cloud"
const DEFAULT_MONITOR_MODEL = ""
const DEFAULT_API_KEY = ""
const DEFAULT_REASONING_FIELD = "reasoning_content"
const DEFAULT_MAX_OUTPUT_TOKENS = 32768

# ---- multi-provider model aggregation ---------------------------------------
# Flooty treats PoolSide as just another named provider (like Chutes) so the
# picker can list models from ALL known endpoints under <optgroup> labels and
# route a chosen model to the right baseUrl/apiKey/reasoningField at selection
# time. SSH Ollama hosts join the same registry when a terminal with
# `kind=:ssh` is created.

"""
    ProviderSpec

Static description of a model provider: its display name (for the picker's
`<optgroup>` label), the API endpoint (`baseUrl`), the key it needs
(`apiKey`), the prefix that IDENTIFIES models belonging to it in the picker
(`prefix` — e.g. `"chutes:"`, `"ssh:user@host:"`; empty for PoolSide whose
model ids already start with `poolside/`), and the JSON field that carries
reasoning on the REQUEST side (`reasoningField`). `kind` and `remote` drive
routing: `:poolside/:chutes/:openrouter/:ollama/:llamacpp` use HTTP; `:ssh`
(SSH Ollama/FlootyHub) and `:sshllama` (plain remote llama.cpp) ride a
dedicated `ssh -L` tunnel on 127.0.0.1 — direct HTTP to the remote is neither
required nor assumed (the remote may bind loopback only or firewall everything
but port 22). The local Ollama native path kicks in for `:11434` endpoints and
for SSH-forwarded Ollama roots.
"""
struct ProviderSpec
    name::String           # display name for the picker group
    baseUrl::String        # API endpoint URL (root or /v1)
    apiKey::String         # bearer token for this provider
    prefix::String         # picker-side prefix that identifies this provider
    defaultModel::String   # provider default if any
    reasoningField::String # request-side reasoning field (e.g. "reasoning_content", "thinking", "")
    contextLength::Int     # default context window for models from this provider
    kind::Symbol         # :poolside, :chutes, :openrouter, :ollama, :ssh
    remote::String         # for SSH: "user@host", empty otherwise
end

"""
    ProviderGroup

A display row in the picker: a provider (or peer) name plus the model names it
offers. The JS builds one `<optgroup>` per group, falling back to flat
`<option>` rendering when the list is empty.
 """
struct ProviderGroup
    name::String
    models::Vector{String}
    status::Dict{String,String}
end

ProviderGroup(name::AbstractString, models::Vector{String}) =
    ProviderGroup(String(name), models, Dict{String,String}())

# Dynamic registry: `Symbol -> ProviderSpec` for the static providers
# (PoolSide, Chutes, local Ollama) and `ssh:remote -> ProviderSpec` for SSH
# hosts discovered at runtime.
const KNOWN_PROVIDERS = Dict{Symbol,ProviderSpec}()
const KNOWN_PROVIDERS_LOCK = ReentrantLock()
const SSH_OLLAMA_PROVIDERS = Dict{String,ProviderSpec}()

# SSH Ollama remotes registered by the session-terminal hook.
const SSH_OLLAMA_REMOTES = Set{String}()
const SSH_REMOTES_LOCK = ReentrantLock()

# SSH FlootyHub remotes (FlootyHub running on an SSH target).
const SSH_HUB_PROVIDERS = Dict{String,ProviderSpec}()
const SSH_HUB_REMOTES = Set{String}()
const SSH_HUB_MODELS_CACHE = Dict{String,Vector{String}}()
const SSH_HUB_MODELS_AT = Dict{String,Float64}()
# Roles need more than name records because the monitor picker only wants
# decision/speech-tagged models from a remote. Keep a parallel cache of the
# parsed JSON records so `--json` only needs to happen during cache misses.
struct SSHHubModel
    name::String
    roles::Vector{String}
end
const SSH_HUB_MODEL_INFO_CACHE = Dict{String,Vector{SSHHubModel}}()
const SSH_HUB_MODEL_INFO_AT = Dict{String,Float64}()
const SSH_HUB_MODELS_LOCK = ReentrantLock()
# At most ONE model-list refresh per remote in flight. Without this, every stale
# picker/watcher read spawned another `ssh flootyhub list` Julia process — dozens
# piled up and OOM'd the remote.
const SSH_HUB_REFRESHING = Set{String}()

# Dedicated SSH port-forwards (`ssh -L 127.0.0.1:<local>:localhost:<remote>`)
# for SSH-registered providers. The remote end can sit behind a default-deny
# firewall (only port 22 reachable) or bind to loopback only — in both cases
# direct HTTP fails while HTTP through the tunnel works. Each (remote, port)
# pair gets ONE tunnel on a dynamically chosen local port; a fixed port would
# collide with the user's own services (a local Ollama on 11434, a squatting
# ssh tunnel on 4434) and silently shadow them with local traffic.
const SSH_TUNNELS = Dict{String,Int}()          # "<remote>|<remotePort>" -> local port
const SSH_TUNNELS_LOCK = ReentrantLock()
# Root URLs (`http://127.0.0.1:<local>`) that are SSH forwards to a remote
# OLLAMA, so `streamCompletion` can use Ollama's native /api/chat transport
# (which streams `message.thinking`) instead of the SSE fallback.
const SSH_FORWARDED_OLLAMA_ROOTS = Set{String}()
const SSH_OLLAMA_ROOTS_LOCK = ReentrantLock()

"""
    sshTunnel!(remote, remotePort) -> Union{Int,Nothing}

Launch (or reuse) a detached `ssh -L` forward from a free local port to
`remote`'s `localhost:remotePort` and return the local port. Returns `nothing`
when no free port can be had or the tunnel could not be started — callers
leave the provider's baseUrl empty (failing loudly) rather than guess a port
that may hold an unrelated local service.
"""
function sshTunnel!(remote::AbstractString, remotePort::Integer)
    r = String(remote)
    key = r * "|" * string(remotePort)
    return lock(SSH_TUNNELS_LOCK) do
        if haskey(SSH_TUNNELS, key)
            port = SSH_TUNNELS[key]
            # Reuse only while the tunnel is actually answering HTTP; a bare
            # TCP connect only proves the local listener is alive — ssh
            # accepts, then RSTs once it fails to open the remote channel.
            # Any HTTP response (even a 4xx/5xx) means the forward works.
            live = try
                HTTP.get("http://127.0.0.1:$(port)/"; readtimeout = 2_000, retry = false)
                true
            catch err
                err isa HTTP.Exceptions.StatusError
            end
            live && return port
            delete!(SSH_TUNNELS, key)
        end
        port = try
            server = Sockets.listen(ip"127.0.0.1", 0)
            p = Sockets.getsockname(server)[2]
            close(server)
            p
        catch err
            @debug "sshTunnel!: no free local port" remote = r exception = err
            return nothing
        end
        try
            cmd = `ssh -f -N -o BatchMode=yes -o ConnectTimeout=10 -o ExitOnForwardFailure=yes -L 127.0.0.1:$port:localhost:$(remotePort) $r`
            run(cmd; wait = false)
            SSH_TUNNELS[key] = port
            return port
        catch err
            @debug "sshTunnel! failed" remote = r remotePort = remotePort exception = err
            return nothing
        end
    end
end

_isForwardedOllamaRoot(root::AbstractString) =
    lock(SSH_OLLAMA_ROOTS_LOCK) do
        String(root) in SSH_FORWARDED_OLLAMA_ROOTS
    end

# TTL caches for multi-provider discovery.
const PROVIDER_GROUPS_CACHE = Ref{Vector{ProviderGroup}}(ProviderGroup[])
const PROVIDER_GROUPS_AT = Ref(0.0)
const MODEL_GROUPS_REFRESH_AT = Ref(0.0)
const PROVIDER_GROUPS_LOCK = ReentrantLock()
const PROVIDER_GROUPS_REFRESHING = Ref(false)
const PROVIDER_GROUPS_TTL = 5.0

# TTL cache for SSH Ollama model lists (so we don't re-ssh on every picker open).
const SSH_OLLAMA_MODELS_CACHE = Dict{String,Vector{String}}()
const SSH_OLLAMA_MODELS_AT = Dict{String,Float64}()
const SSH_OLLAMA_MODELS_LOCK = ReentrantLock()

"""
    registerSshOllamaRemote!(remote) -> ProviderSpec

Register an SSH target (e.g. "user@host") as an Ollama provider and return
its `ProviderSpec`. Called from Flooty's session-terminal hook when
`kind=:ssh`. Idempotent: registering the same remote twice returns the
existing spec without re-running discovery.
 """
function registerSshOllamaRemote!(remote::AbstractString)
    r = String(remote)
    isempty(r) && return nothing
    lock(SSH_REMOTES_LOCK) do
        push!(SSH_OLLAMA_REMOTES, r)
        key = "ssh:" * r
        if !haskey(SSH_OLLAMA_PROVIDERS, key)
            # Reach the remote's 11434 through a dedicated `ssh -L` tunnel;
            # the remote may be firewall-restricted to SSH or bind loopback.
            # An empty baseUrl (tunnel failed) fails loudly at completion
            # time instead of silently hitting THIS machine's Ollama.
            port = sshTunnel!(r, 11434)
            baseUrl = port === nothing ? "" : "http://127.0.0.1:$(port)/v1"
            port === nothing || lock(SSH_OLLAMA_ROOTS_LOCK) do
                push!(SSH_FORWARDED_OLLAMA_ROOTS, "http://127.0.0.1:$(port)")
            end
            SSH_OLLAMA_PROVIDERS[key] = ProviderSpec(
                "Ollama (ssh:$(r))", baseUrl, "",
                key * ":", "", "thinking", DEFAULT_CONTEXT_LENGTH, :ssh, r)
        end
        return SSH_OLLAMA_PROVIDERS[key]
    end
end

"""
    listSshOllamaModels(remote; refresh=false) -> Vector{String}

Model names from `ssh user@host ollama list`, cached with a TTL. Each name is
prefixed with `ssh:user@host:` so the picker groups it under the right remote
and `resolveProviderForModel` can route it.
 """
function listSshOllamaModels(remote::AbstractString; refresh::Bool = false)
    r = String(remote)
    isempty(r) && return String[]
    cached = lock(SSH_OLLAMA_MODELS_LOCK) do
        if !refresh && haskey(SSH_OLLAMA_MODELS_CACHE, r)
            age = time() - get(SSH_OLLAMA_MODELS_AT, r, 0.0)
            age < PROVIDER_GROUPS_TTL ? copy(SSH_OLLAMA_MODELS_CACHE[r]) : String[]
        else
            String[]
        end
    end
    (!isempty(cached) && !refresh) && return cached
    # Cold path: shell out to ssh. Runs off the UI thread.
    out = String[]
    try
        cmd = `ssh -o ConnectTimeout=5 -o BatchMode=yes $r ollama list`
        raw = read(cmd, String)
        for line in split(raw, '\n')
            line = strip(line)
            isempty(line) && continue
            m = match(r"^([\w:\-./]+)", line)
            m === nothing && continue
            name = String(m.captures[1])
            # ollama list header line looks like "NAME ID SIZE MODIFIED"
            startswith(lowercase(name), "name") && continue
            push!(out, "ssh:" * r * ":" * name)
        end
    catch err
        @debug "listSshOllamaModels failed" remote = r exception = err
    end
    lock(SSH_OLLAMA_MODELS_LOCK) do
        SSH_OLLAMA_MODELS_CACHE[r] = out
        SSH_OLLAMA_MODELS_AT[r] = time()
    end
    return out
end

"""
    registerSshFlootyHubRemote!(remote) -> ProviderSpec
Register an SSH target that is running a FlootyHub server (`flootyhub serve`),
so the picker can list and route to its models via `ssh remote flootyhub list`.
"""
function registerSshFlootyHubRemote!(remote::AbstractString)
    r = String(remote)
    isempty(r) && return nothing
    lock(SSH_REMOTES_LOCK) do
        push!(SSH_HUB_REMOTES, r)
        key = "sshhub:" * r
        if !haskey(SSH_HUB_PROVIDERS, key)
            # Dedicated `ssh -L` tunnel to the remote's FlootyHub (which
            # binds localhost there); the local port is chosen dynamically
            # so it never shadows a local service or a stale tunnel.
            port = sshTunnel!(r, 4434)
            baseUrl = port === nothing ? "" : "http://127.0.0.1:$(port)/v1"
            SSH_HUB_PROVIDERS[key] = ProviderSpec(
                "FlootyHub (ssh:$(r))", baseUrl, "",
                key * ":", "", "thinking", DEFAULT_CONTEXT_LENGTH, :ssh, r)
        end
        return SSH_HUB_PROVIDERS[key]
    end
end

"""
    listSshFlootyHubModels(remote; refresh=false) -> Vector{String}
Model names reported by `ssh remote flootyhub list`, each prefixed with
`sshhub:remote:` so the picker groups it under the right target.
"""
function _parseSshFlootyHubModelList(raw::AbstractString)::Vector{SSHHubModel}
    entries = SSHHubModel[]
    try
        parsed = JSON.parse(String(raw))
        models = nothing
        try models = get(parsed, :models, nothing) catch; end
        if models === nothing
            try models = get(parsed, "models", nothing) catch; end
        end
        if models isa AbstractArray
            for item in models
                name_raw = nothing
                try name_raw = get(item, :name, get(item, "name", nothing)) catch; end
                name_raw === nothing && continue
                name = String(name_raw)
                isempty(strip(name)) && continue

                roles_raw = nothing
                try roles_raw = get(item, :roles, get(item, "roles", nothing)) catch; end
                roles = String[]
                if roles_raw isa AbstractArray
                    for value in roles_raw
                        value isa AbstractString && push!(roles, String(value))
                    end
                end
                push!(entries, SSHHubModel(name, roles))
            end
            return entries
        end
    catch err
        @debug "remote FlootyHub JSON parse failed, using text fallback" exception = err
    end

    for line in split(String(raw), '\n')
        line = strip(line)
        isempty(line) && continue
        lc = lowercase(line)
        startswith(lc, "name") && continue
        occursin(r"^(?:chat|decision|speech|vision|embedding)\s+models:\s*$"i, line) && continue
        occursin("no models installed", lc) && continue
        m = match(r"^(\S+)", line)
        m === nothing && continue
        name = String(m.captures[1])
        push!(entries, SSHHubModel(name, String[]))
    end
    return entries
end

function sshFlootyHubModelEntries(remote::AbstractString; refresh::Bool = false)
    r = String(remote)
    isempty(r) && return SSHHubModel[]
    cached = lock(SSH_HUB_MODELS_LOCK) do
        if !refresh && haskey(SSH_HUB_MODEL_INFO_CACHE, r)
            age = time() - get(SSH_HUB_MODEL_INFO_AT, r, 0.0)
            age < PROVIDER_GROUPS_TTL ? copy(SSH_HUB_MODEL_INFO_CACHE[r]) : SSHHubModel[]
        else
            SSHHubModel[]
        end
    end
    if !refresh
        # UI-thread contract: NEVER block on `ssh`. Serve whatever we have cached
        # (even if stale) and refresh in the background; a cold cache yields empty
        # until the background fill lands.
        lock(SSH_HUB_MODELS_LOCK) do
            if haskey(SSH_HUB_MODEL_INFO_CACHE, r) && isempty(cached)
                cached = copy(SSH_HUB_MODEL_INFO_CACHE[r])
            end
        end
        isempty(cached) || return cached
        Threads.@spawn try
            while Threads.threadid() == 1
                sleep(0.001)
            end
            sshFlootyHubModelEntries(r; refresh = true)
        catch err
            @debug "background ssh hub refresh failed" remote = r exception = err
        end
        return cached
    end

    # ONE refresh per remote at a time. Every stale picker/watcher read used to
    # spawn its own SSH + fresh `flootyhub list` Julia process; they piled up and
    # OOM'd the remote. Concurrent callers now share the in-flight result.
    already = lock(SSH_HUB_MODELS_LOCK) do
        if r in SSH_HUB_REFRESHING
            true
        else
            push!(SSH_HUB_REFRESHING, r)
            false
        end
    end
    already && return cached

    entries = SSHHubModel[]
    try
        # Prefer the ALREADY-RUNNING remote daemon over its HTTP tunnel — no new
        # Julia process, no `flootyhub list`. The tunnel is set up once per host.
        # Only use a tunnel that session setup already created — do NOT call
        # ensureRemoteCore! here: it would repoint this app's core globally.
        base = get(REMOTE_CORE_PROXIES, r, "")
        if !isempty(base)
            try
                resp = HTTP.get(base * "/control/models"; readtimeout = 8, retry = false)
                entries = _parseSshFlootyHubModelList(String(resp.body))
            catch err
                @debug "remote core model list failed" remote = r exception = err
            end
        end
        if isempty(entries)
            # Last resort only: bound the remote process with `timeout` so a
            # stuck listing cannot linger and pile up.
            try
                cmd = `ssh -o ConnectTimeout=5 -o BatchMode=yes $r "export PATH=\$HOME/.julia/bin:\$PATH; timeout 20 flootyhub list --json"`
                raw = read(cmd, String)
                entries = _parseSshFlootyHubModelList(raw)
            catch err
                @debug "remote FlootyHub JSON listing failed" remote = r exception = err
            end
        end
    finally
        lock(SSH_HUB_MODELS_LOCK) do
            delete!(SSH_HUB_REFRESHING, r)
        end
    end

    lock(SSH_HUB_MODELS_LOCK) do
        SSH_HUB_MODEL_INFO_CACHE[r] = entries
        SSH_HUB_MODEL_INFO_AT[r] = time()
        names = String[e.name for e in entries]
        SSH_HUB_MODELS_CACHE[r] = sort!(unique!(["sshhub:" * r * ":" * n for n in names]))
        SSH_HUB_MODELS_AT[r] = time()
    end
    return entries
end

function listSshFlootyHubModels(remote::AbstractString; refresh::Bool = false)
    r = String(remote)
    isempty(r) && return String[]
    # Keep a name-only cache with routing prefixes for the flat provider list
    # and provider-group UI consumers.
    cached = lock(SSH_HUB_MODELS_LOCK) do
        if !refresh && haskey(SSH_HUB_MODELS_CACHE, r)
            age = time() - get(SSH_HUB_MODELS_AT, r, 0.0)
            age < PROVIDER_GROUPS_TTL ? copy(SSH_HUB_MODELS_CACHE[r]) : String[]
        else
            String[]
        end
    end
    (!isempty(cached) && !refresh) && return cached
    entries = sshFlootyHubModelEntries(r; refresh = refresh)
    out = sort!(unique!(["sshhub:" * r * ":" * e.name for e in entries]))
    lock(SSH_HUB_MODELS_LOCK) do
        SSH_HUB_MODELS_CACHE[r] = out
        SSH_HUB_MODELS_AT[r] = time()
    end
    return out
end

# SSH llama.cpp remotes: a plain llama.cpp server (`llama serve`, llama-server,
# …) on the remote host — typically bound to loopback and NOT reachable with
# direct HTTP at all. Registered when an SSH session is created; models are
# `sshlama:<remote>:<model-id>` and completions ride a dedicated
# `ssh -L` tunnel to the server's localhost port.
const SSH_LLAMA_REMOTES = Set{String}()
const SSH_LLAMA_PROVIDERS = Dict{String,ProviderSpec}()
const SSH_LLAMA_PORTS = Dict{String,Int}()          # remote -> remote port
const SSH_LLAMA_MODELS_CACHE = Dict{String,Vector{String}}()
const SSH_LLAMA_MODELS_AT = Dict{String,Float64}()
const SSH_LLAMA_MODELS_LOCK = ReentrantLock()

"""
    _detectSshLlamaCppPort(remote) -> Union{Int,Nothing}

Ask the remote for listening TCP ports whose process mentions "llama"
(`ss -tlnp`, then `lsof`). Loopback-bound listeners win because the tunnel
reaches them regardless of the remote's firewall. Returns `nothing` when the
probes fail or find no llama-ish listener — the caller then tries
`FLOOTY_SSH_LLAMACPP_PORT`.
"""
function _detectSshLlamaCppPort(remote::AbstractString)
    r = String(remote)
    parseSs = function (raw)
        loopback = Int[]; other = Int[]
        for line in split(String(raw), '\n')
            m = match(r"LISTEN\s+\S+\s+\S+\s+(\S+)\s+\S+", line)
            m === nothing && continue
            occursin(r"llama"i, line) || continue
            addr = m.captures[1]
            pm = match(r":([0-9]+)$", addr)
            pm === nothing && continue
            port = tryparse(Int, pm.captures[1])
            port === nothing && continue
            isLoopback = startswith(addr, "127.") || startswith(addr, "[::1]") ||
                         startswith(addr, "::1")
            push!(isLoopback ? loopback : other, port)
        end
        return (loopback, other)
    end
    parseLsof = function (raw)
        loopback = Int[]; other = Int[]
        for line in split(String(raw), '\n')
            m = match(r"TCP\s+(\S+)\s+\(LISTEN\)", line)
            m === nothing && continue
            m2 = match(r"^(\S+)", line)
            m2 === nothing && continue
            occursin(r"llama"i, m2.captures[1]) || continue
            addr = m.captures[1]
            pm = match(r":([0-9]+)$", addr)
            pm === nothing && continue
            port = tryparse(Int, pm.captures[1])
            port === nothing && continue
            isLoopback = startswith(addr, "127.") || startswith(addr, "[::1]") ||
                         startswith(addr, "::1")
            push!(isLoopback ? loopback : other, port)
        end
        return (loopback, other)
    end
    commands = (
        (`ssh -o BatchMode=yes -o ConnectTimeout=4 $r "ss -tlnp"`, parseSs),
        (`ssh -o BatchMode=yes -o ConnectTimeout=4 $r "lsof -nP -iTCP -sTCP:LISTEN"`, parseLsof),
    )
    for (cmd, parsefn) in commands
        loopback, other = try
            parsefn(read(cmd, String))
        catch err
            @debug "llama.cpp port probe failed" remote = r exception = err
            (Int[], Int[])
        end
        !isempty(loopback) && return first(loopback)
        !isempty(other) && return first(other)
    end
    return nothing
end

"""
    registerSshLlamaCppRemote!(remote; remotePort = nothing) -> Union{ProviderSpec,Nothing}

Register an SSH target running a plain llama.cpp server as an OpenAI provider
and return its `ProviderSpec`. The server port is auto-detected over ssh
(`ss -tlnp` / `lsof`, loopback listeners preferred) unless `remotePort` is given
or `FLOOTY_SSH_LLAMACPP_PORT` is set. A dedicated `ssh -L` tunnel carries the
traffic — the remote server needs no public bind. Idempotent: registering the
same remote twice returns the existing spec. Returns `nothing` when no
llama.cpp listener can be found on the remote.
"""
function registerSshLlamaCppRemote!(remote::AbstractString;
                                    remotePort::Union{Nothing,Integer} = nothing)
    r = String(remote)
    isempty(r) && return nothing
    lock(SSH_REMOTES_LOCK) do
        push!(SSH_LLAMA_REMOTES, r)
        key = "sshlama:" * r
        rport = remotePort === nothing ? get(SSH_LLAMA_PORTS, r, nothing) : Int(remotePort)
        if rport === nothing
            detected = _detectSshLlamaCppPort(r)
            detected === nothing &&
                (detected = tryparse(Int, get(ENV, "FLOOTY_SSH_LLAMACPP_PORT", "")))
            if detected === nothing
                @debug "no llama.cpp listener found on remote; set FLOOTY_SSH_LLAMACPP_PORT" remote = r
                return nothing
            end
            rport = detected
        end
        SSH_LLAMA_PORTS[r] = rport
        if !haskey(SSH_LLAMA_PROVIDERS, key)
            port = sshTunnel!(r, rport)
            baseUrl = port === nothing ? "" : "http://127.0.0.1:$(port)/v1"
            SSH_LLAMA_PROVIDERS[key] = ProviderSpec(
                "llama.cpp (ssh:$(r))", baseUrl, "",
                key * ":", "", "thinking", DEFAULT_CONTEXT_LENGTH, :sshllama, r)
        end
        return SSH_LLAMA_PROVIDERS[key]
    end
end

"Model ids from an OpenAI-flavoured `/v1/models` response (tolerates the
Ollama-shaped `models[].name` variant too)."
function _openaiModelIds(baseUrl::AbstractString)::Vector{String}
    url = rtrimSlash(baseUrl) * "/models"
    resp = HTTP.get(url; readtimeout = 10_000, retry = false)
    parsed = JSON.parse(String(resp.body))
    ids = String[]
    data = get(parsed, :data, nothing)
    if data isa AbstractVector
        for m in data
            id = get(m, :id, nothing)
            (id === nothing || isempty(strip(String(id)))) && continue
            push!(ids, String(id))
        end
    end
    if isempty(ids)
        models = get(parsed, :models, nothing)
        if models isa AbstractVector
            for m in models
                id = nothing
                try id = get(m, :name, get(m, "name", nothing)) catch; end
                (id === nothing || isempty(strip(String(id)))) && continue
                push!(ids, String(id))
            end
        end
    end
    return ids
end

"""
    listSshLlamaCppModels(remote; refresh=false) -> Vector{String}

Model ids from the remote llama.cpp server's `/v1/models`, read through the
tunnel (the server may bind loopback only). Each id is prefixed with
`sshlama:<remote>:` so the picker groups it and `resolveProviderForModel` can
route it. Cached with a TTL.
"""
function listSshLlamaCppModels(remote::AbstractString; refresh::Bool = false)
    r = String(remote)
    isempty(r) && return String[]
    cached = lock(SSH_LLAMA_MODELS_LOCK) do
        if !refresh && haskey(SSH_LLAMA_MODELS_CACHE, r)
            age = time() - get(SSH_LLAMA_MODELS_AT, r, 0.0)
            age < PROVIDER_GROUPS_TTL ? copy(SSH_LLAMA_MODELS_CACHE[r]) : String[]
        else
            String[]
        end
    end
    if !refresh
        # UI-thread contract: never block on a tunnel/HTTP probe. Serve stale cache
        # if present, else empty, and refresh in the background.
        lock(SSH_LLAMA_MODELS_LOCK) do
            if haskey(SSH_LLAMA_MODELS_CACHE, r) && isempty(cached)
                cached = copy(SSH_LLAMA_MODELS_CACHE[r])
            end
        end
        isempty(cached) || return cached
        Threads.@spawn try
            while Threads.threadid() == 1
                sleep(0.001)
            end
            listSshLlamaCppModels(r; refresh = true)
        catch err
            @debug "background ssh llama refresh failed" remote = r exception = err
        end
        return cached
    end
    spec = get(SSH_LLAMA_PROVIDERS, "sshlama:" * r, nothing)
    spec === nothing && (spec = registerSshLlamaCppRemote!(r))
    entries = String[]
    if spec !== nothing && !isempty(spec.baseUrl)
        try
            entries = ["sshlama:" * r * ":" * id for id in _openaiModelIds(spec.baseUrl)]
        catch err
            @debug "listSshLlamaCppModels failed" remote = r exception = err
        end
    end
    out = sort!(unique!(entries))
    lock(SSH_LLAMA_MODELS_LOCK) do
        SSH_LLAMA_MODELS_CACHE[r] = out
        SSH_LLAMA_MODELS_AT[r] = time()
    end
    return out
end

"""
    registerSshModelProviders!(remote) -> Nothing

Register every model provider that can live behind an SSH target: Ollama,
FlootyHub, and a plain llama.cpp server. Safe to call repeatedly; each
registration is idempotent. The remote model-list probes can take seconds, so
callers should run this off the UI/terminal-creation thread.
"""
function registerSshModelProviders!(remote::AbstractString)
    r = strip(String(remote))
    isempty(r) && return nothing
    try
        registerSshOllamaRemote!(r)
    catch err
        @debug "registerSshOllamaRemote! failed" remote = r exception = err
    end
    try
        registerSshFlootyHubRemote!(r)
    catch err
        @debug "registerSshFlootyHubRemote! failed" remote = r exception = err
    end
    try
        registerSshLlamaCppRemote!(r)
    catch err
        @debug "registerSshLlamaCppRemote! failed" remote = r exception = err
    end
    try
        lock(PROVIDER_GROUPS_LOCK) do
            PROVIDER_GROUPS_AT[] = 0.0
        end
        refreshProviderGroups!()
    catch err
        @debug "refreshProviderGroups failed" remote = r exception = err
    end
    return nothing
end

"""
    _buildKnownProviders() -> Dict{Symbol,ProviderSpec}

Construct the static provider specs from env vars / constants. PoolSide is
the default (DEFAULT_BASE_URL, DEFAULT_REASONING_FIELD, the key fallback
chain). Chutes reads CHUTES_API_TOKEN. Local Ollama defaults to 127.0.0.1:11434.
 """
function _buildKnownProviders()
    d = Dict{Symbol,ProviderSpec}()
    poolsideKey = something(nonempty(get(ENV, "FLOOTY_API_KEY", "")),
                             nonempty(get(ENV, "POOLSIDE_API_KEY", "")),
                             DEFAULT_API_KEY)
    d[:poolside] = ProviderSpec("PoolSide",
        DEFAULT_BASE_URL, poolsideKey, "", "",
        DEFAULT_REASONING_FIELD, DEFAULT_CONTEXT_LENGTH, :poolside, "")
    chutesKey = something(nonempty(get(ENV, "FLOOTY_API_KEY", "")),
                           nonempty(get(ENV, "CHUTES_API_TOKEN", "")), "")
    d[:chutes] = ProviderSpec("Chutes",
        "https://llm.chutes.ai/v1", chutesKey, "chutes:", "",
        "reasoning_content", DEFAULT_CONTEXT_LENGTH, :chutes, "")
    openrouterKey = something(nonempty(get(ENV, "FLOOTY_API_KEY", "")),
                              nonempty(get(ENV, "OPENROUTER_API_KEY", "")), "")
    d[:openrouter] = ProviderSpec("OpenRouter",
        "https://openrouter.ai/api/v1", openrouterKey, "openrouter:", "",
        "reasoning_content", DEFAULT_CONTEXT_LENGTH, :openrouter, "")
    localUrl = normalizeOllamaUrl(get(ENV, "FLOOTY_OLLAMA_URL", "http://127.0.0.1:11434"))
    localUrl === nothing && (localUrl = "http://127.0.0.1:11434/v1")
    d[:ollama] = ProviderSpec("Ollama (local)",
        localUrl, "", "ollama:", "", "thinking",
        DEFAULT_CONTEXT_LENGTH, :ollama, "")
    return d
end

function defaultAgentModelConfig()
    default_ollama_base = something(
        normalizeOllamaUrl(get(ENV, "FLOOTY_OLLAMA_URL", "http://127.0.0.1:11434")),
        "http://127.0.0.1:11434/v1")
    return AgentModelConfig(
        baseUrl = something(normalizeOllamaUrl(get(ENV, "FLOOTY_INFERENCE_URL", "")),
                            default_ollama_base),
        actorModel = something(nonempty(get(ENV, "FLOOTY_ACTOR_MODEL", "")),
                               DEFAULT_ACTOR_MODEL),
        # Monitor is independent: do not derive it from FLOOTY_ACTOR_MODEL.
        monitorModel = something(nonempty(get(ENV, "FLOOTY_MONITOR_MODEL", "")),
                                 DEFAULT_MONITOR_MODEL),
        decisionModel = strip(get(ENV, "FLOOTY_DECISION_MODEL", "")),
        # `FLOOTY_API_KEY` is the generic override; `POOLSIDE_API_KEY` is the
        # provider-specific one — check it second so it acts as a fallback when
        # the generic var is unset.
        apiKey = something(nonempty(get(ENV, "FLOOTY_API_KEY", "")),
                           nonempty(get(ENV, "POOLSIDE_API_KEY", "")),
                           DEFAULT_API_KEY),
        # `FLOOTY_REASONING_FIELD` distinguishes "unset" from "explicitly empty":
        # empty means do not send reasoning at all (strict endpoints).
        reasoningField = haskey(ENV, "FLOOTY_REASONING_FIELD") ?
                         String(ENV["FLOOTY_REASONING_FIELD"]) : DEFAULT_REASONING_FIELD,
        maxOutputTokens = something(tryparse(Int, get(ENV, "FLOOTY_MAX_OUTPUT_TOKENS", "")),
                                   DEFAULT_MAX_OUTPUT_TOKENS),
    )
end
|
nonempty(s::AbstractString) = isempty(strip(s)) ? nothing : String(strip(s))
|
# Accept bare root URLs and ones already ending in /v1; always yield root/v1.
function normalizeOllamaUrl(s::AbstractString)
    s = strip(s)
    isempty(s) && return nothing
    s = String(s)
    endswith(s, "/") && (s = chop(s))
    endswith(s, "/v1") || (s *= "/v1")
    return s
end

"""
    requestMessages(messages::Vector{OllamaMessage};
                    reasoningField = DEFAULT_REASONING_FIELD) :: Vector{Dict{String,Any}}

The OpenAI-compatible WIRE form of an agent conversation. Three details are
load-bearing:

  * `content` is ALWAYS a string. A reply that was nothing but provider-side
    reasoning strips to empty content (`stripThinking`), and
    `omit_null` serialization can DROP the field —
    the endpoint reads a nil content and answers
    `400 invalid message content type: <nil>`, which kills the run on the turn
    right after the model thinks without acting (and the pane is handed back to
    the user before any work happens).
  * REASONING IS SERIALIZED, under the provider's own field name (`reasoning`,
    `reasoning_content`, `thinking` — `reasoningField`, disabled by ""). An
    assistant turn's `thinking` is its own channel, so it travels as that field
    and never as prose inside `content` (re-feeding reasoning as text inflates
    the prompt and biases the next reply toward monologue). Verified against the
    live endpoint: all three names are accepted, none is required.
  * the internal `_type` tag stays OFF the wire: it is bookkeeping.

`tool_calls`/`tool_name`/`tool_call_id` are forwarded when present so native
tool-call turns survive the round trip.
"""
function requestMessages(messages::Vector{OllamaMessage};
                         reasoningField::AbstractString = DEFAULT_REASONING_FIELD
                         )::Vector{Dict{String,Any}}
    thinkKey = String(reasoningField)
    wire = Vector{Dict{String,Any}}(undef, length(messages))
    for (i, m) in enumerate(messages)
        d = Dict{String,Any}(
            "role" => String(m.role),
            "content" => (m.content === nothing ? "" : String(m.content)),
        )
        if !isempty(thinkKey) && m.thinking !== nothing && !isempty(strip(m.thinking))
            d[thinkKey] = String(m.thinking)
        end
        m.tool_calls === nothing || (d["tool_calls"] = m.tool_calls)
        m.tool_name === nothing || (d["tool_name"] = m.tool_name)
        m.tool_call_id === nothing || (d["tool_call_id"] = m.tool_call_id)
        wire[i] = d
    end
    return wire
end

"""
    chatCompletion(baseUrl, model, messages::Vector{OllamaMessage}; temperature = 0.2,
                   apiKey = "", timeoutS = 120.0) :: String

One non-streaming chat round-trip against an OpenAI-compatible endpoint.
If `apiKey` is non-empty, an `Authorization: Bearer <key>` header is sent.
Messages go through `requestMessages` (never `JSON.json` of the structs, which
omits an empty `content` and produces an invalid request).
Returns the assistant message content string; throws on HTTP/transport
failure so callers decide retry policy.
"""
function chatCompletion(baseUrl::AbstractString, model::AbstractString,
                        messages::Vector{OllamaMessage};
                        temperature::Real = 0.2, apiKey::AbstractString = "",
                        timeoutS::Real = 120.0,
                        reasoningField::AbstractString = DEFAULT_REASONING_FIELD,
                        maxTokens::Integer = DEFAULT_MAX_OUTPUT_TOKENS, jsonMode::Bool = false)
    # Core-routed names: the node's router understands hub:<model>,
    # p2p:<peer>/<model> and local llamacpp models. Route ALL of them through the
    # node so reasoning (`thinking`) and structured `tool_calls` survive — the
    # old p2p path returned content only, swallowing both.
    if startswith(String(model), "llamacpp:") || startswith(String(model), "p2p:") ||
       startswith(String(model), "hub:")
        wire = startswith(String(model), "llamacpp:") ? stripProviderPrefix(model) : String(model)
        fmt = startswith(String(model), "llamacpp:") ? nothing : (jsonMode ? "json" : nothing)
        opts = Dict{String,Any}("temperature" => Float64(temperature),
                                 "num_predict" => Int(maxTokens))
        resp = coreChat(wire, messages; stream=false, format=fmt, options=opts)
        return _replyFromMessage(resp.message)
    end
    isempty(strip(baseUrl)) && error(
        "no base URL for model '$model' — the provider is not registered or its " *
        "server (or ssh -L tunnel) is not running")
    url = rtrimSlash(baseUrl) * "/chat/completions"
    bodyDict = Dict{String,Any}(
        "model" => String(model),
        "messages" => requestMessages(messages; reasoningField = reasoningField),
        "temperature" => Float64(temperature),
        "max_tokens" => Int(maxTokens),
        "stream" => false,
    )
    jsonMode && (bodyDict["response_format"] = Dict("type" => "json_object"))
    body = JSON.json(bodyDict)
    headers = ["Content-Type" => "application/json"]
    if !isempty(apiKey)
        push!(headers, "Authorization" => "Bearer " * String(apiKey))
    end
    resp = HTTP.post(url, headers, body;
                     readtimeout = Int(timeoutS * 1000), retry = false)
    parsed = JSON.parse(String(resp.body))
    message = parsed.choices[1].message
    content = message.content === nothing ? "" : String(message.content)
    return withReasoning(content, providerReasoning(message))
end

"""
    providerReasoning(message) :: String

Reasoning an OpenAI-compatible endpoint returns in a field of its OWN instead of
inline in the content: `reasoning_content` (Poolside/DeepSeek/OpenRouter),
`reasoning` (Ollama cloud), or Ollama's native `thinking`. Empty when the reply carries
none. Dropping these was why "thinking" never reached the UI on models that
reason without emitting `<thinking>` tags.
"""
function providerReasoning(message)::String
    for field in ("reasoning", "reasoning_content", "thinking")
        raw = get(message, Symbol(field), nothing)
        raw === nothing && continue
        text = String(raw)
        isempty(strip(text)) || return text
    end
    return ""
end

"""
    withReasoning(content, reasoning) -> String

Fold provider-side reasoning into the INLINE `<thinking>…</thinking>` convention
the rest of the agent already speaks (`extractThinking` shows it in the UI,
`stripThinking` keeps it out of the action JSON) so reasoning reaches the chat
whichever field the endpoint used. Content that already carries a thinking block
wins; a stray closing tag inside the reasoning is dropped so it cannot end the
block early.
"""
function withReasoning(content::AbstractString, reasoning::AbstractString)
    isempty(strip(reasoning)) && return String(content)
    occursin("<thinking>", content) && return String(content)
    occursin("<think>", content) && return String(content)
    occursin("<cot>", content) && return String(content)
    occursin("<|thought_begin|>", content) && return String(content)
    safe = replace(String(reasoning), "</thinking>" => "")
    safe = replace(safe, "</think>" => "")
    safe = replace(safe, "</cot>" => "")
    return "<thinking>" * safe * "</thinking>\n" * String(content)
end
|
# ---- available-model list (cached, refreshed OFF the UI thread) --------------
# `listAgentModels` does HTTP. Webviews BINDINGS run on the main thread inside the
# Cocoa loop, where a synchronous request can stall the whole window (observed:
# the picker's change handler never returned). Bindings therefore read this cache
# and a background task refreshes it.
const MODEL_LIST_CACHE = Ref{Vector{String}}(String[])
const MODEL_LIST_AT = Ref(0.0)
const MODEL_LIST_LOCK = ReentrantLock()
const MODEL_LIST_TTL = 5.0

"""
    availableAgentModels(; refresh = false) :: Vector{String}

The endpoint's model list, from cache (refreshed in a background task when stale
or when `refresh` is set). Never blocks: an empty list on the first call is fine,
the UI simply populates a moment later.
"""
function refreshAgentModels!(cfg::AgentModelConfig = AGENT_CONFIG[])
    Threads.@spawn begin
        while Threads.threadid() == 1
            sleep(0.001)
        end
        list = listAgentModels(cfg)
        isempty(list) || lock(MODEL_LIST_LOCK) do
            MODEL_LIST_CACHE[] = list
            MODEL_LIST_AT[] = time()
        end
    end
    refreshProviderGroups!()
    return nothing
end

function availableAgentModels(; refresh::Bool = false)::Vector{String}
    pCached, pAge = lock(MODEL_LIST_LOCK) do
        (copy(MODEL_LIST_CACHE[]), isempty(MODEL_LIST_CACHE[]) ? Inf :
                                  time() - MODEL_LIST_AT[])
    end
    (refresh || isempty(pCached) || pAge > MODEL_LIST_TTL) && refreshAgentModels!()
    groups, age = lock(PROVIDER_GROUPS_LOCK) do
        (copy(PROVIDER_GROUPS_CACHE[]), isempty(PROVIDER_GROUPS_CACHE[]) ? Inf :
                                  time() - PROVIDER_GROUPS_AT[])
    end
    (isempty(groups) || age > PROVIDER_GROUPS_TTL) && refreshProviderGroups!()
    out = String[]
    for g in groups
        append!(out, g.models)
    end
    # The flat fallback list and the provider-grouped list must use the same
    # ids. Raw Hub /v1/models ids arrive unprefixed; canonicalize them to the
    # picker's `llamacpp:` form so a choice made before groups load still
    # matches its option after they do.
    return sort!(unique!(vcat(canonicalAgentModelName.(pCached),
                              canonicalAgentModelName.(out))))
end

# ---- per-tab models ---------------------------------------------------------
# ONE process, MANY tabs: each live session may run a different model. The
# process default (AGENT_CONFIG[]) stays the fallback for sessions that never
# chose one, and for headless runs.
const MODEL_BY_SESSION = IdDict{Any,AgentModelConfig}()
const MODEL_BY_SESSION_LOCK = ReentrantLock()

# An EXPLICIT "no model" choice is different from "never chose": the latter
# adopts the first reachable P2P model, the former must stay off (no default).
const NO_MODEL_SESSIONS = Set{Any}()
const NO_MODEL_SESSIONS_LOCK = ReentrantLock()

function markNoModel!(sess, on::Bool)
    lock(NO_MODEL_SESSIONS_LOCK) do
        on ? push!(NO_MODEL_SESSIONS, sess) : delete!(NO_MODEL_SESSIONS, sess)
    end
    return nothing
end

isNoModel(sess)::Bool = lock(NO_MODEL_SESSIONS_LOCK) do
    sess in NO_MODEL_SESSIONS
end

"Model configuration for `sess`: its own choice, else the process default."
function sessionModelConfig(sess)::AgentModelConfig
    cfg = lock(MODEL_BY_SESSION_LOCK) do
        get(MODEL_BY_SESSION, sess, AGENT_CONFIG[])
    end
    if isNoModel(sess)
        # Chosen OFF: keep actorModel empty (makeCompleteFn then no-ops) and do
        # not silently adopt a default for this tab.
        return AgentModelConfig(baseUrl = cfg.baseUrl, actorModel = "",
                                monitorModel = cfg.monitorModel,
                                decisionModel = cfg.decisionModel, apiKey = cfg.apiKey,
                                reasoningField = cfg.reasoningField,
                                maxOutputTokens = cfg.maxOutputTokens)
    end
    # No hidden auto-adoption: an empty model stays unselected (explicit OFF
    # is handled above). P2P models are opt-in only — never a hung default.
    return cfg
end

"Pin the AMBIENT MONITOR of `sess` to `model`; the actor keeps its own model."
function setSessionMonitorModel!(sess, model::AbstractString)::AgentModelConfig
    name = canonicalAgentModelName(model)
    base = sessionModelConfig(sess)
    spec = resolveProviderForModel(name)
    if spec === nothing
        cfg = AgentModelConfig(baseUrl = base.baseUrl, actorModel = base.actorModel,
                               monitorModel = name, decisionModel = base.decisionModel,
                               apiKey = base.apiKey,
                               reasoningField = base.reasoningField,
                               maxOutputTokens = base.maxOutputTokens)
    else
        cfg = AgentModelConfig(baseUrl = spec.baseUrl, actorModel = base.actorModel,
                               monitorModel = name, decisionModel = base.decisionModel,
                               apiKey = spec.apiKey,
                               reasoningField = spec.reasoningField,
                               maxOutputTokens = base.maxOutputTokens)
    end
    lock(MODEL_BY_SESSION_LOCK) do
        MODEL_BY_SESSION[sess] = cfg
    end
    return cfg
end

"Pin `sess` to `model` (name from the picker); returns the config in force."
function setSessionModel!(sess, model::AbstractString)::AgentModelConfig
    name = canonicalAgentModelName(model)
    markNoModel!(sess, isempty(strip(name)))
    base = sessionModelConfig(sess)
    spec = resolveProviderForModel(name)
    if spec === nothing
        cfg = AgentModelConfig(baseUrl = base.baseUrl, actorModel = name,
                               monitorModel = base.monitorModel,
                               decisionModel = base.decisionModel, apiKey = base.apiKey,
                               reasoningField = base.reasoningField,
                               maxOutputTokens = base.maxOutputTokens)
    else
        cfg = AgentModelConfig(baseUrl = spec.baseUrl, actorModel = name,
                               monitorModel = base.monitorModel,
                               decisionModel = base.decisionModel, apiKey = spec.apiKey,
                               reasoningField = spec.reasoningField,
                               maxOutputTokens = base.maxOutputTokens)
    end
    lock(MODEL_BY_SESSION_LOCK) do
        MODEL_BY_SESSION[sess] = cfg
    end
    return cfg
end

"Pin the DECISION model of `sess`; the driver and monitor keep their own choices."
function setSessionDecisionModel!(sess, model::AbstractString)::AgentModelConfig
    name = String(strip(model))
    isempty(name) || (name = canonicalAgentModelName(name))
    base = sessionModelConfig(sess)
    cfg = AgentModelConfig(baseUrl = base.baseUrl, actorModel = base.actorModel,
                           monitorModel = base.monitorModel, decisionModel = name,
                           apiKey = base.apiKey,
                           reasoningField = base.reasoningField,
                           maxOutputTokens = base.maxOutputTokens)
    lock(MODEL_BY_SESSION_LOCK) do
        MODEL_BY_SESSION[sess] = cfg
    end
    return cfg
end

"Drop `sess`'s per-tab choice (teardown); no-op when it never had one."
function forgetSessionModel!(sess)
    markNoModel!(sess, false)
    lock(MODEL_BY_SESSION_LOCK) do
        pop!(MODEL_BY_SESSION, sess, nothing)
    end
    return nothing
end

"""
    listAgentModels(cfg::AgentModelConfig = defaultAgentModelConfig()) :: Vector{String}

Model ids the endpoint offers (`GET /v1/models`), sorted. Best-effort: an
unreachable endpoint or an unexpected payload yields an empty list, so the UI's
picker simply has nothing to offer instead of erroring.
"""
function listAgentModels(cfg::AgentModelConfig = defaultAgentModelConfig())::Vector{String}
    url = rtrimSlash(cfg.baseUrl) * "/models"
    headers = Pair{String,String}[]
    isempty(cfg.apiKey) ||
        push!(headers, "Authorization" => "Bearer " * cfg.apiKey)
    try
        resp = HTTP.get(url, headers; readtimeout = 15_000, retry = false)
        parsed = JSON.parse(String(resp.body))
        ids = String[]
        for m in get(parsed, :data, ())
            id = get(m, :id, nothing)
            (id === nothing || isempty(strip(String(id)))) && continue
            push!(ids, String(id))
        end
        return sort!(ids)
    catch err
        @debug "flootyOllamaClient: listAgentModels failed" exception = err
        return String[]
    end
end

rtrimSlash(s::AbstractString) =
    endswith(s, "/") ? String(chop(s)) : String(s)
|
"""
    stripThinking(text) -> String

Remove `<thinking>...</thinking>` reasoning blocks (thinking models emit them before the answer). An unbalanced trailing
`<thinking>...` (still open at end) is dropped as well.
"""
function stripThinking(text::AbstractString)
    s = stripInvisible(String(text))
    s = replace(s, r"<thinking>.*?</thinking>"s => "")
    s = replace(s, r"<thinking>.*$"s => "")
    s = replace(s, r"<cot>.*?</cot>"s => "")
    s = replace(s, r"<cot>.*$"s => "")
    s = replace(s, r"<think>.*?</think>"s => "")
    s = replace(s, r"<think>.*$"s => "")
    s = replace(s, r"<\|thought_begin\|>.*?<\|thought_end\|>"s => "")
    s = replace(s, r"<\|thought_begin\|>.*$"s => "")
    # Orphan close markers (open/close spelling mismatch, e.g. <cot>...</cot><​/think>)
    s = replace(s, r"</?thinking>" => "")
    s = replace(s, r"</?cot>" => "")
    s = replace(s, r"</?think>" => "")
    s = replace(s, r"<\|thought_end\|>" => "")
    s = replace(s, r"<\|thought_begin\|>" => "")
    return strip(s)
end
|
"""
    extractThinking(text) -> String

Return the raw content of the FIRST `<thinking>...</thinking>` reasoning
block in `text`, or "" when none is present. Unlike `stripThinking` (which
discards the block), this captures it for display — so the side panel can
show what the model reasoned before acting.
"""
function extractThinking(text::AbstractString)
    s = stripInvisible(String(text))
    m = match(r"<thinking>(.*?)</thinking>"s, s)
    m === nothing && (m = match(r"<cot>(.*?)</cot>"s, s))
    m === nothing && (m = match(r"<think>(.*?)</think>"s, s))
    m === nothing && (m = match(r"<\|thought_begin\|>(.*?)<\|thought_end\|>"s, s))
    m === nothing && (m = match(r"<(?:thinking|think|cot)>\s*(.*?)\s*</?[^>]*>"s, s))
    return m === nothing ? "" : String(m.captures[1])
end
|
"""
    ollamaReachable(; baseUrl, timeoutS = 2.0) :: Bool

Probe the inference server's root endpoint. Cheap gate so
probes/scripts can degrade gracefully when the server is down.
"""
function ollamaReachable(; baseUrl::AbstractString = defaultAgentModelConfig().baseUrl,
                         apiKey::AbstractString = "",
                         timeoutS::Real = 2.0)
    root = rtrimSlash(baseUrl)
    headers = ["Content-Type" => "application/json"]
    if !isempty(apiKey)
        push!(headers, "Authorization" => "Bearer " * String(apiKey))
    end
    try
        resp = HTTP.get(root * "/models", headers;
                        readtimeout = Int(timeoutS * 1000),
                        retry = false)
        return resp.status == 200
    catch
        return false
    end
end
|
"""
    streamCompletion(baseUrl, model, messages; onThinking = nothing, …) :: String

STREAMING chat round-trip (OpenAI-compatible SSE). Thinking arrives chunk by
chunk while the model is still generating: `onThinking(text)` is called for every
reasoning delta in arrival order, so the UI shows the monologue live instead of
one big block at the end. Returns the SAME folded string `chatCompletion`
returns (`withReasoning(content, reasoning)`), so the loop is unchanged.

Transport notes: `HTTP.open` keeps the body streaming; `data: [DONE]` ends it; a
body that is not SSE (some proxies ignore `stream`) is answered by the one-shot
path, so streaming degrades instead of failing.
"""
# ─── Structured tool_calls → Flooty action bridging ───────────────────────────
# Flooty's agent loop speaks a text JSON-action protocol ({"action":"send",...}).
# OpenAI-compatible endpoints AND the node's P2P router return tool calls as
# STRUCTURED data (`message.tool_calls`, SSE `delta.tool_calls`). Those were read
# into a ChatResponse and then dropped on the floor, so every provider-native
# tool call vanished ("tool_calls swallowed"). These helpers translate the
# structured call back into the action object the loop already understands, so
# the SAME reply works whether the model answered with tool_calls or an inline
# JSON action. Flooty-first: the loop's protocol stays the source of truth.
const _TOOL_SEND = Set(["send", "run_command", "run", "shell", "bash", "sh",
                        "execute", "exec", "command", "cmd", "terminal",
                        "run_terminal_cmd", "run_command_line"])
const _TOOL_TYPE = Set(["type", "type_text", "keys", "keystrokes", "write",
                        "input_text", "type_keys"])
const _TOOL_WAIT = Set(["wait", "sleep", "pause"])
const _TOOL_DONE = Set(["done", "finish", "final", "complete", "answer",
                        "final_answer", "submit"])

_jget(d, k::AbstractString) = begin
    d === nothing && return nothing
    for key in (k, Symbol(k))
        try
            haskey(d, key) && return d[key]
        catch
        end
    end
    return nothing
end

function _argFirst(args, keys...)
    args === nothing && return nothing
    for k in keys
        v = _jget(args, k)
        v === nothing && continue
        v isa AbstractString && return isempty(v) ? nothing : String(v)
        v isa Number && return string(v)
    end
    return nothing
end

function _actionForToolName(name::AbstractString, args)::Union{Nothing,Dict{String,Any}}
    n = lowercase(strip(name))
    if n in _TOOL_SEND
        code = _argFirst(args, "code", "command", "cmd", "input", "script", "text")
        return code === nothing ? nothing : Dict{String,Any}("action" => "send", "code" => code)
    elseif n in _TOOL_TYPE
        keys = _argFirst(args, "keys", "text", "keystrokes", "input", "value")
        return keys === nothing ? nothing : Dict{String,Any}("action" => "type", "keys" => keys)
    elseif n in _TOOL_WAIT
        v = _argFirst(args, "seconds", "wait", "timeout", "duration")
        secs = v === nothing ? 1.0 : something(tryparse(Float64, v), 1.0)
        return Dict{String,Any}("action" => "wait", "seconds" => secs)
    elseif n in _TOOL_DONE
        summary = _argFirst(args, "summary", "text", "answer", "message", "result")
        return Dict{String,Any}("action" => "done", "summary" => something(summary, ""))
    end
    return nothing
end

function actionFromToolCalls(calls)::Union{Nothing,Dict{String,Any}}
    calls === nothing && return nothing
    isempty(calls) && return nothing
    for call in calls
        fn = try getfield(call, :function_) catch; nothing end
        fn === nothing && continue
        a = _actionForToolName(String(getfield(fn, :name)), getfield(fn, :arguments))
        a === nothing || return a
    end
    # Unknown tool name but a command-shaped argument: still execute it.
    for call in calls
        fn = try getfield(call, :function_) catch; nothing end
        fn === nothing && continue
        code = _argFirst(getfield(fn, :arguments), "command", "code", "cmd", "input", "script")
        code === nothing || return Dict{String,Any}("action" => "send", "code" => code)
    end
    return nothing
end

# Merge OpenAI streaming `delta.tool_calls` fragments (index-keyed name + args).
function _mergeToolCallDeltas!(acc::Dict{Int,Any}, rawdelta)
    rawdelta === nothing && return
    rawdelta isa AbstractVector || return
    for tc in rawdelta
        tc isa AbstractDict || continue
        idxraw = _jget(tc, "index")
        idx = idxraw === nothing ? 0 : something(tryparse(Int, string(idxraw)), 0)
        slot = get!(acc, idx) do
            Dict{String,Any}("name" => "", "arguments" => "")
        end
        fn = _jget(tc, "function")
        if fn isa AbstractDict
            nm = _jget(fn, "name")
            (nm isa AbstractString && !isempty(nm)) && (slot["name"] = String(nm))
            av = _jget(fn, "arguments")
            if av isa AbstractString
                slot["arguments"] *= String(av)
            elseif av isa AbstractDict
                slot["arguments"] *= JSON.json(av)
            end
        end
        idv = _jget(tc, "id")
        idv isa AbstractString && (slot["id"] = String(idv))
    end
    return
end

function _sseCallsFromAcc(acc::Dict{Int,Any})
    isempty(acc) && return nothing
    calls = Any[]
    for idx in sort!(collect(keys(acc)))
        slot = acc[idx]
        name = String(get(slot, "name", ""))
        isempty(name) && continue
        rawargs = String(get(slot, "arguments", ""))
        args = try
            parsed = JSON.parse(rawargs)
            parsed isa AbstractDict ?
                Dict{String,Any}(String(k) => v for (k, v) in parsed) : Dict{String,Any}()
        catch
            Dict{String,Any}()
        end
        push!(calls, FlootyStreams.OllamaToolCall(
            FlootyStreams.OllamaToolCallFunction(name, args), get(slot, "id", nothing)))
    end
    isempty(calls) ? nothing : calls
end

# Append the action JSON the agent loop parses when the reply carried structured
# tool calls but no inline `{"action":...}` object. Prose is kept intact.
function _appendToolCallAction(content::AbstractString, calls)::String
    action = actionFromToolCalls(calls)
    action === nothing && return String(content)
    occursin("\"action\"", content) && return String(content)
    sep = isempty(strip(content)) ? "" : "\n"
    return String(content) * sep * JSON.json(action)
end

# The full reply string (content + folded reasoning) for a non-streaming message,
# now also carrying any structured tool call as the loop's action JSON.
function _replyFromMessage(msg)
    content = msg.content === nothing ? "" : String(msg.content)
    content = _appendToolCallAction(content, msg.tool_calls)
    think = msg.thinking === nothing ? "" : String(msg.thinking)
    isempty(strip(think)) && (think = extractThinking(content))
    return withReasoning(content, think)
end

# A streaming reply that stops sending bytes is DEAD: without a per-read timeout
# `readline`/`readavailable` block forever and the run hangs with no status, no
# error and a stale "running" tool (observed: after typing into micro, the next
# completion stalled and the app sat there). 45 s of total silence is far beyond a
# reasoning model's longest pause, and bytes arriving keep the stream alive.
const STREAM_READ_TIMEOUT_S = 45.0

# Run a blocking model call on a WORKER thread and `fetch` it. `fetch` suspends
# the calling (often UI/main) task and yields to the event loop, so a long
# generation (remote 35B can take a minute) no longer freezes the window. UI
# updates from the worker go through `Webviews.dispatch` (posts to the main
# thread), which is thread-safe. Preserves the original exception type.
function _offthread(f::Function)
    Threads.nthreads() <= 1 && return f()
    t = Threads.@spawn begin
        # Never let a blocking model call (HTTP or P2P FFI) park Julia's
        # main/UI thread if the scheduler lands the task there.
        while Threads.threadid() == 1
            sleep(0.001)
        end
        f()
    end
    try
        return fetch(t)
    catch err
        if err isa TaskFailedException && err.task.exception isa Exception
            throw(err.task.exception)
        end
        rethrow()
    end
end

"""
    _watchCancelClose!(ch, done::Ref{Bool}) -> Ref{Bool}

If the current task runs under a cancellation token (the driver ESC interrupt
wraps its calls in one), spawn a watcher that closes `ch` when the token
fires, so a consumer blocked in `take!` during prefill silence wakes up
instead of hanging until the first chunk. Returns a flag ref: true once the
watcher fired (the consumer converts the resulting closed-channel error back
into a `CancellationRequest`). Mirrors the closer task in
`FlootyStreams`' HTTP streaming path.
"""
function _watchCancelClose!(ch, done::Ref{Bool})
    fired = Ref(false)
    token = Base.CANCEL_TOKEN[]
    token === nothing && return fired
    @async begin
        try
            Base.ScopedValues.with(Base.CANCEL_TOKEN => token) do
                while !done[] && isopen(ch)
                    sleep(0.05)
                end
            end
        catch err
            err isa Base.CancellationRequest || rethrow()
            fired[] = true
            try close(ch) catch end
        end
    end
    return fired
end

function streamCompletion(baseUrl::AbstractString, model::AbstractString,
                          messages::Vector{OllamaMessage};
                          temperature::Real = 0.2, apiKey::AbstractString = "",
                          timeoutS::Real = 120.0,
                          streamTimeoutS::Real = STREAM_READ_TIMEOUT_S,
                          reasoningField::AbstractString = DEFAULT_REASONING_FIELD,
                          maxTokens::Integer = DEFAULT_MAX_OUTPUT_TOKENS, jsonMode::Bool = false,
                          onThinking = nothing, onContent = nothing,
                          onThinkingDone = nothing, onProgress = nothing)::String
    # Reasoning often finishes seconds before the answer/action; flush the tail
    # as soon as content starts so the UI does not update it much later.
    thinking_done = Ref(false)
    # Live throughput: chars/4 is a decent token estimate for streamed text.
    t0 = time()
    gen_chars = Ref(0)
    last_report = Ref(t0)
    first_at = Ref{Union{Nothing,Float64}}(nothing)
    prompt_chars = sum(length(something(m.content, "")) for m in messages; init = 0)
    prompt_tok = prompt_chars / 4.0
    function reportThroughput(chunk::AbstractString)
        isempty(chunk) && return nothing
        gen_chars[] += length(chunk)
        now = time()
        first_token = first_at[] === nothing
        first_token && (first_at[] = now)
        if now - last_report[] >= 0.5
            emitThroughput(:decode)
            last_report[] = now
        end
        return nothing
    end
    wrapped_on_content = onContent === nothing ?
        (chunk -> reportThroughput(chunk)) :
        (chunk -> begin reportThroughput(chunk); onContent(chunk); end)
    wrapped_on_thinking = onThinking === nothing ?
        (chunk -> reportThroughput(chunk)) :
        (chunk -> begin reportThroughput(chunk); onThinking(chunk); end)
    # Unified throughput report (prefill + decode). Prefill has no processed-
    # token counter on this path, so it reports elapsed + total prompt tokens;
    # the UI shows that as an indeterminate (pulsing) dial until the first token.
    gen_done = Ref(false)
    function emitThroughput(phase::Symbol)
        hook = THROUGHPUT_HOOK[]
        hook === nothing && return nothing
        now = time()
        gen_tok = gen_chars[] / 4.0
        prefill = first_at[] === nothing ? 0.0 : prompt_tok / max(0.001, first_at[] - t0)
        decode = first_at[] === nothing ? 0.0 : gen_tok / max(0.001, now - first_at[])
        try
            hook((phase = phase, prefill = prefill, decode = decode, tokens = gen_tok,
                  elapsed = now - t0, prompt_tokens = prompt_tok))
        catch err
            @debug "throughput hook failed" exception = err
        end
        return nothing
    end
    prefill_ticker = @async begin
        while !gen_done[]
            sleep(0.4)
            gen_done[] && break
            first_at[] === nothing && emitThroughput(:prefill)
        end
    end
    finish_thinking() = begin
        if !thinking_done[] && onThinkingDone !== nothing
            thinking_done[] = true
            onThinkingDone()
        end
        return nothing
    end
    # Core-routed models: the node owns local and P2P dispatch.
    if startswith(String(model), "llamacpp:") || startswith(String(model), "p2p:") ||
       startswith(String(model), "hub:")
        wire = startswith(String(model), "llamacpp:") ? stripProviderPrefix(model) : String(model)
        opts = Dict{String,Any}("temperature" => Float64(temperature),
                                 "num_predict" => Int(maxTokens))
        ch = coreChat(wire, messages; stream=true, format=nothing, options=opts,
                      onStatus = onProgress)
        out = IOBuffer()
        thinkBuf = IOBuffer()
        toolCalls = nothing
        cxl = _watchCancelClose!(ch, gen_done)
        try
        for resp in ch
            Base.@cancel_check
            msg = resp.message
            # Stream the reasoning channel (OllamaMessage.thinking) as it arrives,
            # exactly like the native-Ollama path below — the old code only looked
            # for an inline <thinking> block in the FINAL content, so a llamacpp
            # model that reasons via the thinking field showed no thinking at all.
            t = msg.thinking
            if t !== nothing && !isempty(t)
                print(thinkBuf, t)
                wrapped_on_thinking(String(t))
            end
            c = msg.content
            if c !== nothing && c isa AbstractString && !isempty(c)
                finish_thinking()
                print(out, c)
                wrapped_on_content(String(c))
            end
            # Structured tool calls (P2P/Ollama/llamacpp) — previously ignored, so
            # the loop saw an empty reply and logged "unparseable model output".
                msg.tool_calls === nothing || (toolCalls = msg.tool_calls)
            end
        catch err
            if cxl[] && err isa InvalidStateException
                throw(Base.CancellationRequest())
            end
            rethrow()
        end
        # A watcher-closed channel ends the for-loop NORMALLY (no exception):
        # discard the partial reply whenever the token actually fired.
        if cxl[]
            throw(Base.CancellationRequest())
        end
            finish_thinking()
        full = String(take!(out))
        thinking = String(take!(thinkBuf))
        if isempty(strip(thinking))
            # Fallback: some templates emit reasoning inline in the content.
            thinking = extractThinking(full)
            if !isempty(strip(thinking)) && onThinking !== nothing
                onThinking(thinking)
            end
        end
        full = _appendToolCallAction(full, toolCalls)
        gen_done[] = true
        emitThroughput(:decode)
        return withReasoning(full, thinking)
    end
    isempty(strip(baseUrl)) && error(
        "no base URL for model '$model' — the provider is not registered or its " *
        "server (or ssh -L tunnel) is not running")
    url = rtrimSlash(baseUrl) * "/chat/completions"
    bodyDict = Dict{String,Any}(
        "model" => String(model),
        "messages" => requestMessages(messages; reasoningField = reasoningField),
        "temperature" => Float64(temperature),
        "max_tokens" => Int(maxTokens),
        "stream" => true,
    )
    jsonMode && (bodyDict["response_format"] = Dict("type" => "json_object"))
    body = JSON.json(bodyDict)
    headers = ["Content-Type" => "application/json", "Accept" => "text/event-stream"]
    isempty(apiKey) || push!(headers, "Authorization" => "Bearer " * String(apiKey))
    # NATIVE OLLAMA FIRST: its /api/chat streams `message.thinking` deltas and its
    # transport is FlootyStreams' (one `readavailable` frame at a time — the same
    # code path FlootyTUI/FlootyApp use), and it speaks `OllamaMessage` directly.
    # For any other OpenAI-compatible endpoint the SSE path below is used.
    root = replace(rtrimSlash(baseUrl), r"/v1$" => "")
    @debug "streamCompletion path" jsonMode = jsonMode native = ((occursin(r":11434\b", root) || _isForwardedOllamaRoot(root)) && !jsonMode) model = model
    if (occursin(r":11434\b", root) || _isForwardedOllamaRoot(root)) && !jsonMode
        cxlNative = Ref(false)
        try
            provider = FlootyStreams.OllamaProvider(baseURL = root,
                                                    timeout = Int(round(streamTimeoutS)))
            # FlootyStreams.chat takes format/options POSITIONALLY; keyword
            # arguments silently fell back to the SSE path (no format control).
            channel = FlootyStreams.chat(provider, messages, model, true,
                                         jsonMode ? "json" : nothing,
                                         Dict{String,Any}("num_predict" => Int(maxTokens)))
            cxlNative = _watchCancelClose!(channel, gen_done)
            nativeContent = IOBuffer()
            nativeThink = IOBuffer()
            for resp in channel
                Base.@cancel_check
                # FlootyStreams.ChatResponse is a struct, not a dict: the old
                # get(resp, :message) always threw and silently forced every
                # completion onto the SSE fallback (so format=json never reached
                # the model).
                msg = resp.message
                t = msg.thinking
                if t !== nothing && !isempty(t)
                    print(nativeThink, t)
                    wrapped_on_thinking(String(t))
                end
                c = msg.content
                if c !== nothing && !isempty(c)
                    finish_thinking()
                    print(nativeContent, c)
                    wrapped_on_content(String(c))
                end
                resp.done && break
            end
            if cxlNative[]
                throw(Base.CancellationRequest())
            end
            return withReasoning(String(take!(nativeContent)),
                                  String(take!(nativeThink)))
        catch err
            if err isa Base.CancellationRequest || cxlNative[]
                throw(Base.CancellationRequest())
            end
            @debug "native ollama streaming failed; using the SSE path" exception = err
        end
    end
    # OpenAI-compatible SSE path (used for any non-Ollama endpoint).
    content = IOBuffer()
    reasoning = IOBuffer()
    toolAcc = Dict{Int,Any}()
    saw_sse = false
    # DEADLINE ENFORCED HERE: `readtimeout` on HTTP.open is NOT applied to streamed
    # reads (measured: a stalled peer blocked ~33 s regardless). A watchdog measures
    # SILENCE (time since the last data line, so a slow but live stream is fine) and
    # CLOSES the socket, which unblocks the read and fails the run instead of
    # hanging it forever.
    lastFrameAt = Ref(time())
    stalled = Ref(false)
    finished = Ref(false)
    ioRef = Ref{Any}(nothing)
    watchdog = @async begin
        while !finished[]
            sleep(0.25)
            finished[] && break
            if time() - lastFrameAt[] > Float64(streamTimeoutS)
                stalled[] = true
                try close(ioRef[]) catch end
                break
            end
        end
    end
    # ESC interrupt: close the socket when the caller's cancellation token fires.
    cxlSse = Ref(false)
    cxlToken = Base.CANCEL_TOKEN[]
    if cxlToken !== nothing
        @async begin
            try
                Base.ScopedValues.with(Base.CANCEL_TOKEN => cxlToken) do
                    while !finished[]
                        sleep(0.05)
                    end
                end
            catch err
                err isa Base.CancellationRequest || rethrow()
                cxlSse[] = true
                io = ioRef[]
                io === nothing || (try close(io) catch end)
            end
        end
    end
    try
        HTTP.open("POST", url; headers = headers) do io
            ioRef[] = io
            write(io, body)
            closewrite(io)
            startread(io)
            # HTTP.Stream falls back to one-byte reads for readline/eof, which
            # floods the log and is slow. A buffered view fixes both without
            # changing the streaming contract.
            buffered = BufferedInputStream(io)
            saw_sse = consumeSSEFrames(buffered, wrapped_on_thinking;
                                       reasoningField = reasoningField,
                                       content = content, reasoning = reasoning,
                                       tool_call_acc = toolAcc,
                                       onFrame = () -> (lastFrameAt[] = time()),
                                       onContent = wrapped_on_content)
            finish_thinking()
        end
        stalled[] && error("stream stalled: no data for " *
                           "$(round(streamTimeoutS; digits = 1))s " *
                           "(model/endpoint stopped sending)")
    catch err
        if cxlSse[]
            throw(Base.CancellationRequest())
        end
        stalled[] && error("stream stalled: no data for " *
                           "$(round(streamTimeoutS; digits = 1))s " *
                           "(model/endpoint stopped sending)")
        rethrow()
    finally
        finished[] = true
        try close(ioRef[]) catch end
    end
    if cxlSse[]
        throw(Base.CancellationRequest())
    end
    full = String(take!(content))
    think = String(take!(reasoning))
    gen_done[] = true
    if cxlSse[]
        throw(Base.CancellationRequest())
    end
    if !saw_sse
        return chatCompletion(baseUrl, model, messages; temperature = temperature,
                              apiKey = apiKey, timeoutS = timeoutS,
                              reasoningField = reasoningField,
                              maxTokens = maxTokens, jsonMode = jsonMode)
    end
    emitThroughput(:decode)
    full = _appendToolCallAction(full, _sseCallsFromAcc(toolAcc))
    return withReasoning(full, think)
end

"""
    consumeSSEFrames(io, onThinking; reasoningField, content, reasoning) :: Bool

Read one OpenAI-compatible SSE body. Reasoning deltas go to `onThinking` (and to
`reasoning`), content deltas to `content`; returns whether any SSE frame was seen
(false means the peer ignored `stream` and answered with one plain JSON body, so
the caller falls back to the one-shot path). Pure I/O — unit-testable.
"""
function consumeSSEFrames(io::IO, onThinking;
                          reasoningField::AbstractString = DEFAULT_REASONING_FIELD,
                          content::IOBuffer = IOBuffer(),
                          reasoning::IOBuffer = IOBuffer(),
                          tool_call_acc::Union{Nothing,Dict{Int,Any}} = nothing,
                          onFrame = nothing,
                          onContent = nothing)::Bool
    saw = false
    while !eof(io)
        line = String(readline(io))
        onFrame === nothing || onFrame()
        startswith(line, "data:") || continue
        payload = strip(line[6:end])
        isempty(payload) && continue
        payload == "[DONE]" && break
        obj = try
            JSON.parse(payload)
        catch err
            continue
        end
        saw = true
        choices = get(obj, :choices, nothing)
        (choices === nothing || isempty(choices)) && continue
        delta = get(choices[1], :delta, nothing)
        delta === nothing && continue
        # Streamed tool calls arrive as fragmented deltas; merge them before the
        # reasoning/content scan so they are never dropped.
        tool_call_acc === nothing ||
            _mergeToolCallDeltas!(tool_call_acc, _jget(delta, "tool_calls"))
        # Field order = preference; DEDUPED, or `reasoning` would count twice when
        # `reasoningField` is its default.
        think = ""
        fields = Symbol[]
        isempty(reasoningField) || push!(fields, Symbol(reasoningField))
        for f in (:reasoning, :reasoning_content, :thinking)
            f in fields || push!(fields, f)
        end
        for field in fields
            v = get(delta, field, nothing)
            (v === nothing || !(v isa AbstractString) || isempty(v)) && continue
            think *= String(v)
        end
        if !isempty(think)
            print(reasoning, think)
            onThinking === nothing || onThinking(think)
        end
        c = get(delta, :content, nothing)
        (c === nothing || !(c isa AbstractString)) && continue
        print(content, String(c))
        onContent === nothing || onContent(String(c))
    end
    return saw
end

"""
    makeCompleteFn(cfg, model; temperature, timeoutS, onThinking = nothing,
                   stream = true)

Build a `completeFn(messages)::String` bound to one configured model — the
default backend handed to the agent loop / monitor. With `stream` (default) the
reply is read as it is generated and `onThinking(chunk)` receives every reasoning
delta; any streaming failure falls back to the one-shot call, so a provider that
cannot stream still answers.
"""
makeCompleteFn(cfg::AgentModelConfig, model::AbstractString;
               temperature::Real = 0.2, timeoutS::Real = 120.0,
               maxTokens::Integer = cfg.maxOutputTokens,
               jsonMode::Bool = false,
               onThinking = nothing, onContent = nothing,
               onThinkingDone = nothing, onProgress = nothing,
               stream::Bool = true) =
    messages -> begin
        # NO DEFAULTS: an unselected model is a deliberate no-op, never a hidden
        # cloud model. Callers (agent/monitors) treat "" as "nothing to say".
        isempty(strip(String(model))) && return ""
        wire = stripProviderPrefix(model) # picker prefix → raw model id for the API
        # Resolve the provider endpoint for prefixed models (poolside/, ollama:,
        # chutes:, ssh:, llamacpp:); unknown names keep the caller-supplied default.
        spec = resolveProviderForModel(String(model))
        baseUrl = spec === nothing ? String(cfg.baseUrl) : String(spec.baseUrl)
        apiKey = spec === nothing ? String(cfg.apiKey) : String(spec.apiKey)
        reasoningField = spec === nothing ? String(cfg.reasoningField) : String(spec.reasoningField)
        # llamacpp models are served by FlootyHub, whose address can change
        # (port fallback, restart). Re-resolve on every call instead of
        # trusting a baseUrl that may have been pinned while the server was
        # down or on a different port.
        if startswith(String(model), "llamacpp:")
            baseUrl = String(FlootyStreams.LLAMACPP_BASE_URL[])
        end
        if stream
            try
                return streamCompletion(baseUrl, wire, messages;
                                        temperature = temperature, apiKey = apiKey,
                                        timeoutS = timeoutS,
                                        reasoningField = reasoningField,
                                        maxTokens = maxTokens,
                                        jsonMode = jsonMode,
                                        onThinking = onThinking,
                                        onContent = onContent,
                                        onThinkingDone = onThinkingDone,
                                        onProgress = onProgress)
            catch err
                cause = try
                    e = err isa TaskFailedException ? err.task.exception : err
                    first(sprint(showerror, e), 240)
                catch
                    string(typeof(err))
                end
                e0 = err isa TaskFailedException ? err.task.exception : err
                if e0 isa Base.CancellationRequest
                    rethrow()
                end
                transient = e0 isa HTTP.ConnectError ||
                            (e0 isa Base.IOError && occursin("refused", e0.msg))
                transient ||
                    @warn "[stream-fallback] model=$model baseUrl=$baseUrl: $cause" exception = err
            end
        end
        return chatCompletion(baseUrl, wire, messages;
                              temperature = temperature, apiKey = apiKey,
                              timeoutS = timeoutS,
                              reasoningField = reasoningField,
                              maxTokens = maxTokens, jsonMode = jsonMode)
    end

actorCompleteFn(cfg::AgentModelConfig = defaultAgentModelConfig();
                kwargs...) = makeCompleteFn(cfg, cfg.actorModel; jsonMode = true, kwargs...)
monitorCompleteFn(cfg::AgentModelConfig = defaultAgentModelConfig();
                  kwargs...) = makeCompleteFn(cfg, cfg.monitorModel; jsonMode = true, kwargs...)
# ---- peer models -----------------------------------------------------------
# Flooty is a client of FlootyCore. Peers are whatever the node's router
# advertises as p2p:<peer>/<model>; the picker keeps them in their own group.

const PEER_MODELS_CACHE = Ref{Vector{String}}(String[])
const PEER_ROLES_CACHE = Ref{Dict{String,Vector{String}}}(Dict{String,Vector{String}}())
const PEER_MODELS_AT = Ref(0.0)
const PEER_MODELS_LOCK = ReentrantLock()
const PEER_MODELS_TTL = 5.0

function refreshPeerModels!()
    Threads.@spawn begin
        while Threads.threadid() == 1
            sleep(0.001)
        end
        all = try
            coreModels()
        catch err
            @debug "peerAgentModels: node query failed" exception = err
            Any[]
        end
        peers = String[]
        roles = Dict{String,Vector{String}}()
        for m in all
            n = String(get(m, "name", ""))
            isempty(n) && continue
            startswith(n, "p2p:") && push!(peers, n)
            rs = String[]
            r = get(m, "roles", nothing)
            r isa AbstractVector && (rs = String[String(x) for x in r if x isa AbstractString])
            roles["llamacpp:" * n] = rs
        end
        list = sort!(unique!(["llamacpp:" * m for m in peers]))
        lock(PEER_MODELS_LOCK) do
            PEER_MODELS_CACHE[] = list
            PEER_ROLES_CACHE[] = roles
            PEER_MODELS_AT[] = time()
        end
    end
    return nothing
end

"Models advertised by the node's reachable P2P peers."
function peerAgentModels(; refresh::Bool = false)::Vector{String}
    cached, age = lock(PEER_MODELS_LOCK) do
        (copy(PEER_MODELS_CACHE[]), isempty(PEER_MODELS_CACHE[]) ? Inf :
                                      time() - PEER_MODELS_AT[])
    end
    if refresh || isempty(cached) || age > PEER_MODELS_TTL
        # NEVER block the caller: bindings run on the UI/main thread, so a
        # synchronous node/HTTP fetch here freezes the window. Kick a background
        # refresh and return whatever we already have (the page retries).
        try
            refreshPeerModels!()
        catch err
            @debug "peerAgentModels: refresh kick failed" exception = err
        end
    end
    return cached
end

"""
    adoptP2PDefault!() -> Bool

Pin the agent's actor+monitor to the first reachable P2P peer model (preferring a
`qwen4` entry) WHEN NOTHING IS CHOSEN YET (empty `actorModel`). This is how P2P
becomes the default without a hidden cloud fallback: the app starts with no
model, and the moment a peer advertises models this adopts one. An explicit
user/config choice is never overwritten.
"""
function adoptP2PDefault!()::Bool
    cfg = AGENT_CONFIG[]
    isempty(strip(cfg.actorModel)) || return false
    peers = try
        corePeerModels()
    catch err
        @debug "adoptP2PDefault!: peer query failed" exception = err
        String[]
    end
    isempty(peers) && return false
    q = findfirst(n -> occursin("qwen4", n), peers)
    pick = q === nothing ? first(sort!(peers)) : peers[q]
    name = "llamacpp:" * pick
    AGENT_CONFIG[] = AgentModelConfig(
        baseUrl = cfg.baseUrl, actorModel = name, monitorModel = name,
        decisionModel = cfg.decisionModel, apiKey = cfg.apiKey,
        reasoningField = cfg.reasoningField, maxOutputTokens = cfg.maxOutputTokens)
    return true
end

"""
    adoptP2PDefaultCacheOnly!() -> Bool

UI-thread-safe variant of `adoptP2PDefault!`: reads the ALREADY-REFRESHED peer
model cache (`PEER_MODELS_CACHE`, populated by the background watcher) and never
does a node/HTTP query. Used from `sessionModelConfig`, which runs on the page's
binding thread — a blocking node call there stalls the whole UI.
"""
function adoptP2PDefaultCacheOnly!()::Bool
    cfg = AGENT_CONFIG[]
    isempty(strip(cfg.actorModel)) || return false
    cached = lock(PEER_MODELS_LOCK) do
        copy(PEER_MODELS_CACHE[])
    end
    isempty(cached) && return false
    q = findfirst(n -> occursin("qwen4", n), cached)
    name = q === nothing ? first(sort!(cached)) : cached[q]
    AGENT_CONFIG[] = AgentModelConfig(
        baseUrl = cfg.baseUrl, actorModel = name, monitorModel = name,
        decisionModel = cfg.decisionModel, apiKey = cfg.apiKey,
        reasoningField = cfg.reasoningField, maxOutputTokens = cfg.maxOutputTokens)
    return true
end

"""
    _splitP2PModel(model) -> Union{Nothing,Tuple{String,String,String}}

Split a picker id like `llamacpp:p2p:<peer>/<model>` (or `p2p:<peer>/<model>`)
into `(prefix, peer_id, model_name)`; `nothing` when it is not a P2P id.
"""
function _splitP2PModel(model::AbstractString)
    s = String(model)
    r = findfirst("p2p:", s)
    r === nothing && return nothing
    si = r isa Integer ? r : first(r)          # byte index of 'p' in "p2p:"
    prefix = si > 1 ? String(s[1:si-1]) : ""
    rest = String(s[si + 4:end])               # after "p2p:" (ASCII)
    slash = findfirst('/', rest)
    slash === nothing && return nothing
    sj = slash isa Integer ? slash : first(slash)
    peer = String(rest[1:sj-1])
    mname = String(rest[sj+1:end])
    (isempty(peer) || isempty(mname)) && return nothing
    return (prefix, peer, mname)
end

"""
    migrateStaleP2PSelection!() -> Bool

A peer can restart and come back with a NEW id while advertising the SAME
models. When the selected actor/monitor points at a peer id that is no longer
reachable, re-point it to the same model name on a reachable peer (across
`AGENT_CONFIG` and every pinned session). This keeps a live P2P selection valid
across peer churn instead of silently targeting a dead peer.
"""
function migrateStaleP2PSelection!()::Bool
    peers = try
        corePeerModels()
    catch err
        @debug "migrateStaleP2PSelection!: peer query failed" exception = err
        return false
    end
    isempty(peers) && return false
    parsed = [_splitP2PModel(p) for p in peers]
    available_peers = Set{String}(p[2] for p in parsed if p !== nothing)

    function rehome(cur::AbstractString)::Union{Nothing,String}
        t = _splitP2PModel(cur)
        t === nothing && return nothing
        _, oldpeer, mname = t
        oldpeer in available_peers && return nothing          # still connected
        for p in parsed
            (p === nothing || p[3] != mname) && continue
            return "llamacpp:" * "p2p:" * p[2] * "/" * p[3]
        end
        return nothing
    end

    changed = false
    cfg = AGENT_CONFIG[]
    na = rehome(String(cfg.actorModel))
    if na !== nothing
        AGENT_CONFIG[] = AgentModelConfig(
            baseUrl = cfg.baseUrl, actorModel = na, monitorModel = na,
            decisionModel = cfg.decisionModel, apiKey = cfg.apiKey,
            reasoningField = cfg.reasoningField, maxOutputTokens = cfg.maxOutputTokens)
        changed = true
    end
    lock(MODEL_BY_SESSION_LOCK) do
        for (sess, scfg) in MODEL_BY_SESSION
            sa = rehome(String(scfg.actorModel))
            sa === nothing && continue
            MODEL_BY_SESSION[sess] = AgentModelConfig(
                baseUrl = scfg.baseUrl, actorModel = sa, monitorModel = sa,
                decisionModel = scfg.decisionModel, apiKey = scfg.apiKey,
                reasoningField = scfg.reasoningField,
                maxOutputTokens = scfg.maxOutputTokens)
            changed = true
        end
    end
    return changed
end

function _queryProviderModels(spec::ProviderSpec)::Vector{String}
    cfg = AgentModelConfig(baseUrl = spec.baseUrl, apiKey = spec.apiKey)
    return listAgentModels(cfg)
end

function _listLocalOllamaModels()::Vector{String}
    spec = get(KNOWN_PROVIDERS, :ollama, nothing)
    spec === nothing && return String[]
    root = replace(rtrimSlash(spec.baseUrl), r"/v1$" => "")
    ollamaReachable(baseUrl = spec.baseUrl, apiKey = spec.apiKey, timeoutS = 2.0) || return String[]
    try
        resp = HTTP.get(root * "/api/tags"; readtimeout = 10_000, retry = false)
        parsed = JSON.parse(String(resp.body))
        ids = String[]
        for m in get(parsed, :models, ())
            id = get(m, :name, nothing)
            (id === nothing || isempty(strip(String(id)))) && continue
            push!(ids, String(id))
        end
        return ["ollama:" * id for id in sort!(ids)]
    catch err
        @debug "_listLocalOllamaModels failed" exception = err
        return String[]
    end
end

function _listChutesModels()::Vector{String}
    spec = get(KNOWN_PROVIDERS, :chutes, nothing)
    spec === nothing && return String[]
    isempty(spec.apiKey) && return String[]
    models = _queryProviderModels(spec)
    return ["chutes:" * id for id in models]
end

function _listOpenRouterModels()::Vector{String}
    spec = get(KNOWN_PROVIDERS, :openrouter, nothing)
    spec === nothing && return String[]
    isempty(spec.apiKey) && return String[]
    models = _queryProviderModels(spec)
    isempty(models) && (models = ["stealth/crouton-alpha"])
    return ["openrouter:" * id for id in models]
end

function _listSshOllamaModels()::Vector{String}
    out = String[]
    for r in lock(SSH_REMOTES_LOCK) do; collect(SSH_OLLAMA_REMOTES); end
        append!(out, listSshOllamaModels(r))
    end
    return out
end

"""
    _listLocalLlamaModels() -> Vector{String}

List locally downloaded GGUF models via FlootyHub or FlootyLlamaModels (if loaded).
Each name is prefixed with `llamacpp:` so the picker groups it and
resolveProviderForModel can route it.
"""
function _listLocalLlamaModels()::Vector{String}
    # The node is authoritative: its router prefixes local models with hub:.
    try
        models = coreModels()
        local_models = ["llamacpp:" * String(get(m, "name", "")) for m in models
                        if String(get(m, "backend", "")) == "local" &&
                           !isempty(String(get(m, "name", "")))]
        !isempty(local_models) && return sort!(unique!(local_models))
    catch err
        @debug "coreModels local list failed" exception = err
    end
    # Fallback for a node that is not reachable: read the Hub directly.
    try
        models = FlootyHub.downloadedModels()
        return ["llamacpp:" * String(k) for k in keys(models)]
    catch err
        @debug "FlootyHub.downloadedModels() failed" exception = err
    end
    isdefined(Main, :FlootyLlamaModels) || return String[]
    mod = getfield(Main, :FlootyLlamaModels)
    isdefined(mod, :downloadedModels) || return String[]
    try
        models = mod.downloadedModels()
        return ["llamacpp:" * String(k) for k in keys(models)]
    catch err
        @debug "_listLocalLlamaModels via FlootyLlamaModels failed" exception = err
    end
    return String[]
end

function _pickerModelStatus(models, status::Dict{String,String})::Dict{String,String}
    out = Dict{String,String}()
    for model in models
        name = String(model)
        raw = startswith(name, "llamacpp:") ? name[10:end] : name
        slash = findlast('/', raw)
        base = slash === nothing ? raw : raw[(slash + 1):end]
        state = get(status, name, "") |> x -> isempty(x) ? get(status, raw, "") : x
        isempty(state) && (state = get(status, base, ""))
        out[name] = isempty(state) ? "cold" : String(state)
    end
    return out
end

function _allProviderGroups()::Vector{ProviderGroup}
    if isempty(KNOWN_PROVIDERS)
        merge!(KNOWN_PROVIDERS, _buildKnownProviders())
    end
    groups = ProviderGroup[]
    # PoolSide: models already carry the poolside/ namespace.
    psSpec = KNOWN_PROVIDERS[:poolside]
    psModels = _queryProviderModels(psSpec)
    isempty(psModels) || push!(groups, ProviderGroup(psSpec.name, psModels))
    # Chutes
    chModels = _listChutesModels()
    isempty(chModels) || push!(groups, ProviderGroup("Chutes", chModels))
    # OpenRouter
    orModels = _listOpenRouterModels()
    isempty(orModels) || push!(groups, ProviderGroup("OpenRouter", orModels))
    # Local Ollama
    loModels = _listLocalOllamaModels()
    isempty(loModels) || push!(groups, ProviderGroup("Ollama (local)", loModels))
    # Local Llama.cpp models (via the node's router)
    lcModels = _listLocalLlamaModels()
    hubStatus = coreModelStatus()
    if !isempty(lcModels)
        push!(groups, ProviderGroup("FlootyHub (local)", lcModels,
                                    _pickerModelStatus(lcModels, hubStatus)))
    end
    # Models reachable through the node's P2P transport.
    p2pModels = peerAgentModels()
    if !isempty(p2pModels)
        push!(groups, ProviderGroup("FlootyCore (P2P)", p2pModels,
                                    _pickerModelStatus(p2pModels, hubStatus)))
    end
    # SSH Ollama remotes
    for r in lock(SSH_REMOTES_LOCK) do; collect(SSH_OLLAMA_REMOTES); end
        m = listSshOllamaModels(r)
        isempty(m) || push!(groups, ProviderGroup("Ollama (ssh:$(r))", m))
    end
    # SSH FlootyHub remotes.
    for r in lock(SSH_REMOTES_LOCK) do; collect(SSH_HUB_REMOTES); end
        m = listSshFlootyHubModels(r)
        isempty(m) || push!(groups, ProviderGroup("FlootyHub (ssh:$(r))", m))
    end
    # SSH llama.cpp remotes (plain llama-server on the remote).
    for r in lock(SSH_REMOTES_LOCK) do; collect(SSH_LLAMA_REMOTES); end
        m = listSshLlamaCppModels(r)
        isempty(m) || push!(groups, ProviderGroup("llama.cpp (ssh:$(r))", m))
    end
    return groups
end

function refreshProviderGroups!()
    already_running = lock(PROVIDER_GROUPS_LOCK) do
        if PROVIDER_GROUPS_REFRESHING[]
            true
        else
            PROVIDER_GROUPS_REFRESHING[] = true
            false
        end
    end
    already_running && return nothing

    Threads.@spawn begin
        while Threads.threadid() == 1
            sleep(0.001)
        end
        groups = try
            _allProviderGroups()
        catch err
            @debug "refreshProviderGroups! failed" exception = err
            ProviderGroup[]
        end
        lock(PROVIDER_GROUPS_LOCK) do
            PROVIDER_GROUPS_CACHE[] = groups
            PROVIDER_GROUPS_AT[] = time()
            PROVIDER_GROUPS_REFRESHING[] = false
        end
        return nothing
    end
    return nothing
end

providerGroups(; refresh::Bool = false)::Vector{ProviderGroup} =
    let (g, age) = lock(PROVIDER_GROUPS_LOCK) do
        (copy(PROVIDER_GROUPS_CACHE[]), isempty(PROVIDER_GROUPS_CACHE[]) ? Inf :
                                  time() - PROVIDER_GROUPS_AT[])
    end
        (refresh || isempty(g) || age > PROVIDER_GROUPS_TTL) && refreshProviderGroups!()
        g
    end

"""
    resolveProviderForModel(model) -> Union{ProviderSpec,Nothing}

Map a model name to its `ProviderSpec` by checking picker-side prefixes
(`ssh:`, `chutes:`, `poolside/`, `ollama:`). Models with no known prefix
return `nothing`, so the caller falls back to the process default config
(backward compat with `perTabModelProbe.jl`'s `model-A`/`model-B`/`model-C`).
"""
function resolveProviderForModel(model::AbstractString)::Union{ProviderSpec,Nothing}
    m = String(model)
    if startswith(m, "ssh:")
        rest = m[5:end]            # after "ssh:"
        idx = findfirst(":", rest)
        if idx !== nothing
            remote = rest[1:idx.start-1]
            key = "ssh:" * remote
            return get(SSH_OLLAMA_PROVIDERS, key, nothing)
        end
        return nothing
    end
    # sshhub:remote:model -> a remote FlootyHub OpenAI endpoint.
    if startswith(m, "sshhub:")
        rest = m[8:end]   # after "sshhub:"
        idx = findfirst(":", rest)
        if idx !== nothing
            remote = rest[1:idx.start-1]
            key = "sshhub:" * remote
            return get(SSH_HUB_PROVIDERS, key, nothing)
        end
        return nothing
    end
    # sshlama:remote:model -> a remote plain llama.cpp server over the tunnel.
    if startswith(m, "sshlama:")
        rest = m[9:end]   # after "sshlama:"
        idx = findfirst(":", rest)
        if idx !== nothing
            remote = rest[1:idx.start-1]
            spec = get(SSH_LLAMA_PROVIDERS, "sshlama:" * remote, nothing)
            # Lazy: a model chosen before the SSH hook got to run (or after
            # the remote came up later) still stands the tunnel up now.
            spec === nothing && (spec = registerSshLlamaCppRemote!(remote))
            return spec
        end
        return nothing
    end
    startswith(m, "chutes:") && return get(KNOWN_PROVIDERS, :chutes, nothing)
    startswith(m, "openrouter:") && return get(KNOWN_PROVIDERS, :openrouter, nothing)
    startswith(m, "poolside/") && return get(KNOWN_PROVIDERS, :poolside, nothing)
    startswith(m, "ollama:") && return get(KNOWN_PROVIDERS, :ollama, nothing)
    # llamacpp: prefix — local GGUF models managed by FlootyHub.
    # Re-register the spec on each resolve so the base URL stays current:
    # the hub's address can change when the port falls back or the server
    # restarts. If FlootyHub is unavailable, guess the default port rather
    # than baking an empty URL (which fails far downstream with a cryptic
    # "missing or unsupported scheme in URL" error).
    if startswith(m, "llamacpp:")
        base = String(FlootyStreams.LLAMACPP_BASE_URL[])
        isempty(strip(base)) && (base = "http://127.0.0.1:4434")
        base = something(normalizeOllamaUrl(base), "http://127.0.0.1:4434/v1")
        spec = ProviderSpec("FlootyHub (local)", base, "", "llamacpp:", "",
                            "thinking", DEFAULT_CONTEXT_LENGTH, :llamacpp, "")
        lock(KNOWN_PROVIDERS_LOCK) do
            KNOWN_PROVIDERS[:llamacpp] = spec
        end
        return spec
    end
    return nothing
end

"""
    stripProviderPrefix(model) -> String

Remove the picker-side prefix (`chutes:`, `ollama:`, `ssh:user@host:`) so the
raw model id reaches the API; PoolSide ids already include `poolside/` in
the wire name, so they pass through untouched.
"""
function stripProviderPrefix(model::AbstractString)::String
    spec = resolveProviderForModel(String(model))
    spec === nothing && return String(model)
    prefix = spec.prefix
    startswith(model, prefix) && return String(model[length(prefix)+1:end])
    return String(model)
end

"""
    canonicalAgentModelName(model) -> String

Return the picker's canonical id for `model`. Models served by the local
FlootyHub are advertised with the `llamacpp:` prefix; a raw id from the flat
`/v1/models` fallback gets the same prefix so it does not disappear when the
grouped provider list arrives.
"""
function canonicalAgentModelName(model::AbstractString)::String
    m = String(model)
    isempty(strip(m)) && return m
    for prefix in ("llamacpp:", "chutes:", "openrouter:", "ollama:", "ssh:",
                   "sshhub:", "sshlama:", "poolside/")
        startswith(m, prefix) && return m
    end
    models = try
        FlootyHub.downloadedModels()
    catch
        nothing
    end
    models === nothing && return m
    return haskey(models, m) ? "llamacpp:" * m : m
end

"Local vs peer model groups for the picker. A model served both ways stays local."
function agentModelGroups()
    now = time()
    if now - MODEL_GROUPS_REFRESH_AT[] > 15.0
        MODEL_GROUPS_REFRESH_AT[] = now
        Threads.@spawn begin
            while Threads.threadid() == 1
                sleep(0.001)
            end
            refreshAgentModels!()
            refreshProviderGroups!()
        end
    end
    local_models = lock(MODEL_LIST_LOCK) do
        copy(MODEL_LIST_CACHE[])
    end
    provider_groups = lock(PROVIDER_GROUPS_LOCK) do
        copy(PROVIDER_GROUPS_CACHE[])
    end
    peer_models = peerAgentModels()
    peer_only = [m for m in peer_models if !(m in local_models)]
    if !isempty(peer_only) && !any(g -> g.name == "FlootyCore (P2P)", provider_groups)
        push!(provider_groups, ProviderGroup("FlootyCore (P2P)", peer_only))
    end
    return (local_models = local_models, peer_models = peer_only,
            providers = provider_groups)
end
