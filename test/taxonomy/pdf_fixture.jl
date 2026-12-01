# Builds small, valid PDFs for tests so no binary fixture is committed.
# Each page is a vector of lines drawn top-down in Helvetica.

function _pdf_escape(text::AbstractString)
    return replace(text, "\\" => "\\\\", "(" => "\\(", ")" => "\\)")
end

function write_test_pdf(path::AbstractString, pages::Vector{Vector{String}})
    page_count = length(pages)
    font_id = 3 + 2 * page_count
    objects = String[
        "<< /Type /Catalog /Pages 2 0 R >>",
        "<< /Type /Pages /Kids [" *
        join(["$(3 + 2 * (i - 1)) 0 R" for i in 1:page_count], " ") *
        "] /Count $page_count >>",
    ]
    for (i, lines) in enumerate(pages)
        content_id = 4 + 2 * (i - 1)
        push!(objects,
            "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] " *
            "/Resources << /Font << /F1 $font_id 0 R >> >> /Contents $content_id 0 R >>")
        stream = "BT /F1 12 Tf 14 TL 72 740 Td " *
            join(["($(_pdf_escape(line))) Tj T*" for line in lines], " ") * " ET"
        push!(objects, "<< /Length $(sizeof(stream)) >>\nstream\n$stream\nendstream")
    end
    push!(objects, "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>")

    io = IOBuffer()
    print(io, "%PDF-1.4\n")
    offsets = Int[]
    for (id, body) in enumerate(objects)
        push!(offsets, position(io))
        print(io, "$id 0 obj\n$body\nendobj\n")
    end
    xref = position(io)
    print(io, "xref\n0 $(length(objects) + 1)\n0000000000 65535 f \n")
    for offset in offsets
        print(io, lpad(offset, 10, '0'), " 00000 n \n")
    end
    print(io, "trailer\n<< /Size $(length(objects) + 1) /Root 1 0 R >>\nstartxref\n$xref\n%%EOF\n")
    write(path, take!(io))
    return path
end

const TEST_PDF_PAGES = [
    ["Journal of Testing", "Privacy concerns", "  General privacy concerns", "101"],
    ["Journal of Testing", "  Specific privacy concerns", "    Trust (relationship)", "102"],
    ["Journal of Testing", "    Information control", "103"],
]
