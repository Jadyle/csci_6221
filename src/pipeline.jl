export ConversionResult, ConversionError, TemplateValidationError, convert_taxonomy

struct ConversionResult
    taxonomy::Taxonomy.ParsedTaxonomy
    template::Template.IntermediateTemplate
    ontology::Ontology.OntologyModel
    output_path::String
    repairs::Vector{String}
    target::Union{Nothing,LLM.TaxonomyTarget}
end

const DEFAULT_IRI_BASE = "https://example.org/taxonomy-ontology-converter/"

function _default_ontology_iri(path::AbstractString)
    slug = strip(replace(lowercase(splitext(basename(path))[1]), r"[^a-z0-9]+" => "-"), '-')
    return DEFAULT_IRI_BASE * (isempty(slug) ? "ontology" : slug)
end

struct ConversionError <: Exception
    stage::Symbol
    cause::Exception
end

function Base.showerror(io::IO, error::ConversionError)
    print(io, "taxonomy-to-ontology conversion failed during ", error.stage, ": ")
    showerror(io, error.cause)
end

struct TemplateValidationError <: Exception
    issues::Vector{Template.ValidationIssue}
end

function Base.showerror(io::IO, error::TemplateValidationError)
    print(io, "intermediate template failed validation:")
    for issue in error.issues
        print(io, "\n- ", issue.path, " [", issue.code, "]: ", issue.message)
    end
end

function _conversion_stage(operation::Function, stage::Symbol)
    try
        return operation()
    catch error
        error isa InterruptException && rethrow()
        error isa ConversionError && rethrow()
        throw(ConversionError(stage, error))
    end
end

"""
    convert_taxonomy(taxonomy_path; llm=nothing, output_path="ontology.owl", pages=nothing,
                     repair=false, locate=false, focus=nothing, extraction=:single, progress=nothing)

Load and parse taxonomy input, extract and validate an intermediate template,
generate and validate an ontology, then write RDF/XML to `output_path`.
Returns a `ConversionResult` containing the parsed input, template, ontology,
and exported file path. An LLM implementation is required for extraction.
For PDF input, `pages` optionally restricts text extraction to a page range.

With `locate = true`, the model is first asked which taxonomy the document
presents (`LLM.locate_taxonomy`), and extraction is then limited to that
taxonomy instead of everything the document discusses; the result's `target`
describes it. Use this for papers and other prose. `focus` is an optional
description of the taxonomy wanted, for documents that contain several.

`extraction = :staged` splits extraction into several short questions after
locating the taxonomy (its hierarchy, then each category, then relationships)
and assembles the template in Julia; this suits small local models better than
one large request. It implies `locate = true`. `progress`, if given, is called
with a short description of each step.

With `repair = true`, common structural mistakes in the model's answer are fixed
with `Template.repair` before validation, and the changes are listed in the
result's `repairs`; useful for small local models. When the template has no
`iri` in its metadata, one is derived from the input file name so that local
identifiers can be written as IRIs.
"""
function convert_taxonomy(
    taxonomy_path::AbstractString;
    llm=nothing,
    output_path::AbstractString="ontology.owl",
    pages::Union{Nothing,AbstractUnitRange{<:Integer}}=nothing,
    repair::Bool=false,
    locate::Bool=false,
    focus::Union{Nothing,AbstractString}=nothing,
    extraction::Symbol=:single,
    progress=nothing,
)
    extraction in (:single, :staged) ||
        throw(ArgumentError("extraction must be :single or :staged, got :$extraction"))
    report(message) = progress === nothing || progress(message)
    locate = locate || extraction == :staged
    report("Reading the document")
    document = _conversion_stage(:input_loading) do
        Taxonomy.load_taxonomy(taxonomy_path; pages=pages)
    end

    taxonomy = _conversion_stage(:taxonomy_parsing) do
        Taxonomy.parse_taxonomy(document)
    end

    _conversion_stage(:taxonomy_validation) do
        issues = Taxonomy.validate_taxonomy(taxonomy)
        isempty(issues) || throw(Taxonomy.TaxonomyValidationError(issues))
    end

    target = nothing
    if locate
        report("Identifying the taxonomy the document presents")
        target = _conversion_stage(:taxonomy_location) do
            llm isa LLM.AbstractLLM || throw(ArgumentError(
                "an LLM provider is required; pass an instance implementing LLM.AbstractLLM",
            ))
            try
                LLM.locate_taxonomy(llm, taxonomy; focus=focus)
            catch error
                # An unreadable answer is not fatal: extract from the whole document.
                error isa LLM.ExtractionResponseError || rethrow()
                nothing
            end
        end
    end
    location_note = locate && target === nothing ?
        ["could not read the model's answer about which taxonomy the document presents; " *
         "extracted from the whole document instead"] : String[]

    staged_notes = String[]
    template = _conversion_stage(:llm_extraction) do
        if extraction == :staged && target !== nothing
            staged, notes = LLM.staged_extraction(llm, taxonomy, target; progress=report)
            append!(staged_notes, notes)
            return staged
        end
        report("Extracting the taxonomy")
        llm isa LLM.AbstractLLM || throw(ArgumentError(
            "an LLM provider is required; pass an instance implementing LLM.AbstractLLM",
        ))
        prompt = LLM.build_extraction_prompt(taxonomy; target=target, focus=focus)
        response = LLM.complete(llm, prompt)
        response isa AbstractString ||
            throw(ArgumentError("LLM complete must return a string response"))
        LLM.parse_template_response(response)
    end

    repairs = vcat(location_note, staged_notes)
    if repair
        template, repair_notes = _conversion_stage(:template_repair) do
            Template.repair(template)
        end
        append!(repairs, repair_notes)
    end
    if !(get(template.metadata, "iri", nothing) isa AbstractString) ||
       isempty(strip(template.metadata["iri"]))
        template.metadata["iri"] = _default_ontology_iri(taxonomy_path)
    end
    if target !== nothing && target.title !== nothing && !haskey(template.metadata, "label") &&
       !haskey(template.metadata, "labels")
        template.metadata["label"] = target.title
    end

    _conversion_stage(:template_validation) do
        issues = Template.validate(template)
        isempty(issues) || throw(TemplateValidationError(issues))
    end

    report("Building the ontology")
    ontology = _conversion_stage(:ontology_generation) do
        Ontology.generate_ontology(template)
    end

    _conversion_stage(:ontology_validation) do
        issues = Ontology.validate(ontology)
        isempty(issues) || throw(Ontology.OntologyGenerationError(issues))
    end

    saved_path = _conversion_stage(:owl_serialization) do
        Ontology.save_ontology(ontology, output_path)
    end

    return ConversionResult(taxonomy, template, ontology, saved_path, repairs, target)
end
