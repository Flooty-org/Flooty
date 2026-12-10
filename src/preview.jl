function preview_kind(path::AbstractString)
    ext = lowercase(splitext(String(path))[2])
    ext == ".pdf" && return :pdf
    ext == ".typ" && return :typst
    ext in (".md", ".markdown", ".mdown", ".mkd") && return :markdown
    ext in (".png", ".jpg", ".jpeg", ".gif", ".webp", ".bmp", ".svg") && return :image
    return :text
end

function register_preview_ui_bindings!(bridge)
    FlootyAbstract.web_bind!(bridge, "flootyPreviewKind", function (args)
        payload = _workspace_ui_args(args)
        path = _workspace_ui_str(payload, :path, _workspace_ui_str(payload, "path"))
        JSON.json(Dict("success" => true, "kind" => String(preview_kind(path))))
    end)
    return bridge
end