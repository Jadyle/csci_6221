# Convert a research paper PDF that describes a taxonomy into an OWL ontology.
#
#   julia --project=. examples/pdf_conversion.jl paper.pdf [first_page last_page]
#
# The PDF is converted to readable text and sent to the LLM in the extraction
# prompt. This offline example uses MockLLM with a hand-written response for
# Bandara et al. (2020), "Privacy concerns in E-commerce: A taxonomy and a future
# research agenda"; replace it with a real LLM.AbstractLLM implementation to
# extract from other papers.
using TaxonomyOntologyConverter

const ProjectRoot = normpath(joinpath(@__DIR__, ".."))
const LLM = TaxonomyOntologyConverter.LLM

length(ARGS) in (1, 3) ||
    error("usage: julia --project=. examples/pdf_conversion.jl <file.pdf> [first_page last_page]")
pdf_path = ARGS[1]
pages = length(ARGS) == 3 ? (parse(Int, ARGS[2]):parse(Int, ARGS[3])) : nothing

response_path = joinpath(@__DIR__, "privacy-paper-extraction.json")
output_path = joinpath(
    ProjectRoot, "data", "output", splitext(basename(pdf_path))[1] * ".owl",
)

mock_llm = LLM.MockLLM(read(response_path, String))
result = convert_taxonomy(pdf_path; llm=mock_llm, output_path=output_path, pages=pages)

println("Extracted ", length(result.taxonomy.content), " characters of text from the PDF")
println("Prompt sent to the LLM: ", length(only(mock_llm.prompts)), " characters")
println("Ontology: ", length(result.ontology.classes), " classes, ",
        length(result.ontology.object_properties), " object properties")
println("OWL ontology written to: ", result.output_path)
