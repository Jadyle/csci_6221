using Test

const LLM = TaxonomyOntologyConverter.LLM
const Template = TaxonomyOntologyConverter.Template

struct TestTaxonomy
    text::String
end

struct UnimplementedLLM <: LLM.AbstractLLM end

TaxonomyOntologyConverter.LLM.taxonomy_text(taxonomy::TestTaxonomy) = taxonomy.text

@testset "LLM extraction pipeline" begin
    response = """
    {
      "schema_version": "1.0",
      "concepts": [
        {
          "id": "tree",
          "name": "Tree",
          "labels": ["tree"],
          "description": "A woody perennial plant.",
          "parent": null,
          "metadata": {"source": "taxonomy"}
        },
        {
          "id": "forest",
          "name": "Forest",
          "labels": ["forest"],
          "description": "An area dominated by trees.",
          "parent": null,
          "metadata": {}
        }
      ],
      "relationships": [
        {
          "id": "grows-in",
          "name": "grows in",
          "source": "tree",
          "target": "forest",
          "description": null,
          "metadata": {}
        }
      ],
      "properties": [
        {
          "id": "height",
          "name": "height",
          "type": "number",
          "description": "Typical height.",
          "domain": "tree",
          "metadata": {}
        }
      ],
      "metadata": {"source": "mock"}
    }
    """
    mock = LLM.MockLLM(response)
    taxonomy = TestTaxonomy("A tree is a woody perennial plant. Trees grow in forests.")

    template = LLM.extract_template(mock, taxonomy)

    @test Template.is_valid(template)
    @test first(template.concepts).id == "tree"
    @test length(template.concepts) == 2
    @test only(template.relationships).target == "forest"
    @test only(template.properties).value_type == "number"
    @test length(mock.prompts) == 1
    @test occursin("JSON", only(mock.prompts))
    @test occursin("concepts/classes", only(mock.prompts))
    @test occursin("parent-child", only(mock.prompts))
    @test occursin("properties", only(mock.prompts))
    @test occursin("Taxonomy input (JSON data)", only(mock.prompts))
    @test occursin("A tree is a woody perennial plant.", only(mock.prompts))
    @test occursin("no Markdown, code fence, commentary, or OWL", only(mock.prompts))
end

@testset "LLM extraction rejects invalid output" begin
    invalid_template = """{"concepts":[{"id":"unknown"}]}"""
    mock = LLM.MockLLM(invalid_template)

    error = try
        LLM.extract_template(mock, "A taxonomy.")
        nothing
    catch error
        error
    end

    @test error isa LLM.ExtractionValidationError
    @test :missing_label in getfield.(error.issues, :code)
end

@testset "LLM provider and taxonomy interfaces" begin
    @test LLM.taxonomy_text("raw taxonomy") == "raw taxonomy"
    @test_throws ArgumentError LLM.taxonomy_text(123)

    @test_throws ArgumentError LLM.complete(UnimplementedLLM(), "prompt")
end

@testset "LLM extraction rejects malformed JSON" begin
    @test_throws LLM.ExtractionResponseError LLM.extract_template(
        LLM.MockLLM("not JSON"),
        "A taxonomy.",
    )
end

@testset "Locating the taxonomy a document presents" begin
    LLMm = TaxonomyOntologyConverter.LLM
    paper = TaxonomyOntologyConverter.Taxonomy.ParsedTaxonomy("paper.pdf", :pdf,
        "Methodology: we reviewed 99 articles. Fig. 4 shows a taxonomy of privacy concerns with general and specific concerns.")
    locate_prompt = LLMm.build_location_prompt(paper; focus="privacy concerns")
    extract_prompt = LLMm.build_extraction_prompt(paper)
    # Both prompts begin with the same preamble and document, so servers can reuse it.
    shared = LLMm._document_block(paper)
    @test startswith(locate_prompt, shared)
    @test startswith(extract_prompt, shared)
    @test occursin("Fig. 4 shows a taxonomy", shared)
    @test occursin("identify the taxonomy", locate_prompt)
    @test occursin("The user is looking for the taxonomy about: \"privacy concerns\"", locate_prompt)
    @test occursin("not the document itself", extract_prompt)

    answer = """Sure! {"found": true, "title": "Taxonomy of privacy concerns", "subject": "consumer privacy concerns",
        "location": "Fig. 4", "top_level_categories": ["General privacy concerns", " Specific privacy concerns ", ""],
        "notes": null} Hope this helps."""
    target = LLMm.parse_taxonomy_target(answer)
    @test target.title == "Taxonomy of privacy concerns"
    @test target.location == "Fig. 4"
    @test target.categories == ["General privacy concerns", "Specific privacy concerns"]
    @test target.notes === nothing
    @test occursin("top-level", sprint(show, MIME("text/plain"), target))

    targeted = LLMm.build_extraction_prompt(paper; target=target, focus="  " * "x"^400)
    @test occursin("TARGET TAXONOMY", targeted)
    @test occursin("- Title: Taxonomy of privacy concerns", targeted)
    @test occursin("- Top-level categories: General privacy concerns; Specific privacy concerns", targeted)
    @test occursin("\"" * "x"^300 * "\"", targeted)  # focus is trimmed to 300 characters
    @test !occursin("TARGET TAXONOMY", LLMm.build_extraction_prompt(paper))

    not_found = try LLMm.parse_taxonomy_target("""{"found": false, "notes": "a recipe"}"""); nothing catch e; e end
    @test not_found isa LLMm.TaxonomyNotFoundError
    @test occursin("a recipe", sprint(showerror, not_found))
    @test_throws LLMm.ExtractionResponseError LLMm.parse_taxonomy_target("no idea")
    @test_throws LLMm.ExtractionResponseError LLMm.parse_taxonomy_target("""{"found": true}""")
    @test LLMm.locate_taxonomy(LLMm.MockLLM(answer), paper).subject == "consumer privacy concerns"

    cycling = LLMm.MockLLM(["one", "two"])
    @test [LLMm.complete(cycling, "p") for _ in 1:3] == ["one", "two", "one"]
    @test_throws ArgumentError LLMm.MockLLM(String[])
end
