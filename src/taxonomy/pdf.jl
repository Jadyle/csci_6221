using Poppler_jll: pdftotext

export PDFExtractionError, extract_pdf_text

struct PDFExtractionError <: Exception
    path::String
    message::String
end

function Base.showerror(io::IO, error::PDFExtractionError)
    print(io, "could not extract text from PDF '", error.path, "': ", error.message)
end

# pdftotext does not always place running headers and page numbers at a page's
# edge, so they are recognized by repetition across pages instead of position.
const _MIN_REPEATED_PAGES = 3
const _MIN_REPEATED_FRACTION = 1 / 3

_line_key(line::AbstractString) = replace(strip(line), r"\d+" => "#")
_page_number(line::AbstractString) =
    (m = match(r"^\s*(\d{1,5})\s*$", line)) === nothing ? nothing : parse(Int, m[1])

# A standalone number is a page number when (number - page index) matches an
# offset shared by several pages, e.g. a journal article printed on pages 629-647.
function _page_number_offset(pages)
    counts = Dict{Int,Int}()
    for (index, lines) in enumerate(pages)
        offsets = unique(n - index for n in filter(!isnothing, _page_number.(lines)))
        for offset in offsets
            counts[offset] = get(counts, offset, 0) + 1
        end
    end
    isempty(counts) && return nothing
    offset, count = argmax(last, counts)
    return count >= _MIN_REPEATED_PAGES ? offset : nothing
end

# Lines containing letters that recur on many pages: journal titles, author names.
function _running_headers(pages)
    counts = Dict{String,Int}()
    for lines in pages
        for key in unique(_line_key(line) for line in lines if occursin(r"\p{L}", line))
            counts[key] = get(counts, key, 0) + 1
        end
    end
    threshold = max(_MIN_REPEATED_PAGES, ceil(Int, _MIN_REPEATED_FRACTION * length(pages)))
    return Set(key for (key, count) in counts if count >= threshold)
end

"""
    clean_pdf_text(raw) -> String

Make text produced by `pdftotext` readable: remove page numbers and running
headers/footers repeated across pages, strip trailing whitespace, and collapse
runs of blank lines. Page breaks (form feeds) become blank lines.
"""
function clean_pdf_text(raw::AbstractString)
    pages = [split(page, '\n') for page in split(raw, '\f')]
    offset = _page_number_offset(pages)
    headers = _running_headers(pages)

    function is_noise(line, page_index)
        number = _page_number(line)
        number !== nothing && offset !== nothing && number - page_index == offset && return true
        return occursin(r"\p{L}", line) && _line_key(line) in headers
    end

    cleaned_pages = String[]
    for (page_index, lines) in enumerate(pages)
        kept = [rstrip(line) for line in lines if !is_noise(line, page_index)]
        page = strip(join(kept, '\n'))
        isempty(page) || push!(cleaned_pages, page)
    end

    text = join(cleaned_pages, "\n\n")
    return replace(text, r"\n{3,}" => "\n\n")
end

"""
    extract_pdf_text(path; pages=nothing) -> String

Extract readable UTF-8 text from a PDF with Poppler's `pdftotext`, which follows
the reading order of multi-column layouts. `pages` restricts extraction to a
1-based page range, e.g. `1:14` to skip a paper's reference list. Text inside
figures that are stored as images is not recovered, and scanned PDFs without a
text layer raise a `PDFExtractionError` (they need OCR first).
"""
function extract_pdf_text(
    path::AbstractString;
    pages::Union{Nothing,AbstractUnitRange{<:Integer}}=nothing,
)
    isfile(path) || throw(ArgumentError("PDF file does not exist: '$path'"))
    arguments = ["-enc", "UTF-8"]
    if pages !== nothing
        (isempty(pages) || first(pages) < 1) &&
            throw(ArgumentError("pages must be a non-empty range of positive page numbers, got $pages"))
        append!(arguments, ["-f", string(first(pages)), "-l", string(last(pages))])
    end

    executable = pdftotext()
    # An absolute path cannot be mistaken for a command-line option.
    command = Cmd(`$executable $arguments $(abspath(path)) -`; env=executable.env)
    output = IOBuffer()
    errors = IOBuffer()
    process = run(pipeline(ignorestatus(command); stdout=output, stderr=errors))
    if !success(process)
        message = strip(String(take!(errors)))
        throw(PDFExtractionError(String(path), isempty(message) ?
            "pdftotext exited with code $(process.exitcode)" : message))
    end

    text = clean_pdf_text(String(take!(output)))
    isempty(strip(text)) && throw(PDFExtractionError(
        String(path),
        "no extractable text; the PDF may contain only scanned images and need OCR",
    ))
    return text
end
