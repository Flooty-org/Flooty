# workspaceView.jl — per-session workspace views.
#
# The fallback is the existing per-main workspace. PDF sessions see a recents
# folder with symlinks to recently opened PDFs; Typst sessions see their project
# folder. Both are ordinary workspace folders, so permissions/file-tree plumbing
# stays intact.

const PDF_RECENTS_ROOT = joinpath(homedir(), ".flooty", "pdf-recents")
const PDF_RECENTS_INDEX_ROOT = joinpath(homedir(), ".flooty", "pdf-recents-index")
const PDF_THUMB_ROOT = joinpath(homedir(), ".flooty", "pdf-thumbs")
const PDF_THUMBNAILS = Dict{String,String}()
const PDF_THUMBNAIL_LOCK = ReentrantLock()

pdfRecentsRoot(sess::PDFSession) = joinpath(PDF_RECENTS_ROOT, String(sess.id))
pdfRecentIndexPath(sess::PDFSession) = joinpath(PDF_RECENTS_INDEX_ROOT, String(sess.id) * ".json")

function _pdfRecentIndex(sess::PDFSession)::Vector{Dict{String,Any}}
    path = pdfRecentIndexPath(sess)
    isfile(path) || return Dict{String,Any}[]
    items = try
        parsed = JSON.parse(read(path, String))
        [Dict{String,Any}(String(k) => v for (k,v) in item) for item in get(parsed, "items", Any[])]
    catch
        return Dict{String,Any}[]
    end
    root = pdfRecentsRoot(sess)
    for item in items
        original = String(get(item, "path", ""))
        isempty(original) && continue
        link = joinpath(root, basename(original))
        try
            if islink(link) && abspath(readlink(link)) == abspath(link)
                rm(link; force = true)
                symlink(original, link)
            end
        catch
        end
    end
    return items
end

function _writePdfRecentIndex!(sess::PDFSession, items::Vector{Dict{String,Any}})
    path = pdfRecentIndexPath(sess)
    mkpath(dirname(path))
    write(path, JSON.json(Dict("items" => items)))
    return nothing
end

function _pdfThumbnailPath(path::AbstractString)::String
    key = string(hash(String(path)))
    return joinpath(PDF_THUMB_ROOT, key * ".png")
end

function _generatePdfThumbnail!(sess::PDFSession, path::AbstractString)
    out = _pdfThumbnailPath(path)
    isfile(out) && return out
    mkpath(PDF_THUMB_ROOT)
    tmp = mktempdir()
    try
        run(`qlmanage -t -s 160 -o $tmp $path`; wait = true)
        pngs = filter(endswith(".png"), readdir(tmp))
        isempty(pngs) && return ""
        cp(joinpath(tmp, first(pngs)), out; force = true)
        return out
    catch err
        @debug "pdf thumbnail failed" path exception = err
        return ""
    finally
        try rm(tmp; recursive = true, force = true) catch; end
    end
end

function recordPdfRecent!(sess::PDFSession, path::AbstractString)
    raw = String(path)
    isfile(raw) || return nothing
    clean = abspath(realpath(raw))
    root = pdfRecentsRoot(sess)
    mkpath(root)
    link = joinpath(root, basename(clean))
    already = islink(link) && isfile(link)
    if !already
        try rm(link; force = true) catch; end
        try symlink(clean, link) catch err; @debug "pdf recent symlink failed" exception = err end
    end
    items = _pdfRecentIndex(sess)
    filter!(item -> String(get(item, "path", "")) != clean, items)
    push!(items, Dict("path" => clean, "name" => basename(clean), "added_at" => time(), "thumb" => ""))
    _writePdfRecentIndex!(sess, items)
    already || workspace_file_change!(String(sess.id), _pdfRecentsFolderId(sess), basename(clean), "modified")
    @async begin
        thumb = _generatePdfThumbnail!(sess, clean)
        isempty(thumb) && return
        url = "/pdf-thumbs/" * basename(thumb)
        lock(PDF_THUMBNAIL_LOCK) do
            PDF_THUMBNAILS[clean] = url
            PDF_THUMBNAILS[link] = url
        end
        items = _pdfRecentIndex(sess)
        for item in items
            String(get(item, "path", "")) == clean && (item["thumb"] = url)
        end
        _writePdfRecentIndex!(sess, items)
    end
    return nothing
end

function _pdfRecentsFolderId(sess::PDFSession)::String
    ws = ensureWorkspace!(String(sess.id))
    for id in ws.folder_order
        f = get(ws.folders, id, nothing)
        f !== nothing && normpath(f.path) == normpath(pdfRecentsRoot(sess)) && return string(f.id)
    end
    folder = addWorkspaceFolder!(String(sess.id), pdfRecentsRoot(sess); name = "Recent PDFs")
    return string(folder.id)
end

function ensureDefaultWorkspace!(sess::PDFSession)
    ws = ensureWorkspace!(String(sess.id))
    isempty(ws.folder_order) || return ws
    mkpath(pdfRecentsRoot(sess))
    addWorkspaceFolder!(String(sess.id), pdfRecentsRoot(sess); name = "Recent PDFs")
    return ws
end

function _pdfThumbMap(sess::PDFSession)
    out = lock(PDF_THUMBNAIL_LOCK) do
        copy(PDF_THUMBNAILS)
    end
    for item in _pdfRecentIndex(sess)
        name = String(get(item, "name", ""))
        path = String(get(item, "path", ""))
        thumb = String(get(item, "thumb", ""))
        isempty(thumb) && continue
        isempty(name) || (out[name] = thumb)
        isempty(path) || (out[path] = thumb)
    end
    return out
end

function _withPdfThumbs(entry, thumbs::Dict{String,String} = PDF_THUMBNAILS)
    name = String(get(entry, :name, ""))
    path = String(get(entry, :path, ""))
    thumb = get(thumbs, name, "")
    isempty(thumb) && (thumb = get(thumbs, path, ""))
    children = [ _withPdfThumbs(child) for child in get(entry, :children, Any[]) ]
    entryType = String(get(entry, :type, ""))
    isempty(entryType) && (entryType = isempty(children) ? "file" : "directory")
    base = (name = get(entry, :name, ""), path = get(entry, :path, ""),
            relative = get(entry, :relative, ""), type = entryType,
            children = children)
    isempty(thumb) ? base : merge(base, (; thumbnail = thumb))
end

workspaceUIStateView(session_id::AbstractString = "") = begin
    sess = sessionForId(String(session_id))
    state = workspaceUIState(session_id)
    if sess isa PDFSession
        merge(state, (; kind = "pdf-recents"))
    elseif sess isa TypstSession
        merge(state, (; kind = "typst-project"))
    else
        state
    end
end

workspaceFilesUIView(session_id::AbstractString = "", folder_id::AbstractString = "") = begin
    sess = sessionForId(String(session_id))
    if sess isa PDFSession
        res = workspaceFilesUI(session_id, folder_id)
        thumbs = _pdfThumbMap(sess)
        merge(res, (; kind = "pdf-recents",
                    tree = [_withPdfThumbs(e, thumbs) for e in res.tree]))
    elseif sess isa TypstSession
        merge(workspaceFilesUI(session_id, folder_id), (; kind = "typst-project"))
    else
        workspaceFilesUIRemote(session_id, folder_id)
    end
end

"One-line recent-PDF context for the PDF agent prompt."
function pdfRecentContext(sess::PDFSession)::String
    items = _pdfRecentIndex(sess)
    isempty(items) && return ""
    names = String[String(get(item, "name", "")) for item in items]
    return "RECENT PDFs: " * join(filter(!isempty, names), ", ")
end
