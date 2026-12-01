# Convert a PDF to cleaned, readable text so you can inspect what the LLM will
# receive before running a conversion.
#
#   julia --project=. examples/pdf_to_text.jl paper.pdf [first_page last_page]
#
# Writes data/intermediate/<pdf name>.txt and prints its path.
using TaxonomyOntologyConverter

const Taxonomy = TaxonomyOntologyConverter.Taxonomy
const ProjectRoot = normpath(joinpath(@__DIR__, ".."))

length(ARGS) in (1, 3) ||
    error("usage: julia --project=. examples/pdf_to_text.jl <file.pdf> [first_page last_page]")
pdf_path = ARGS[1]
pages = length(ARGS) == 3 ? (parse(Int, ARGS[2]):parse(Int, ARGS[3])) : nothing

text = Taxonomy.extract_pdf_text(pdf_path; pages=pages)
output_path = joinpath(
    ProjectRoot, "data", "intermediate", splitext(basename(pdf_path))[1] * ".txt",
)
write(output_path, text)
println("Extracted ", length(text), " characters to: ", output_path)
