using Test
using RDF

const Pipeline = TaxonomyOntologyConverter
const LLM = TaxonomyOntologyConverter.LLM

@testset "End-to-end taxonomy-to-ontology conversion" begin
    extraction_response = """
    {
      "schema_version": "1.0",
      "concepts": [
        {
          "id": "ai",
          "name": "Artificial Intelligence",
          "labels": ["AI"],
          "description": "The study of intelligent systems.",
          "parent": null,
          "metadata": {}
        },
        {
          "id": "machine-learning",
          "name": "Machine Learning",
          "labels": [],
          "description": "A field within artificial intelligence.",
          "parent": "ai",
          "metadata": {}
        },
        {
          "id": "deep-learning",
          "name": "Deep Learning",
          "labels": [],
          "description": "A subfield of machine learning.",
          "parent": "machine-learning",
          "metadata": {}
        }
      ],
      "relationships": [],
      "properties": [],
      "metadata": {
        "iri": "https://example.org/pipeline-ai",
        "version": "1.0"
      }
    }
    """
    llm = LLM.MockLLM(extraction_response)

    mktempdir() do directory
        output_path = joinpath(directory, "nested", "ontology.owl")
        input_path = joinpath(dirname(@__DIR__), "..", "data", "input", "example-taxonomy.txt")
        result = Pipeline.convert_taxonomy(
            input_path;
            llm=llm,
            output_path=output_path,
        )

        @test result isa Pipeline.ConversionResult
        @test result.taxonomy.format == :text
        @test length(result.template.concepts) == 3
        @test result.ontology.classes["deep-learning"].superclasses ==
            Set(["machine-learning"])
        @test result.output_path == output_path
        @test isfile(output_path)
        @test occursin("Input format: text", only(llm.prompts))

        graph = open(output_path, "r") do io
            read(io, :rdfxml, RDF.Graph)
        end
        base = "https://example.org/pipeline-ai#"
        @test RDF.Triple(
            RDF.IRI(base * "deep-learning"),
            RDF.IRI("http://www.w3.org/2000/01/rdf-schema#subClassOf"),
            RDF.IRI(base * "machine-learning"),
        ) in graph
    end
end

@testset "Pipeline reports stage-specific failures" begin
    taxonomy_path = joinpath(dirname(@__DIR__), "..", "data", "input", "example-taxonomy.txt")
    missing_provider = try
        Pipeline.convert_taxonomy(taxonomy_path)
        nothing
    catch error
        error
    end
    @test missing_provider isa Pipeline.ConversionError
    @test missing_provider.stage == :llm_extraction
    @test occursin("LLM provider is required", sprint(showerror, missing_provider))

    invalid_template_llm = LLM.MockLLM(
        """{"schema_version":"1.0","concepts":[{"id":"missing-label"}],"relationships":[],"properties":[],"metadata":{}}""",
    )
    invalid_template = try
        Pipeline.convert_taxonomy(taxonomy_path; llm=invalid_template_llm)
        nothing
    catch error
        error
    end
    @test invalid_template isa Pipeline.ConversionError
    @test invalid_template.stage == :template_validation
    @test occursin("concept must have a name", sprint(showerror, invalid_template))

    malformed_template_llm = LLM.MockLLM("{bad-json")
    malformed_template = try
        Pipeline.convert_taxonomy(taxonomy_path; llm=malformed_template_llm)
        nothing
    catch error
        error
    end
    @test malformed_template isa Pipeline.ConversionError
    @test malformed_template.stage == :llm_extraction
    @test occursin("not a valid intermediate-template JSON", sprint(showerror, malformed_template))

    mktempdir() do directory
        invalid_json_path = joinpath(directory, "taxonomy.json")
        write(invalid_json_path, "{invalid")
        parse_error_llm = LLM.MockLLM("{}")
        parse_error = try
            Pipeline.convert_taxonomy(invalid_json_path; llm=parse_error_llm)
            nothing
        catch error
            error
        end
        @test parse_error isa Pipeline.ConversionError
        @test parse_error.stage == :taxonomy_parsing
        @test isempty(parse_error_llm.prompts)
    end
end

@testset "PDF input runs through the pipeline" begin
    isdefined(Main, :write_test_pdf) ||
        include(joinpath(dirname(@__DIR__), "taxonomy", "pdf_fixture.jl"))
    response = """
    {"schema_version":"1.0",
     "concepts":[
       {"id":"privacy-concerns","name":"Privacy concerns","labels":[],"description":null,"parent":null,"metadata":{}},
       {"id":"general","name":"General privacy concerns","labels":[],"description":null,"parent":"privacy-concerns","metadata":{}}],
     "relationships":[],"properties":[],
     "metadata":{"iri":"https://example.org/pdf-test"}}
    """
    mktempdir() do directory
        pdf_path = write_test_pdf(joinpath(directory, "paper.pdf"), TEST_PDF_PAGES)
        llm = LLM.MockLLM(response)
        result = Pipeline.convert_taxonomy(
            pdf_path; llm=llm, output_path=joinpath(directory, "out.owl"), pages=1:2,
        )
        @test result.taxonomy.format == :pdf
        @test isfile(result.output_path)
        prompt = only(llm.prompts)
        @test occursin("Input format: pdf (plain text extracted from a PDF", prompt)
        @test occursin("Specific privacy concerns", prompt)
        @test !occursin("Information control", prompt)  # page 3 excluded

        bad_pdf = joinpath(directory, "bad.pdf")
        write(bad_pdf, "not a pdf")
        error = try
            Pipeline.convert_taxonomy(bad_pdf; llm=LLM.MockLLM("{}"))
            nothing
        catch caught
            caught
        end
        @test error isa Pipeline.ConversionError
        @test error.stage == :input_loading
    end
end

@testset "Pipeline defaults the IRI, maps datatypes, and can repair" begin
    response = """
    {"schema_version":"1.0",
     "concepts":[{"id":"root","name":"Root","labels":[],"description":null,"parent":null,"metadata":{}},
                 {"id":"child","name":"Child","labels":[],"description":null,"parent":"Root","metadata":{}}],
     "relationships":[],
     "properties":[{"id":"size","name":"size","type":"integer","description":null,"domain":"child","metadata":{}}],
     "metadata":{}}
    """
    mktempdir() do directory
        input = joinpath(directory, "My Taxonomy.txt")
        write(input, "Root\n  Child\n")
        strict = try
            Pipeline.convert_taxonomy(input; llm=LLM.MockLLM(response), output_path=joinpath(directory, "a.owl"))
            nothing
        catch error
            error
        end
        @test strict isa Pipeline.ConversionError
        @test strict.stage == :template_validation

        result = Pipeline.convert_taxonomy(input; llm=LLM.MockLLM(response),
                                           output_path=joinpath(directory, "b.owl"), repair=true)
        @test result.template.metadata["iri"] == "https://example.org/taxonomy-ontology-converter/my-taxonomy"
        @test any(note -> occursin("resolved to 'root'", note), result.repairs)
        owl = read(result.output_path, String)
        @test occursin("https://example.org/taxonomy-ontology-converter/my-taxonomy#child", owl)
        @test occursin("http://www.w3.org/2001/XMLSchema#integer", owl)
    end
end

@testset "Pipeline extracts only the taxonomy a document presents" begin
    location = """{"found": true, "title": "Taxonomy of trees", "subject": "trees",
                   "location": "Figure 1", "top_level_categories": ["Broadleaf"], "notes": null}"""
    extraction = """
    {"schema_version":"1.0",
     "concepts":[{"id":"tree","name":"Tree","labels":[],"description":null,"parent":null,"metadata":{}},
                 {"id":"broadleaf","name":"Broadleaf","labels":[],"description":null,"parent":"tree","metadata":{}}],
     "relationships":[],"properties":[],"metadata":{}}
    """
    mktempdir() do directory
        input = joinpath(directory, "paper.txt")
        write(input, "We surveyed foresters (n=40). Figure 1: a taxonomy of trees.")

        llm = LLM.MockLLM([location, extraction])
        result = Pipeline.convert_taxonomy(input; llm=llm, output_path=joinpath(directory, "a.owl"),
                                           locate=true, focus="trees")
        @test result.target.title == "Taxonomy of trees"
        @test length(llm.prompts) == 2
        @test occursin("identify the taxonomy", llm.prompts[1])
        @test occursin("- Title: Taxonomy of trees", llm.prompts[2])
        @test occursin("taxonomy about: \"trees\"", llm.prompts[2])
        @test result.template.metadata["label"] == "Taxonomy of trees"
        @test occursin("Taxonomy of trees", read(result.output_path, String))

        # An unreadable location answer falls back to the whole document.
        fallback = Pipeline.convert_taxonomy(input; llm=LLM.MockLLM(["no idea", extraction]),
                                             output_path=joinpath(directory, "b.owl"), locate=true)
        @test fallback.target === nothing
        @test any(note -> occursin("extracted from the whole document", note), fallback.repairs)

        missing_taxonomy = try
            Pipeline.convert_taxonomy(input; llm=LLM.MockLLM("""{"found": false, "notes": "none"}"""),
                                      output_path=joinpath(directory, "c.owl"), locate=true)
            nothing
        catch error
            error
        end
        @test missing_taxonomy isa Pipeline.ConversionError
        @test missing_taxonomy.stage == :taxonomy_location

        # Without locate, a single extraction prompt is sent, as before.
        plain = LLM.MockLLM(extraction)
        @test Pipeline.convert_taxonomy(input; llm=plain, output_path=joinpath(directory, "d.owl")).target === nothing
        @test length(plain.prompts) == 1
    end
end

@testset "Staged extraction in small steps" begin
    location = """{"found": true, "title": "Taxonomy of privacy concerns", "subject": "privacy concerns",
                   "location": "Fig. 4", "top_level_categories": ["General", "Specific"], "notes": null}"""
    structure = """Here you go: {"root": "Privacy concerns", "categories": [
        {"name": "General", "parent": "Privacy concerns", "evidence": "themes related to general concerns"},
        {"name": "Specific", "parent": "privacy concerns", "evidence": "themes on specific concerns"},
        {"name": "Trust", "parent": "Specific", "proposed": false, "evidence": "Theme 5"},
        {"name": "Situational determinants", "parent": "specific", "proposed": true, "evidence": "potential theme"},
        {"name": "Orphan", "parent": "Nowhere"}]}"""
    category_answers = [
        """{"definition": "Broad concerns.", "subcategories": [{"name": "Culture", "definition": "Shared beliefs."}, {"name": "Trust"}]}""",
        "I am not sure.",
        """{"definition": "Belief in the vendor.", "subcategories": []}""",
        """{"definition": "Psychological processes.", "subcategories": []}""",
        """{"definition": "Unplaced.", "subcategories": []}""",
    ]
    relationships = """{"relationships": [
        {"source": "Trust", "relationship": "reduces", "target": "Situational determinants", "evidence": "trust mitigates"},
        {"source": "Trust", "relationship": "reduces", "target": "situational determinants"},
        {"source": "Trust", "relationship": "affects", "target": "Weather"},
        {"source": "Specific", "relationship": "includes", "target": "Trust"}]}"""
    grouping = """{"groups": [{"name": "Specific", "members": ["Trust"]}]}"""  # already a category: ignored
    responses = [location, structure, grouping, category_answers..., relationships]

    mktempdir() do directory
        input = joinpath(directory, "paper.txt")
        write(input, "We surveyed 99 articles. Fig. 4 presents a taxonomy of privacy concerns.")
        llm = LLM.MockLLM(responses)
        steps = String[]
        result = Pipeline.convert_taxonomy(input; llm=llm, output_path=joinpath(directory, "s.owl"),
                                           extraction=:staged, progress=step -> push!(steps, step))
        @test length(llm.prompts) == length(responses)
        shared = LLM._document_block(result.taxonomy)
        @test all(prompt -> startswith(prompt, shared), llm.prompts)
        @test occursin("describe the hierarchy", llm.prompts[2])
        @test occursin("higher-level groups", llm.prompts[3])
        @test occursin("describe one category of this taxonomy: \"General\"", llm.prompts[4])
        @test occursin("- Situational determinants", last(llm.prompts))

        concepts = Dict(c.name => c for c in result.template.concepts)
        @test Set(keys(concepts)) ==
              Set(["Privacy concerns", "General", "Specific", "Trust", "Situational determinants", "Orphan", "Culture"])
        id(name) = concepts[name].id
        @test concepts["Privacy concerns"].parent === nothing
        @test concepts["Specific"].parent == id("Privacy concerns")
        @test concepts["Trust"].parent == id("Specific")
        @test concepts["Situational determinants"].parent == id("Specific")
        @test concepts["Situational determinants"].metadata["proposed"] == true
        @test concepts["Orphan"].parent == id("Privacy concerns")
        @test concepts["Culture"].parent == id("General")
        @test concepts["Culture"].description == "Shared beliefs."
        @test concepts["General"].description == "Broad concerns."
        @test concepts["Specific"].description === nothing
        @test concepts["General"].metadata["evidence"] == "themes related to general concerns"
        rel = only(result.template.relationships)
        @test (rel.name, rel.source, rel.target) == ("reduces", id("Trust"), id("Situational determinants"))
        @test result.template.metadata["label"] == "Taxonomy of privacy concerns"
        @test result.template.metadata["extraction"] == "staged"
        @test isfile(result.output_path)
        for fragment in ("unknown parent 'Nowhere'", "no usable description for category 'Specific'",
                         "skipped relationship 'Trust affects Weather'")
            @test any(note -> occursin(fragment, note), result.repairs)
        end
        @test "Identifying the taxonomy the document presents" in steps
        @test "Describing category 2 of 5: Specific" in steps
        @test "Building the ontology" in steps

        # An unusable structure answer falls back to the categories found first.
        fallback = Pipeline.convert_taxonomy(input;
            llm=LLM.MockLLM([location, "no structure", "{}", "{}", "{}"]),
            output_path=joinpath(directory, "f.owl"), extraction=:staged)
        names = Set(c.name for c in fallback.template.concepts)
        @test names == Set(["privacy concerns", "General", "Specific"])
        @test any(note -> occursin("did not describe the taxonomy's structure", note), fallback.repairs)

        @test_throws ArgumentError Pipeline.convert_taxonomy(input; llm=llm, extraction=:quick)
        @test LLM.prefers_staged(LLM.OllamaLLM(model="m")) == true
        @test LLM.prefers_staged(llm) == false
    end
end


@testset "Staged extraction finds grouping levels" begin
    location = """{"found": true, "title": "T", "subject": "R", "location": null,
                   "top_level_categories": ["A", "B", "C", "D"], "notes": null}"""
    structure = """{"root": "R", "categories": [{"name": "A", "parent": "R"}, {"name": "B", "parent": "R"},
                                               {"name": "C", "parent": "R"}, {"name": "D", "parent": "R"}]}"""
    grouping = """{"groups": [{"name": "General", "members": ["A", "b"], "evidence": "themes related to general"},
                              {"name": "Specific", "members": ["C", "D", "A"]},
                              {"name": "Solo", "members": ["C"]}]}"""
    details = ["""{"definition": "[none]", "subcategories": []}""", "{}", "{}", "{}",
               """{"definition": "...", "subcategories": []}""", """{"definition": "Narrow.", "subcategories": []}"""]
    mktempdir() do directory
        input = joinpath(directory, "paper.txt")
        write(input, "Text.")
        llm = LLM.MockLLM([location, structure, grouping, details..., """{"relationships": []}"""])
        result = Pipeline.convert_taxonomy(input; llm=llm, output_path=joinpath(directory, "g.owl"),
                                           extraction=:staged)
        @test length(llm.prompts) == 3 + 6 + 1
        concepts = Dict(c.name => c for c in result.template.concepts)
        id(name) = concepts[name].id
        @test !haskey(concepts, "Solo")
        @test concepts["General"].parent == id("R")
        @test concepts["Specific"].parent == id("R")
        @test concepts["A"].parent == id("General")
        @test concepts["B"].parent == id("General")
        @test concepts["C"].parent == id("Specific")
        @test concepts["D"].parent == id("Specific")
        @test concepts["General"].metadata["evidence"] == "themes related to general"
        @test concepts["A"].description === nothing          # "[none]" is a placeholder
        @test concepts["General"].description === nothing    # "..." is a placeholder
        @test concepts["Specific"].description == "Narrow."
    end
end

@testset "Staged extraction places ungrouped categories one by one" begin
    location = """{"found": true, "title": "T", "subject": "R", "location": null,
                   "top_level_categories": ["A", "B", "C", "D", "E", "F"], "notes": null}"""
    structure = """{"root": "R", "categories": [""" *
        join(["""{"name": "$n", "parent": "R"}""" for n in ("A", "B", "C", "D", "E", "F")], ", ") * "]}"
    grouping = """{"groups": [{"name": "General", "members": ["A", "B"]}, {"name": "Specific", "members": ["C", "D"]}]}"""
    # E: the quote names "specific" although the model answered "General".
    # F: the quote is not in the document, so F stays where it was.
    placements = ["""{"evidence": "E informs specific concerns", "group": "General"}""",
                  """{"evidence": "F is general", "group": "General"}"""]
    mktempdir() do directory
        input = joinpath(directory, "paper.txt")
        write(input, "Text. Theme E informs\nspecific concerns.")
        llm = LLM.MockLLM([location, structure, grouping, placements..., fill("{}", 8)..., """{"relationships": []}"""])
        result = Pipeline.convert_taxonomy(input; llm=llm, output_path=joinpath(directory, "p.owl"),
                                           extraction=:staged)
        @test occursin("Which of these groups does the category \"E\" belong to", llm.prompts[4])
        concepts = Dict(c.name => c for c in result.template.concepts)
        @test concepts["E"].parent == concepts["Specific"].id
        @test concepts["E"].metadata["group_evidence"] == "E informs specific concerns"
        @test concepts["F"].parent == concepts["R"].id
        @test LLM._group_named_in("a theme to inform general privacy concerns",
                                  ["general privacy concerns", "specific privacy concerns"]) == "general privacy concerns"
        @test LLM._group_named_in("both general and specific", ["general x", "specific x"]) === nothing
        @test LLM._definition("Not explicitly defined in the document") === nothing
        @test LLM._definition("A belief that is not stated by vendors but inferred by consumers from many cues.") !== nothing
    end
end
