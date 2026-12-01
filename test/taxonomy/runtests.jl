using Test

const Taxonomy = TaxonomyOntologyConverter.Taxonomy
include("pdf_fixture.jl")

@testset "Taxonomy input" begin
    @testset "loading and format detection" begin
        mktempdir() do directory
            text_path = joinpath(directory, "input.TXT")
            write(text_path, "Root\n  Child\r\n")

            document = Taxonomy.load_taxonomy(text_path)
            @test document.path == text_path
            @test document.format == :text
            @test document.content == "Root\n  Child\r\n"

            json_path = joinpath(directory, "input.json")
            write(json_path, """{"concepts": []}""")
            @test Taxonomy.load_taxonomy(json_path).format == :json

            @test_throws ArgumentError Taxonomy.load_taxonomy("")
            @test_throws ArgumentError Taxonomy.load_taxonomy(joinpath(directory, "missing.txt"))
        end
    end

    @testset "parsing and validation" begin
        parsed = Taxonomy.parse_taxonomy(
            Taxonomy.TaxonomyDocument("taxonomy.txt", "Root\r\n  Child\r", :text),
        )
        @test parsed.content == "Root\n  Child\n"
        @test isempty(Taxonomy.validate_taxonomy(parsed))

        valid_json = Taxonomy.parse_taxonomy(
            Taxonomy.TaxonomyDocument("taxonomy.json", """{"concepts": []}""", :json),
        )
        @test valid_json.format == :json
        @test isempty(Taxonomy.validate_taxonomy(valid_json))

        @test_throws Taxonomy.TaxonomyParseError Taxonomy.parse_taxonomy(
            Taxonomy.TaxonomyDocument("broken.json", "{", :json),
        )

        empty_taxonomy = Taxonomy.ParsedTaxonomy("empty.txt", :text, " \n")
        @test :empty_content in getfield.(Taxonomy.validate_taxonomy(empty_taxonomy), :code)

        unsupported_taxonomy = Taxonomy.ParsedTaxonomy("input.bin", :binary, "content")
        @test :unsupported_format in getfield.(Taxonomy.validate_taxonomy(unsupported_taxonomy), :code)
    end
end

@testset "PDF input" begin
    mktempdir() do directory
        pdf_path = write_test_pdf(joinpath(directory, "paper.PDF"), TEST_PDF_PAGES)

        document = Taxonomy.load_taxonomy(pdf_path)
        @test document.format == :pdf
        @test isvalid(document.content)
        for expected in ("Privacy concerns", "General privacy concerns",
                         "Specific privacy concerns", "Trust (relationship)",
                         "Information control")
            @test occursin(expected, document.content)
        end
        # Running headers and page numbers repeated across pages are removed.
        @test !occursin("Journal of Testing", document.content)
        @test !occursin(r"^10[123]$"m, document.content)
        @test !occursin('\f', document.content)

        parsed = Taxonomy.parse_taxonomy(document)
        @test isempty(Taxonomy.validate_taxonomy(parsed))

        second_page = Taxonomy.load_taxonomy(pdf_path; pages=2:2).content
        @test occursin("Specific privacy concerns", second_page)
        @test !occursin("General privacy concerns", second_page)
        @test_throws ArgumentError Taxonomy.load_taxonomy(pdf_path; pages=0:1)

        text_path = joinpath(directory, "taxonomy.txt")
        write(text_path, "Root\n")
        @test_throws ArgumentError Taxonomy.load_taxonomy(text_path; pages=1:1)

        not_a_pdf = joinpath(directory, "broken.pdf")
        write(not_a_pdf, "this is not a PDF")
        @test_throws Taxonomy.PDFExtractionError Taxonomy.load_taxonomy(not_a_pdf)

        no_text = write_test_pdf(joinpath(directory, "blank.pdf"), [String[]])
        error = try
            Taxonomy.load_taxonomy(no_text)
            nothing
        catch caught
            caught
        end
        @test error isa Taxonomy.PDFExtractionError
        @test occursin("OCR", sprint(showerror, error))
    end

    @testset "text cleanup" begin
        raw = "Header\nBody one\n\n\n\nmore\n7\n\fHeader\nBody two\n8\n\fHeader\nBody three\n9\n"
        cleaned = Taxonomy.clean_pdf_text(raw)
        @test cleaned == "Body one\n\nmore\n\nBody two\n\nBody three"
        # A line seen on fewer pages than the threshold is kept.
        @test occursin("Header", Taxonomy.clean_pdf_text("Header\nA\n\fB\n"))
    end
end
