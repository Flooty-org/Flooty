using Base64

"Serve the session's PDF over the asset server and point the viewer at it."
function pushPdfSourceToWindow(sess::PDFSession, wv)
    isempty(sess.bytes) && return false
    source = isempty(sess.source_name) ? "document.pdf" : basename(sess.source_name)
    dir = dirname(abspath(sess.path))
    isdir(dir) || return false
    prefix = "/pdfdoc/" * sess.id * "/"
    try
        FlootyPTYLayer.addAssetMount!(prefix, dir)
    catch err
        @debug "PDF asset mount failed" exception = err
        return false
    end
    url = prefix * HTTP.escapeuri(source)
    script = "(function tryLoad(n){var sid=\"" * FlootyPTYLayer.escapeJsString(sess.id) *
             "\";var layer=window.pdfLayer;if(!layer||!layer.api){if(n>0)setTimeout(function(){tryLoad(n-1)},250);return;}" *
             "if(layer.session()!==sid){try{layer.mount(sid);}catch(e){} if(n>0)setTimeout(function(){tryLoad(n-1)},250);return;}" *
             "var api=layer.api();if(!api){if(n>0)setTimeout(function(){tryLoad(n-1)},250);return;}" *
             "if(api.loadUrl)api.loadUrl(\"" * FlootyPTYLayer.escapeJsString(url) *
             "\",\"" * FlootyPTYLayer.escapeJsString(source) * "\");})(120);"
    FlootyPTYLayer.Webviews.dispatch(wv) do
        FlootyPTYLayer.Webviews.eval!(wv, script)
    end
    return true
end

function launchPdfSession!(parent_id::AbstractString = "";
                           path::AbstractString = "", name::AbstractString = "PDF",
                           relation::AbstractString = "")
    root = ensureRootChatSession!()
    req = String(parent_id)
    mapped = spawnParentId(req, String(relation))
    parent = isempty(mapped) ? nothing : sessionForId(mapped)
    ui_parent = uiParentForSpawn(req, String(relation), mapped)
    sess = FlootyPDF.open_pdf(""; id = "pdf-" * string(uuid4()),
                              parent = parent === nothing ? nothing : parent.id)
    if !isempty(path) && isfile(path)
        FlootyPDF.set_file!(sess, path)
    end
    registerSession!(sess)
    recordPdfRecent!(sess, path)
    if parent isa AbstractSession && !(sess.id in parent.children)
        push!(parent.children, sess.id)
    end
    wv = FlootyPTYLayer.activeTerminalUiWebview()
    if wv !== nothing
        FlootyPTYLayer.addBrowserTabUi(wv, sess.id, String(name), sess.url;
                                       root_id = root.id,
                                       parent_id = String(ui_parent),
                                       open_native = false)
        try
            startPdfMonitor!(sess, wv)
        catch err
            @debug "PDF monitor attach failed" exception = err
        end
        try
            pushPdfSourceToWindow(sess, wv)
        catch err
            @debug "PDF bytes push failed" exception = err
        end
    end
    return sess
end

newPdfSessionHandler(parent_id::AbstractString = "", url::AbstractString = "/viewer/index.html",
                     name::AbstractString = "PDF", relation::AbstractString = "") =
    launchPdfSession!(parent_id; path = url, name = isempty(name) ? "PDF" : name,
                      relation = String(relation))

function pdfLoadPathHandler(session_id::AbstractString, path::AbstractString)
    raw = strip(String(path))
    isempty(raw) && return (success = false, error = "empty path")
    isfile(raw) || return (success = false, error = "PDF file not found: $raw")
    wv = FlootyPTYLayer.activeTerminalUiWebview()
    if wv !== nothing
        script = "if (window.showPdfLoading) window.showPdfLoading(" *
                 FlootyPTYLayer.escapeJsString(raw) * ");"
        try
            FlootyPTYLayer.Webviews.dispatch(wv) do
                try; FlootyPTYLayer.Webviews.eval!(wv, script); catch; end
            end
        catch
        end
    end
    if isempty(String(session_id))
        sess = launchPdfSession!(""; path = raw, name = basename(raw))
    else
        held = sessionForId(String(session_id))
        if held isa PDFSession
            sess = held
            FlootyPDF.set_file!(FlootyPDF.pdf_session(sess.id), raw)
            recordPdfRecent!(sess, raw)
            wv = FlootyPTYLayer.activeTerminalUiWebview()
            wv === nothing || pushPdfSourceToWindow(sess, wv)
        else
            sess = launchPdfSession!(""; path = raw, name = basename(raw))
        end
    end
    return (success = true, session_id = sess.id, path = raw,
            name = sess.source_name)
end

function savePdfCopyHandler(session_id::AbstractString, name::AbstractString,
                            bytes_b64::AbstractString)
    sess = sessionForId(session_id)
    sess === nothing && error("unknown PDF session")
    base = isempty(String(name)) ? "copy.pdf" : basename(String(name))
    base = replace(base, r"[^A-Za-z0-9._-]" => "-")
    endswith(lowercase(base), ".pdf") || (base *= ".pdf")
    dir = sess isa PDFSession ? dirname(abspath(String(sess.path))) : ""
    if isempty(dir) || !isdir(dir)
        downloads = joinpath(homedir(), "Downloads")
        dir = isdir(downloads) ? downloads : tempdir()
    end
    dest = joinpath(dir, base)
    # Base64-decoding + writing a multi-MB PDF on the UI thread freezes the window.
    # Compute the destination synchronously (cheap) and do the decode+write on its
    # own task; the caller gets the path immediately.
    Threads.@spawn try
        raw = try
            Base64.base64decode(String(bytes_b64))
        catch
            @error "PDF copy: invalid base64" session = session_id
            return
        end
        isempty(raw) && (@error "PDF copy: empty bytes" session = session_id; return)
        open(dest, "w") do io
            write(io, raw)
        end
        @info "PDF copy saved" session = session_id path = dest bytes = length(raw)
    catch err
        @error "PDF copy failed" session = session_id exception = err
    end
    return dest
end

function startPdfMonitor!(sess::PDFSession, wv = nothing)
    startChatMonitor!(sess.id; note_key = sess, wv = wv)
    startTrajectoryMonitor!(sess)
    return true
end

const PDF_TOOL_WAITERS = Dict{String,Channel{Tuple{String,String,String,Bool}}}()
const PDF_TOOL_WAITERS_LOCK = ReentrantLock()

pdfToolWaiter!(id::AbstractString) =
    lock(PDF_TOOL_WAITERS_LOCK) do
        ch = Channel{Tuple{String,String,String,Bool}}(1)
        PDF_TOOL_WAITERS[String(id)] = ch
        ch
    end

function pdfToolResultHandler(session_id::AbstractString, request::AbstractString,
                              tool::AbstractString, result::AbstractString, ok::Bool)
    request = String(request)
    ch = lock(PDF_TOOL_WAITERS_LOCK) do
        pop!(PDF_TOOL_WAITERS, request, nothing)
    end
    ch === nothing && return false
    try
        put!(ch, (String(session_id), String(tool), String(result), ok))
        return true
    catch
        return false
    end
end

function pdfToolWait(request::AbstractString; timeout_s::Real = 5.0)
    ch = lock(PDF_TOOL_WAITERS_LOCK) do
        get(PDF_TOOL_WAITERS, String(request), nothing)
    end
    ch === nothing && return ("", "", "timeout", false)
    try
        return timedwait(() -> isready(ch), Float64(timeout_s)) == :timed_out ?
            ("", "", "timeout", false) : take!(ch)
    finally
        lock(PDF_TOOL_WAITERS_LOCK) do
            delete!(PDF_TOOL_WAITERS, String(request))
        end
    end
end

pdfNavigateHandler(session_id::AbstractString, url::AbstractString) =
    browserNavigateHandler(session_id, url)

