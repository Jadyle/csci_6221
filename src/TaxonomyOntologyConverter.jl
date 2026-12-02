module TaxonomyOntologyConverter

export hello, Taxonomy, Template, LLM, Ontology, Enrichment, Utils

hello() = "Hello from TaxonomyOntologyConverter!"

module Taxonomy
include("taxonomy/pdf.jl")
include("taxonomy/loader.jl")
include("taxonomy/parser.jl")
include("taxonomy/validator.jl")
end

module Template
using JSON

include("template/schema.jl")
include("template/validation.jl")
include("template/serialization.jl")
include("template/repair.jl")
end

module LLM
using JSON
import ..Taxonomy
using ..Template: IntermediateTemplate, Concept, ObjectRelationship, ValidationIssue, from_json, validate

include("llm/prompting.jl")
include("llm/extraction.jl")
include("llm/locate.jl")
include("llm/staged.jl")
include("llm/claude.jl")
include("llm/local.jl")
end

module Ontology
using JSON
using RDF
using EzXML
import ..Template

include("ontology/model.jl")
include("ontology/classes.jl")
include("ontology/properties.jl")
include("ontology/restrictions.jl")
include("ontology/relationships.jl")
include("ontology/generator.jl")
include("ontology/serialization.jl")
end

module Enrichment
using JSON
import ..LLM: AbstractLLM, complete
import ..Ontology
include("enrichment/manual.jl")
include("enrichment/llm.jl")
end

module Utils
include("utils/logging.jl")
include("utils/configuration.jl")
end

include("pipeline.jl")
include("interface/server.jl")

end
