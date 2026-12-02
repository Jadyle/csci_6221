export TaxonomyTarget, TaxonomyNotFoundError, build_location_prompt, parse_taxonomy_target,
       locate_taxonomy

"""
The taxonomy a document presents, as identified by `locate_taxonomy` before
extraction: its title, the subject it classifies, where the document describes
it, its top-level categories, and anything easy to miss.
"""
struct TaxonomyTarget
    title::Union{Nothing,String}
    subject::Union{Nothing,String}
    location::Union{Nothing,String}
    categories::Vector{String}
    notes::Union{Nothing,String}
end

"""
Raised when the model reports that the document presents no taxonomy.
"""
struct TaxonomyNotFoundError <: Exception
    explanation::String
end

Base.showerror(io::IO, error::TaxonomyNotFoundError) = print(io,
    "no taxonomy was found in the document", isempty(error.explanation) ? "" : " ($(error.explanation))",
    ". If it contains one, describe it in \"Taxonomy to extract\" and try again")

const LOCATION_INSTRUCTIONS = """
TASK: identify the taxonomy in the document above. Do not extract it yet.
""" * _WHAT_A_TAXONOMY_IS * """
Find the taxonomy the document is or presents. When a paper presents its own taxonomy, choose
that one, typically the one named in its title, abstract, or a figure. Include categories the
authors add to the taxonomy as proposals (for example themes suggested for future research) when
the taxonomy includes them.

Return exactly one JSON object and no Markdown, code fence, or commentary:
{
  "found": true,
  "title": "the taxonomy's name as the document gives it, or a short descriptive name",
  "subject": "what the taxonomy classifies",
  "location": "where the document describes it, such as a section, figure, or table",
  "top_level_categories": ["each first-level category of the taxonomy, using the document's wording"],
  "notes": "anything about the taxonomy's structure that is easy to miss, or null"
}
If the document neither is nor presents a taxonomy, return {"found": false, "notes": "why"}.
"""

"""
    build_location_prompt(taxonomy; focus=nothing)

Prompt asking the model which taxonomy the document is or presents. It shares
its beginning with `build_extraction_prompt`, so servers can reuse the work of
reading the document for the extraction that follows.
"""
function build_location_prompt(taxonomy; focus=nothing)
    focus = _clean_focus(focus)
    hint = focus === nothing ? "" :
        "\nThe user is looking for the taxonomy about: \"$focus\". Identify that taxonomy.\n"
    return string(_document_block(taxonomy), LOCATION_INSTRUCTIONS, hint)
end

_text_or_nothing(value) =
    value isa AbstractString && !isempty(strip(value)) && lowercase(strip(value)) != "null" ?
    String(strip(value)) : nothing

"""
    parse_taxonomy_target(response) -> TaxonomyTarget

Read the model's answer to `build_location_prompt`. Throws `TaxonomyNotFoundError`
when the model reports no taxonomy, and `ExtractionResponseError` when the answer
is not the expected JSON object.
"""
function parse_taxonomy_target(response::AbstractString)
    fenced = match(r"^\s*```[A-Za-z]*[ \t]*\r?\n(.*)\r?\n```\s*$"s, response)
    content = fenced === nothing ? response : fenced[1]
    first_brace, last_brace = findfirst('{', content), findlast('}', content)
    (first_brace === nothing || last_brace === nothing || last_brace < first_brace) &&
        throw(ExtractionResponseError(ArgumentError("the answer contains no JSON object")))
    parsed = try
        JSON.parse(content[first_brace:last_brace])
    catch error
        error isa InterruptException && rethrow()
        throw(ExtractionResponseError(error))
    end
    parsed isa AbstractDict ||
        throw(ExtractionResponseError(ArgumentError("the answer is not a JSON object")))
    if get(parsed, "found", true) === false
        throw(TaxonomyNotFoundError(something(_text_or_nothing(get(parsed, "notes", nothing)), "")))
    end
    raw_categories = get(parsed, "top_level_categories", [])
    categories = raw_categories isa AbstractVector ?
        String[strip(c) for c in raw_categories if c isa AbstractString && !isempty(strip(c))] : String[]
    target = TaxonomyTarget(
        _text_or_nothing(get(parsed, "title", nothing)),
        _text_or_nothing(get(parsed, "subject", nothing)),
        _text_or_nothing(get(parsed, "location", nothing)),
        categories,
        _text_or_nothing(get(parsed, "notes", nothing)),
    )
    (target.title === nothing && target.subject === nothing && isempty(target.categories)) &&
        throw(ExtractionResponseError(ArgumentError("the answer does not describe a taxonomy")))
    return target
end

"""
    locate_taxonomy(llm, taxonomy; focus=nothing) -> TaxonomyTarget

Ask the model which taxonomy the document is or presents, so that extraction can
be limited to it instead of covering everything the document discusses.
"""
function locate_taxonomy(llm::AbstractLLM, taxonomy; focus=nothing)
    response = complete(llm, build_location_prompt(taxonomy; focus=focus))
    response isa AbstractString ||
        throw(ArgumentError("complete must return a string response, got $(typeof(response))"))
    return parse_taxonomy_target(response)
end

function Base.show(io::IO, ::MIME"text/plain", target::TaxonomyTarget)
    print(io, "TaxonomyTarget: ", something(target.title, target.subject, "(untitled)"))
    target.location === nothing || print(io, " [", target.location, "]")
    isempty(target.categories) || print(io, "\n  top-level: ", join(target.categories, "; "))
end
