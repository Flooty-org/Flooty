# coreClient.jl — Flooty as a client of the headless FlootyCore node.
#
# Flooty does not start providers or reach into FlootyHub/FlootyCompute for
# inference. It asks the node for models and sends chat requests to the node's
# HTTP surface; the node owns Hub, P2P, routing, and sharing.
#
# When no node is already listening, Flooty starts one embedded and talks to
# its service object directly. HTTP would deadlock here: the client and the
# server would share a single Julia thread. An externally started node is
# reached over HTTP.

import FlootyCore
import Sockets

const CORE_BASE_URL = Ref{String}("")
const CORE_PORT = Ref{Int}(8081)
const CORE_SERVICE = Ref{Any}(nothing)
const CORE_SERVER = Ref{Any}(nothing)
const CORE_EMBEDDED = Ref{Bool}(false)

function _normalizeCoreUrl(url::AbstractString)::String
    value = rstrip(String(url), '/')
    isempty(value) && return ""
    return value
end

"""
    coreBaseUrl() -> String

URL of the headless node. `FLOOTY_CORE_URL` wins; otherwise the default local
port is used.
"""
function coreBaseUrl()
    configured = strip(get(ENV, "FLOOTY_CORE_URL", ""))
    if !isempty(configured)
        return _normalizeCoreUrl(configured)
    end
    isempty(CORE_BASE_URL[]) || return CORE_BASE_URL[]
    return "http://127.0.0.1:$(CORE_PORT[])"
end

function coreHealthy(; timeout::Real=1.0)
    base = coreBaseUrl()
    isempty(base) && return false
    try
        response = HTTP.get(base * "/health"; readtimeout=Int(round(timeout)),
                            retry=false)
        return response.status == 200
    catch
        return false
    end
end

function _coreRequest(method::AbstractString, path::AbstractString; body=nothing,
                      timeout::Real=10.0)
    url = coreBaseUrl() * path
    headers = ["Content-Type" => "application/json"]
    response = if body === nothing
        HTTP.request(method, url, headers; readtimeout=Int(round(timeout)),
                     retry=false)
    else
        HTTP.request(method, url, headers, JSON.json(body);
                     readtimeout=Int(round(timeout)), retry=false)
    end
    return JSON.parse(String(response.body))
end

function _modelDict(m)
    return Dict{String,Any}(
        "name" => String(m.name),
        "model" => String(m.model),
        "backend" => String(m.backend),
        "peer_id" => m.peer_id === nothing ? nothing : String(m.peer_id),
        "provider" => String(m.provider),
        "roles" => String[String(r) for r in get(m, :roles, String[])],
    )
end

"""
    ensureCoreNode!(; port=8081, hub_port=4434) -> String

Connect to an already-running node or start one embedded. Returns the node
base URL. The node owns the Hub and P2P lifecycle from this point on.
"""
function _ensure_iroh_services_env!()
    !isempty(strip(get(ENV, "IROH_SERVICES_API_SECRET", ""))) && return nothing
    path = joinpath(homedir(), ".flooty", "iroh_services.key")
    if isfile(path)
        try
            ENV["IROH_SERVICES_API_SECRET"] = strip(read(path, String))
        catch
        end
    end
    return nothing
end

function ensureCoreNode!(; port::Integer=8081, hub_port::Integer=4434)
    _ensure_iroh_services_env!()
    if CORE_EMBEDDED[] && CORE_SERVICE[] !== nothing
        FlootyStreams.set_llamacpp_base_url!(coreBaseUrl())
        return coreBaseUrl()
    end

    CORE_PORT[] = Int(port)
    configured = strip(get(ENV, "FLOOTY_CORE_URL", ""))
    CORE_BASE_URL[] = isempty(configured) ? "http://127.0.0.1:$(port)" :
                                           _normalizeCoreUrl(configured)

    # Give an externally starting node a moment before racing it for the port.
    for _ in 1:10
        coreHealthy() && break
        sleep(0.2)
    end

    if coreHealthy()
        CORE_EMBEDDED[] = false
    else
        p2p_port = something(tryparse(Int, get(ENV, "FLOOTY_P2P_PORT", "")), 9091)
        p2p_api_port = something(tryparse(Int, get(ENV, "FLOOTY_P2P_API_PORT", "")), 9092)
        bootstrap = [String(strip(s)) for s in split(get(ENV, "FLOOTY_P2P_BOOTSTRAP", ""), ",")
                     if !isempty(strip(s))]
        discovery_topic = get(ENV, "FLOOTY_P2P_TOPIC", "flootycompute-nodes-v1")
        membership = get(ENV, "FLOOTY_MEMBERSHIP_SECRET", "")
        enable_mdns = lowercase(strip(get(ENV, "FLOOTY_P2P_MDNS", "true"))) in ("1", "true", "yes")
        enable_relay = lowercase(strip(get(ENV, "FLOOTY_P2P_RELAY", "true"))) in ("1", "true", "yes")
        config = FlootyCore.NodeConfig(host="127.0.0.1", port=Int(port),
                                       hub_host="127.0.0.1", hub_port=Int(hub_port),
                                       p2p_port=p2p_port, p2p_api_port=p2p_api_port,
                                       bootstrap_peers=bootstrap,
                                       discovery_topic=String(discovery_topic),
                                       membership_secret=String(membership),
                                       enable_mdns=enable_mdns, enable_relay=enable_relay)
        service, server = FlootyCore.start_node_server!(config)
        CORE_SERVICE[] = service
        CORE_SERVER[] = server
        CORE_EMBEDDED[] = true
    end

    FlootyStreams.set_llamacpp_base_url!(coreBaseUrl())
    reapOrphanSshTunnels!()
    Threads.@spawn try
        while Threads.threadid() == 1
            sleep(0.001)
        end
        autostartRemoteCompute!()
    catch err
        @debug "remote compute autostart failed" exception = err
    end
    return coreBaseUrl()
end

const REMOTE_CORE_PROXIES = Dict{String,String}()

# Orphaned `ssh -f -N -L` tunnels detach to PPID 1 and survive app restarts
# (each restart used to add ~3 more). Left unmanaged they exhaust the remote
# sshd session limit, so every remote action (core ticket, workspace bridge,
# cd) stalls — which looked like the whole UI hanging. Reap them once per run
# before we create new tunnels. Only matches our own forward shapes.
const SSH_TUNNEL_REAPED = Ref(false)
function reapOrphanSshTunnels!()
    SSH_TUNNEL_REAPED[] && return nothing
    SSH_TUNNEL_REAPED[] = true
    Sys.iswindows() && return nothing
    rx = r"-L\s+127\.0\.0\.1:\d+:(?:localhost|127\.0\.0\.1):(?:8081|4434|11434)\b"
    ps = Sys.isapple() ? `ps -eo pid=,command=` : `ps -eo pid=,args=`
    try
        for line in eachline(IOBuffer(read(ps, String)))
            m = match(r"^\s*(\d+)\s+(.*)$", line)
            m === nothing && continue
            pid = String(m.captures[1]); cmd = String(m.captures[2])
            occursin("ssh", cmd) || continue
            occursin(" -f", cmd) && occursin(" -N", cmd) || continue
            occursin(rx, cmd) || continue
            try run(pipeline(`kill -KILL $pid`; stdout = devnull, stderr = devnull)) catch end
            @debug "reaped orphan ssh tunnel" pid
        end
    catch err
        @debug "ssh tunnel reap failed" exception = err
    end
    return nothing
end

function ensureRemoteCore!(remote::AbstractString)::Bool
    target = strip(String(remote))
    isempty(target) && return false
    haskey(REMOTE_CORE_PROXIES, target) && return true
    listener = Sockets.listen(UInt16(0))
    port = Int(Sockets.getsockname(listener)[2])
    close(listener)
    cmd = `ssh -o BatchMode=yes -o ConnectTimeout=8 -o ExitOnForwardFailure=yes -f -N -L 127.0.0.1:$(port):127.0.0.1:8081 $target`
    try
        run(cmd; wait = false)
    catch err
        @debug "remote core tunnel failed" remote = target exception = err
        return false
    end
    # Per-session proxy ONLY. Do NOT repoint this app's global core / embedded
    # node / llamacpp base URL: doing so hijacked local models (sending
    # `llamacpp:...` to the remote tunnel), reset model state, and broke
    # streaming. The tunnel is an explicit per-remote URL in this table.
    REMOTE_CORE_PROXIES[target] = "http://127.0.0.1:$(port)"
    return true
end

const REMOTE_COMPUTE_AUTOSTART = Ref(false)

function remoteComputeTargetsFile()
    return joinpath(homedir(), ".flooty", "remote_compute_targets")
end

# Host identity for a target, ignoring an optional `user@` and any port. Two
# entries for the same box (e.g. "arhik@host" and "host") are one target.
_remoteComputeHost(target::AbstractString) =
    replace(first(split(last(split(String(target), '@')), ':')), r"\s" => "")

"Remove a dead/stale target from the persisted autostart list."
function _forgetRemoteComputeTarget!(target::AbstractString)
    path = remoteComputeTargetsFile()
    isfile(path) || return nothing
    try
        kept = [x for x in eachline(path)
                if !isempty(strip(x)) && _remoteComputeHost(strip(x)) != _remoteComputeHost(target)]
        open(path, "w") do io
            for x in kept
                println(io, x)
            end
        end
    catch err
        @debug "remote compute target prune failed" remote = target exception = err
    end
    return nothing
end

function rememberRemoteComputeTarget!(remote::AbstractString)
    target = strip(String(remote))
    (isempty(target) || occursin(' ', target)) && return nothing
    path = remoteComputeTargetsFile()
    existing = try
        isfile(path) ? String[strip(x) for x in eachline(path)] : String[]
    catch
        String[]
    end
    # Dedupe by host: "arhik@host" and "host" are the same target.
    any(_remoteComputeHost(x) == _remoteComputeHost(target) for x in existing) && return nothing
    try
        mkpath(dirname(path))
        open(path, "a") do io
            println(io, target)
        end
    catch
    end
    return nothing
end

function autostartRemoteCompute!()
    REMOTE_COMPUTE_AUTOSTART[] && return nothing
    REMOTE_COMPUTE_AUTOSTART[] = true
    path = remoteComputeTargetsFile()
    isfile(path) || return nothing
    for raw in eachline(path)
        target = strip(raw)
        (isempty(target) || startswith(target, "#")) && continue
        Threads.@spawn begin
            joined = false
            for attempt in 1:6
                ok = try
                    joinRemoteCoreNetwork!(target)
                catch err
                    @debug "remote compute autostart join failed" remote = target attempt exception = err
                    false
                end
                if ok
                    joined = true
                    break
                end
                attempt < 6 && sleep(4)
            end
            # A target that never joins is pruned ONLY when the host is actually
            # unreachable (wrong/stale address such as an old link-local IP). A
            # reachable host that failed a transient handshake stays in the list.
            if !joined && !_remoteHostReachable(target)
                _forgetRemoteComputeTarget!(target)
            end
        end
    end
    return nothing
end

"True if `target` accepts an ssh connection right now (cheap reachability probe)."
function _remoteHostReachable(target::AbstractString)::Bool
    try
        read(pipeline(`ssh -o BatchMode=yes -o ConnectTimeout=4 -o StrictHostKeyChecking=accept-new $target "true"`;
                      stdout = devnull, stderr = devnull))
        return true
    catch
        return false
    end
end

const GPU_BRIEF_CACHE = Ref("")
const GPU_BRIEF_AT = Ref(0.0)
const GPU_BRIEF_TTL = 3.0

function _format_gpu_brief(obj, target::AbstractString = "")::String
    obj isa AbstractDict || return ""
    parts = String[]
    isempty(String(target)) || push!(parts, "gpu_host=" * String(target))
    used = get(obj, "ram_used_mb", nothing)
    total = get(obj, "ram_total_mb", nothing)
    if used !== nothing && total !== nothing
        used_mb = try
            Int(used)
        catch
            0
        end
        total_mb = try
            Int(total)
        catch
            0
        end
        if total_mb > 0
            pct = round(Int, 100 * used_mb / total_mb)
            push!(parts, "gpu_mem=$(used_mb)/$(total_mb)MB ($(pct)%)")
        end
    end
    util = get(obj, "gpu_util_percent", nothing)
    util === nothing || push!(parts, "gpu_util=$(util)%")
    temp = get(obj, "gpu_temp_c", nothing)
    temp === nothing || push!(parts, "gpu_temp=$(temp)C")
    loaded = get(obj, "loaded_model", nothing)
    if loaded isa AbstractDict
        name = String(get(loaded, "name", ""))
        isempty(name) || push!(parts, "loaded_model=" * name)
    end
    slots = get(obj, "saved_slots", nothing)
    slots isa AbstractVector && push!(parts, "saved_kv_slots=$(length(slots))")
    isempty(parts) && return ""
    hint = " Use POST /api/model/gpu-lease to save KV, free the GPU for an experiment, then restore the model."
    return join(parts, ", ") * "." * hint
end

function _gpu_usage_brief_uncached()::String
    path = remoteComputeTargetsFile()
    if isfile(path)
        for raw in eachline(path)
            target = strip(raw)
            (isempty(target) || startswith(target, "#")) && continue
            response = try
                read(`ssh -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new $target "curl -sS --max-time 5 http://127.0.0.1:4434/api/gpu"`, String)
            catch
                ""
            end
            isempty(response) && continue
            obj = try
                JSON.parse(response; dicttype = Dict{String,Any})
            catch
                nothing
            end
            brief = obj === nothing ? "" : _format_gpu_brief(obj, target)
            isempty(brief) || return brief
        end
    end
    response = try
        String(HTTP.get("http://127.0.0.1:4434/api/gpu"; readtimeout = 3000, retry = false).body)
    catch
        ""
    end
    isempty(response) && return ""
    obj = try
        JSON.parse(response; dicttype = Dict{String,Any})
    catch
        nothing
    end
    return obj === nothing ? "" : _format_gpu_brief(obj)
end

"Short live GPU/loaded-model status for agent context; never blocks the caller thread."
function gpuUsageBrief()::String
    now = time()
    cached = GPU_BRIEF_CACHE[]
    if !isempty(cached) && now - GPU_BRIEF_AT[] <= GPU_BRIEF_TTL
        return cached
    end
    task = Threads.@spawn try
        while Threads.threadid() == 1
            sleep(0.001)
        end
        _gpu_usage_brief_uncached()
    catch
        ""
    end
    brief = String(fetch(task))
    if !isempty(brief)
        GPU_BRIEF_CACHE[] = brief
        GPU_BRIEF_AT[] = now
    end
    return isempty(brief) ? cached : brief
end

function joinRemoteCoreNetwork!(remote::AbstractString)::Bool
    target = strip(String(remote))
    isempty(target) && return false
    ticket = ""
    for attempt in 1:4
        raw = try
            # Prefer the LIVE ticket from the running node (reflects its current
            # addresses); fall back to the ticket file written at its startup.
            read(`ssh -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=accept-new $target "curl -sS --max-time 15 http://127.0.0.1:8081/control/ticket 2>/dev/null || cat ~/.flooty/remote_ticket"`, String)
        catch err
            @debug "remote core ticket query failed" remote = target attempt exception = err
            ""
        end
        if !isempty(raw)
            ticket = if startswith(strip(raw), "{")
                try
                    String(get(JSON.parse(raw), "ticket", ""))
                catch
                    ""
                end
            else
                strip(raw)
            end
            isempty(ticket) || break
        end
        attempt < 4 && sleep(2)
    end
    isempty(ticket) && return false
    try
        joinCoreNetwork(ticket)
        # The join is asynchronous: the peer dials and connects a few seconds
        # later, so refresh the model caches AFTER peers appear (otherwise the
        # picker keeps a stale empty peer-model list and "remote models" look
        # unavailable even though the node has them).
        Threads.@spawn begin
            while Threads.threadid() == 1
                sleep(0.001)
            end
            for _ in 1:15
                status = try
                    coreStatus()
                catch
                    Dict{String,Any}()
                end
                if !isempty(get(status, "peers", Any[]))
                    try; refreshPeerModels!(); catch; end
                    try; refreshProviderGroups!(); catch; end
                    try; refreshAgentModels!(); catch; end
                    break
                end
                sleep(1)
            end
        end
        return true
    catch err
        @debug "remote core network join failed" remote = target exception = err
        return false
    end
end

"""
    _wait_for_core!(onStatus; timeoutS = 90) -> Bool

Block until the node is healthy, starting it if needed. Reports progress (e.g.
"backend starting / precompiling…") through `onStatus` so the UI shows a spinner
instead of a spurious error. Returns false on timeout.
"""
function _wait_for_core!(onStatus = nothing; timeoutS::Real = 90.0)
    healthy() = try coreHealthy() catch; false end
    healthy() && return true
    onStatus === nothing || onStatus("starting backend (precompiling)…")
    try ensureCoreNode!() catch err; @debug "ensureCoreNode! during wait failed" exception = err end
    deadline = time() + Float64(timeoutS)
    announced_model = false
    while time() < deadline
        healthy() && return true
        sleep(1.0)
    end
    return healthy()
end

"""
    coreChat(model, messages; stream, format, options, tools, onStatus)

Send a completion through the node. Prefers the in-process router; otherwise uses
the node's OpenAI-compatible HTTP surface, WAITING for the backend/precompile
(reporting via `onStatus`) instead of failing fast with ECONNREFUSED.
"""
function coreChat(model::AbstractString, messages; stream::Bool=false,
                  format=nothing, options=nothing, tools=nothing, onStatus = nothing)
    # Prefer the IN-PROCESS router whenever it exists — regardless of the
    # CORE_EMBEDDED flag. That flag can go stale (or be cleared by a remote-core
    # tunnel) while the embedded node is still the right backend; routing through
    # it avoids a needless HTTP hop to 127.0.0.1:8081 (which breaks if the node
    # is momentarily down → ECONNREFUSED).
    service = CORE_SERVICE[]
    if service !== nothing && service.router !== nothing
        return FlootyStreams.chat(service.router, messages, String(model),
                                  stream, format, options, tools)
    end
    # No in-process router: use the node's OPENAI-COMPATIBLE HTTP surface,
    # WAITING for the node/precompile instead of failing fast.
    _wait_for_core!(onStatus)
    root = coreBaseUrl()
    isempty(strip(root)) && error("FlootyCore is not serving at a known URL")
    onStatus === nothing || onStatus("waiting for the model…")
    provider = FlootyStreams.OpenAIProvider(baseURL = root * "/v1", timeout = 120)
    return FlootyStreams.chat(provider, messages, String(model), stream,
                              format, options, tools)
end

"Hot/cold/cached status for models from the active node's hub."
function coreModelStatus()::Dict{String,String}
    status = Dict{String,String}()
    ps = try
        _coreRequest("GET", "/api/ps"; timeout = 5.0)
    catch
        return status
    end
    for m in get(ps, "models", Any[])
        name = String(get(m, "name", ""))
        isempty(name) || (status[name] = "hot")
    end
    for slot in get(ps, "slots", Any[])
        name = String(get(slot, "name", ""))
        if isempty(name) || haskey(status, name)
            continue
        end
        status[name] = "cached"
    end
    return status
end

function coreStatus()
    if CORE_EMBEDDED[] && CORE_SERVICE[] !== nothing
        service = CORE_SERVICE[]
        status = FlootyCore.node_status(service)
        return Dict{String,Any}(
            "running" => status.running,
            "hub_url" => status.hub_url,
            "node_id" => status.node_id,
            "peers" => status.peers,
            "models" => [_modelDict(FlootyCore._model_status(m)) for m in FlootyCore.node_models(service)],
            "share_url" => status.share_url,
            "share_token" => status.share_token,
        )
    end
    return _coreRequest("GET", "/control/status")
end

function coreModels()
    if CORE_EMBEDDED[] && CORE_SERVICE[] !== nothing
        return [_modelDict(FlootyCore._model_status(m)) for m in FlootyCore.node_models(CORE_SERVICE[])]
    end
    data = _coreRequest("GET", "/control/models")
    return get(data, "models", Any[])
end

"""
    corePeerModels() -> Vector{String}

Models currently reachable through the node's P2P transport, named
`p2p:<peer>/<model>`.
"""
function corePeerModels()::Vector{String}
    try
        return [String(get(m, "name", "")) for m in coreModels()
                if startswith(String(get(m, "name", "")), "p2p:")]
    catch
        return String[]
    end
end

function joinCoreNetwork(ticket::AbstractString)
    if CORE_EMBEDDED[] && CORE_SERVICE[] !== nothing
        ok = FlootyCore.join_network!(CORE_SERVICE[], String(ticket))
        return Dict("ok" => ok, "status" => coreStatus())
    end
    return _coreRequest("POST", "/control/join";
                        body=Dict("ticket" => String(ticket)))
end

function shareCore(; auth::AbstractString="")
    if CORE_EMBEDDED[] && CORE_SERVICE[] !== nothing
        url = FlootyCore.start_share!(CORE_SERVICE[]; auth=String(auth))
        return Dict("url" => url, "token" => CORE_SERVICE[].share_token)
    end
    return _coreRequest("POST", "/control/share";
                        body=Dict("auth" => String(auth)))
end

function stopCoreShare()
    if CORE_EMBEDDED[] && CORE_SERVICE[] !== nothing
        FlootyCore.stop_share!(CORE_SERVICE[])
        return Dict("ok" => true)
    end
    return _coreRequest("POST", "/control/unshare")
end

function stopCoreNode!()
    server = CORE_SERVER[]
    service = CORE_SERVICE[]
    (server === nothing && service === nothing) && return false
    server === nothing || FlootyCore.stop_node_server!(server)
    service === nothing || FlootyCore.stop_node!(service)
    CORE_SERVER[] = nothing
    CORE_SERVICE[] = nothing
    CORE_EMBEDDED[] = false
    return true
end

# ─── Live peer/model watcher ──────────────────────────────────────────────────
# P2P membership is dynamic: a peer can join/leave and its advertised models can
# change at ANY time. Poll the node's model set cheaply; when it changes, refresh
# the caches, adopt a P2P default if nothing is chosen yet, and tell the page to
# re-render its model pickers. This replaces the old startup-only snapshot that
# left the picker stuck on "no models" until the app restarted.
const PEER_WATCH_STARTED = Ref(false)
const PEER_WATCH_SIG = Ref("\u0000")

const REMOTE_JOIN_BASE_S = 2.0     # first retry after a failed join
const REMOTE_JOIN_MAX_S = 30.0     # ceiling so a dead remote isn't hammered
const REMOTE_JOIN_TASK = Ref{Union{Task,Nothing}}(nothing)
const REMOTE_JOIN_TASK_LOCK = ReentrantLock()

function _remote_compute_targets()
    path = remoteComputeTargetsFile()
    isfile(path) || return String[]
    out = String[]
    for raw in eachline(path)
        target = strip(raw)
        (isempty(target) || startswith(target, "#")) && continue
        push!(out, target)
    end
    return out
end

"""
    startRemoteJoinRetry!()

Start (once) an adaptive-backoff joiner for known remote nodes. Boot-time
autostart only retries for ~24s; after that (or after a remote reboot, which
mints a NEW node id) p2p models never appeared without opening an SSH terminal.
Retries are fast at first (2s, 4s, 8s…) and capped at 30s; the delay resets as
soon as a peer is present or a join is accepted.
"""
function startRemoteJoinRetry!()
    lock(REMOTE_JOIN_TASK_LOCK) do
        if REMOTE_JOIN_TASK[] === nothing || istaskdone(REMOTE_JOIN_TASK[])
            REMOTE_JOIN_TASK[] = Threads.@spawn begin
                while Threads.threadid() == 1
                    sleep(0.001)
                end
                delay = REMOTE_JOIN_BASE_S
                sleep(delay)          # let boot-time autostart try first
                while true
                    targets = _remote_compute_targets()
                    if isempty(targets)
                        sleep(10.0)
                        continue
                    end
                    peers = try
                        get(coreStatus(), "peers", Any[])
                    catch
                        Any[]
                    end
                    if !isempty(peers)
                        delay = REMOTE_JOIN_BASE_S
                        sleep(10.0)
                        continue
                    end
                    joined = false
                    for target in targets
                        ok = try
                            joinRemoteCoreNetwork!(target)
                        catch err
                            @debug "remote compute retry join failed" remote = target exception = err
                            false
                        end
                        # Keep only successful connections: a target that fails
                        # and whose host is not reachable at all (typo/stale
                        # address) is dropped so it stops being retried forever.
                        if !ok && !_remoteHostReachable(target)
                            _forgetRemoteComputeTarget!(target)
                            @debug "dropped unreachable remote compute target" remote = target
                        end
                        joined |= ok
                    end
                    if joined
                        delay = REMOTE_JOIN_BASE_S
                        sleep(5.0)    # give the async verify/connect a moment
                    else
                        sleep(delay)
                        delay = min(delay * 2.0, REMOTE_JOIN_MAX_S)
                    end
                end
            end
        end
    end
    return nothing
end

function _modelSetSignature()::String
    models = try
        coreModels()
    catch
        return ""
    end
    names = String[]
    for m in models
        n = String(get(m, "name", ""))
        isempty(n) || push!(names, n)
    end
    return join(sort!(names), "\n")
end

"""
    startPeerModelWatcher!(; interval = 10.0)

Start (once) a background task that keeps the model list in sync with live P2P
membership. On any change to the node's model set it refreshes peer models,
adopts a P2P model as the default when none is chosen, and pushes a refresh to
the page's model pickers. Deliberately low-frequency and avoids network-wide
provider re-probing so it never starves the UI thread.
"""
function startPeerModelWatcher!(; interval::Real = 10.0)
    PEER_WATCH_STARTED[] && return nothing
    PEER_WATCH_STARTED[] = true
    startRemoteJoinRetry!()
    Threads.@spawn begin
        while Threads.threadid() == 1
            sleep(0.001)
        end
        while true
            sleep(interval)
            try
                sig = _modelSetSignature()
                if sig != PEER_WATCH_SIG[]
                    PEER_WATCH_SIG[] = sig
                    try; refreshPeerModels!(); catch; end
                    try; migrateStaleP2PSelection!(); catch; end
                    wv = try; activeTerminalUiWebview(); catch; nothing; end
                    wv === nothing ||
                        (try; FlootyPTYLayer.refreshModelPickersUi(wv); catch; end)
                end
            catch err
                @debug "peer model watcher failed" exception = err
            end
        end
    end
    return nothing
end
