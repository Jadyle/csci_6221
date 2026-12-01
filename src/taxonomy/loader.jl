export TaxonomyDocument, load_taxonomy

struct TaxonomyDocument
    path::String
    content::String
    format::Symbol
end

const _TAXONOMY_FORMATS = Dict(
    ".json" => :json,
    ".csv" => :csv,
    ".html" => :html,
    ".htm" => :html,
    ".md" => :markdown,
    ".markdown" => :markdown,
    ".xml" => :xml,
    ".txt" => :text,
    ".pdf" => :pdf,
)

function _taxonomy_format(path::AbstractString)
    extension = lowercase(splitext(path)[2])
    return get(_TAXONOMY_FORMATS, extension, :text)
end

"""
    load_taxonomy(path; pages=nothing) -> TaxonomyDocument

Read taxonomy input as text while recording its source path and detected
format. PDF files are converted to readable text with `extract_pdf_text`;
`pages` optionally limits a PDF to a page range (it is rejected for other
formats). Format-specific interpretation is handled by `parse_taxonomy`.
"""
function load_taxonomy(
    path::AbstractString;
    pages::Union{Nothing,AbstractUnitRange{<:Integer}}=nothing,
)
    source_path = String(path)
    isempty(strip(source_path)) &&
        throw(ArgumentError("taxonomy input path must not be empty"))
    isfile(source_path) ||
        throw(ArgumentError("taxonomy input file does not exist: '$source_path'"))
    format = _taxonomy_format(source_path)
    if format == :pdf
        content = extract_pdf_text(source_path; pages=pages)
    else
        pages === nothing ||
            throw(ArgumentError("pages can only be used with PDF input, got '$source_path'"))
        content = read(source_path, String)
    end
    return TaxonomyDocument(source_path, content, format)
end
