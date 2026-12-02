using Test
using HTTP
using JSON

const Converter = TaxonomyOntologyConverter
const ClaudeLLMs = TaxonomyOntologyConverter.LLM

sse(events...) = join(["event: $(e["type"])\ndata: $(JSON.json(e))\n\n" for e in events])

function feed(state, events...)
    for event in events
        ClaudeLLMs.handle_stream_event!(state, JSON.json(event))
    end
    return state
end

const START = Dict("type" => "message_start", "message" => Dict("model" => "claude-opus-5-5"))
block(i, type) = Dict("type" => "content_block_start", "index" => i, "content_block" => Dict("type" => type))
text_delta(i, text) = Dict("type" => "content_block_delta", "index" => i,
                           "delta" => Dict("type" => "text_delta", "text" => text))
stop(reason) = Dict("type" => "message_delta", "delta" => Dict("stop_reason" => reason))

@testset "Claude provider" begin
    @testset "stream parsing" begin
        state = feed(ClaudeLLMs.ClaudeStreamState(), START,
            block(0, "thinking"),
            Dict("type" => "content_block_delta", "index" => 0,
                 "delta" => Dict("type" => "thinking_delta", "thinking" => "hidden")),
            block(1, "text"), text_delta(1, "{\"a\":"), text_delta(1, " 1}"), stop("end_turn"))
        @test ClaudeLLMs.finish_stream(state) == "{\"a\": 1}"

        # A refusal fallback discards the declined model's partial text.
        state = feed(ClaudeLLMs.ClaudeStreamState(), START, block(0, "text"), text_delta(0, "partial"),
                     block(1, "fallback"), block(2, "text"), text_delta(2, "final"), stop("end_turn"))
        @test ClaudeLLMs.finish_stream(state) == "final"

        for (reason, fragment) in (("refusal", "declined"), ("max_tokens", "max_tokens"))
            state = feed(ClaudeLLMs.ClaudeStreamState(), START, block(0, "text"), text_delta(0, "x"), stop(reason))
            error = try ClaudeLLMs.finish_stream(state); nothing catch caught; caught end
            @test error isa ClaudeLLMs.ClaudeAPIError
            @test occursin(fragment, sprint(showerror, error))
        end
        @test_throws ClaudeLLMs.ClaudeAPIError ClaudeLLMs.finish_stream(feed(ClaudeLLMs.ClaudeStreamState(), START))
        @test_throws ClaudeLLMs.ClaudeAPIError feed(ClaudeLLMs.ClaudeStreamState(),
            Dict("type" => "error", "error" => Dict("type" => "overloaded_error", "message" => "busy")))
    end

    @testset "configuration" begin
        @test_throws ArgumentError ClaudeLLMs.ClaudeLLM(api_key="")
        llm = ClaudeLLMs.ClaudeLLM(api_key="sk-secret-key")
        @test llm.model == "claude-opus-5-5"
        @test !occursin("sk-secret", sprint(show, llm))
        body = ClaudeLLMs.claude_request_body(llm, "prompt")
        @test body["stream"] == true
        @test body["fallbacks"] == "default"
        @test body["output_config"]["effort"] == "high"
        @test only(body["messages"])["content"] == "prompt"
        @test ClaudeLLMs.describe_llm(llm) == "Claude (claude-opus-5-5)"
        @test ClaudeLLMs.describe_llm(nothing) == "none configured"
    end

    @testset "HTTP exchange with a fake API" begin
        received = Ref{Any}(nothing)
        server = HTTP.serve!("127.0.0.1", 0) do req
            received[] = req
            if HTTP.header(req, "x-api-key") == "bad"
                return HTTP.Response(401; headers=["Content-Type" => "application/json"],
                    body=JSON.json(Dict("type" => "error", "error" =>
                        Dict("type" => "authentication_error", "message" => "invalid x-api-key"))))
            end
            return HTTP.Response(200; headers=["Content-Type" => "text/event-stream"],
                body=sse(START, block(0, "text"), text_delta(0, "{\"ok\":"), text_delta(0, "true}"),
                         stop("end_turn"), Dict("type" => "message_stop")))
        end
        try
            base_url = "http://127.0.0.1:$(HTTP.port(server))"
            llm = ClaudeLLMs.ClaudeLLM(api_key="test-key", base_url=base_url)
            @test ClaudeLLMs.complete(llm, "Extract this") == "{\"ok\":true}"
            req = received[]
            @test req.target == "/v1/messages"
            @test HTTP.header(req, "x-api-key") == "test-key"
            @test HTTP.header(req, "anthropic-version") == "2026-10-21"
            @test HTTP.header(req, "anthropic-beta") == "server-side-fallback-2026-07-01"
            sent = JSON.parse(String(req.body))
            @test sent["model"] == "claude-opus-5-5"
            @test sent["messages"][1]["content"] == "Extract this"

            bad = ClaudeLLMs.ClaudeLLM(api_key="bad", base_url=base_url)
            error = try ClaudeLLMs.complete(bad, "x"); nothing catch caught; caught end
            @test error isa ClaudeLLMs.ClaudeAPIError
            @test error.status == 401
            @test occursin("invalid x-api-key", sprint(showerror, error))
        finally
            HTTP.forceclose(server)
        end
    end

    @testset "fenced JSON responses are accepted" begin
        fenced = "```json\n{\"schema_version\":\"1.0\",\"concepts\":[],\"relationships\":[],\"properties\":[],\"metadata\":{}}\n```"
        @test ClaudeLLMs.parse_template_response(fenced) isa TaxonomyOntologyConverter.Template.IntermediateTemplate
    end
end

@testset "Web interface" begin
    @testset "input helpers" begin
        @test Converter.parse_page_range("") === nothing
        @test Converter.parse_page_range(" 1–14 ") == 1:14
        @test Converter.parse_page_range("3-3") == 3:3
        @test Converter.parse_page_range("5") == 5:5
        @test_throws ArgumentError Converter.parse_page_range("0-2")
        @test_throws ArgumentError Converter.parse_page_range("9-2")
        @test_throws ArgumentError Converter.parse_page_range("one")

        @test Converter.safe_filename("../../etc/passwd") == "passwd"
        @test Converter.safe_filename("%2E%2E%2Fsecret.pdf") == "secret.pdf"
        @test Converter.safe_filename("my paper (v2).pdf") == "my paper _v2_.pdf"
        @test Converter.safe_filename("") == "input"
        @test Converter.safe_filename(".hidden.txt") == "hidden.txt"
    end

    response = """
    {"schema_version":"1.0",
     "concepts":[
       {"id":"root","name":"Root","labels":[],"description":null,"parent":null,"metadata":{}},
       {"id":"child","name":"Child","labels":[],"description":null,"parent":"root","metadata":{}}],
     "relationships":[],"properties":[],
     "metadata":{"iri":"https://example.org/interface-test"}}
    """
    location = """{"found": true, "title": "Root taxonomy", "subject": "roots", "location": "the list",
                   "top_level_categories": ["Root"], "notes": null}"""
    mock = ClaudeLLMs.MockLLM([location, response])
    server, _ = Converter.start_interface(llm=mock, port=0)
    no_llm, _ = Converter.start_interface(port=0)
    try
        base = "http://127.0.0.1:$(HTTP.port(server))"
        get_(path; kw...) = HTTP.get(base * path; status_exception=false, kw...)
        upload(name, body; pages="", headers=["X-Converter-Client" => "1"], url=base) = HTTP.post(
            url * "/api/convert?pages=" * HTTP.escapeuri(pages),
            vcat(headers, ["X-Filename" => HTTP.escapeuri(name)]), body; status_exception=false)

        page = get_("/")
        @test page.status == 200
        html = String(copy(page.body))
        @test occursin("Taxonomy–Ontology Converter", html)
        @test occursin("Times New Roman", html)
        @test JSON.parse(String(get_("/api/status").body))["llm"] == "offline mock (canned response)"

        converted = upload("my taxonomy.txt", "Root\n  Child\n")
        @test converted.status == 200
        data = JSON.parse(String(converted.body))
        @test data["input"] == "my taxonomy.txt"
        @test data["output"] == "my taxonomy.owl"
        @test data["classes"] == 2
        @test data["object_properties"] == 0
        @test data["pages"] === nothing
        @test data["taxonomy"]["title"] == "Root taxonomy"
        @test data["taxonomy"]["categories"] == ["Root"]
        @test isempty(data["repairs"])

        # Structured input is the taxonomy itself: no location step. A focus is passed on.
        prompts_before = length(mock.prompts)
        json_upload = HTTP.post(base * "/api/convert?focus=" * HTTP.escapeuri("root things"),
            ["X-Converter-Client" => "1", "X-Filename" => "tax.json"], "{\"root\": [\"child\"]}";
            status_exception=false)
        json_data = JSON.parse(String(json_upload.body))
        @test json_upload.status == 200
        @test json_data["taxonomy"] === nothing
        @test length(mock.prompts) == prompts_before + 1
        @test occursin("taxonomy about: \"root things\"", last(mock.prompts))
        # Keep the location/extraction alternation aligned for the uploads below.
        push!(mock.prompts, "")

        owl = get_(data["links"]["owl"])
        @test owl.status == 200
        @test occursin("attachment; filename=\"my taxonomy.owl\"", HTTP.header(owl, "Content-Disposition"))
        @test occursin("rdf:RDF", String(owl.body))
        text = get_(data["links"]["text"])
        @test String(text.body) == "Root\n  Child\n"
        @test startswith(HTTP.header(text, "Content-Type"), "text/plain")
        @test JSON.parse(String(get_(data["links"]["template"]).body))["concepts"][1]["id"] == "root"
        @test JSON.parse(String(get_("/api/progress/0123456789abcdef").body))["step"] === nothing
        @test JSON.parse(String(get_("/api/progress/not-a-job").body))["step"] === nothing
        @test get_("/api/results/000000000000000000000000/owl").status == 404
        @test get_("/api/results/../../owl").status == 404

        @test upload("x.txt", "Root"; headers=String[]).status == 403
        @test upload("x.exe", "Root").status == 415
        @test upload("x.txt", "").status == 400
        @test upload("x.txt", "Root"; pages="1-2").status == 400
        @test upload("x.txt", "Root"; pages="abc").status == 400
        @test get_("/"; headers=["Host" => "evil.example:$(HTTP.port(server))"]).status == 403
        @test upload("x.txt", "Root"; headers=["X-Converter-Client" => "1", "Origin" => "https://evil.example"]).status == 403

        failed = upload("x.txt", "Root"; url="http://127.0.0.1:$(HTTP.port(no_llm))")
        @test failed.status == 422
        @test occursin("LLM provider is required", JSON.parse(String(failed.body))["error"])

        @test_throws ArgumentError Converter.start_interface(host="0.0.0.0", port=0)
        @test_throws ArgumentError Converter.start_interface(port=0, open=:sideways)

        # Switching the extraction model from the page.
        post_settings(payload; headers=["X-Converter-Client" => "1"]) = HTTP.post(
            base * "/api/settings", vcat(headers, ["Content-Type" => "application/json"]),
            JSON.json(payload); status_exception=false)
        settings = JSON.parse(String(get_("/api/settings").body))
        @test settings["current"]["provider"] == "other"
        @test haskey(settings["ollama"], "running")

        @test post_settings(Dict("provider" => "ollama", "model" => "llama3.2"); headers=String[]).status == 403
        @test post_settings(Dict("provider" => "nonsense")).status == 400
        @test post_settings(Dict("provider" => "ollama", "model" => "")).status == 400
        changed = post_settings(Dict("provider" => "openai", "base_url" => "localhost:1234/v1",
                                     "model" => "qwen", "api_key" => "secret-key"))
        @test changed.status == 200
        changed_body = String(changed.body)
        @test !occursin("secret-key", changed_body)
        @test JSON.parse(changed_body)["current"] ==
              Dict("provider" => "openai", "model" => "qwen", "base_url" => "http://localhost:1234/v1")
        @test JSON.parse(String(get_("/api/status").body))["llm"] == "qwen at http://localhost:1234/v1"
        @test !occursin("secret-key", String(get_("/api/settings").body))
        ollama = post_settings(Dict("provider" => "ollama", "model" => "llama3.2", "base_url" => "http://localhost:11434"))
        @test JSON.parse(String(ollama.body))["llm"] == "Ollama — llama3.2 (on this computer)"
    finally
        close(server)
        close(no_llm)
    end
end


@testset "Local and OpenAI-compatible providers" begin
    template_json = """{"schema_version":"1.0","concepts":[{"id":"a","name":"A","labels":[],"description":null,"parent":null,"metadata":{}}],"relationships":[],"properties":[],"metadata":{}}"""
    requests = Dict{String,Any}()
    context_limit = Ref(131072)
    done_reason = Ref("stop")
    server = HTTP.serve!("127.0.0.1", 0) do req
        path = HTTP.URI(req.target).path
        requests[path] = req
        if path == "/api/tags"
            return HTTP.Response(200; body=JSON.json(Dict("models" => [
                Dict("name" => "llama3.2:latest", "details" => Dict("parameter_size" => "3.2B", "context_length" => 131072)),
                Dict("name" => "llama2:latest", "details" => Dict("parameter_size" => "7B", "context_length" => 4096))])))
        elseif path == "/api/show"
            return HTTP.Response(200; body=JSON.json(Dict("model_info" => Dict("llama.context_length" => context_limit[]))))
        elseif path == "/api/chat"
            return HTTP.Response(200; body=JSON.json(Dict(
                "message" => Dict("role" => "assistant", "content" => template_json), "done_reason" => done_reason[])))
        elseif path == "/v1/chat/completions"
            HTTP.header(req, "Authorization") == "Bearer bad" &&
                return HTTP.Response(401; body=JSON.json(Dict("error" => Dict("message" => "invalid key"))))
            return HTTP.Response(200; body=JSON.json(Dict("choices" => [Dict(
                "message" => Dict("role" => "assistant", "content" => "Here is the JSON:\n" * template_json * "\nDone."),
                "finish_reason" => "stop")])))
        end
        return HTTP.Response(404)
    end
    try
        base = "http://127.0.0.1:$(HTTP.port(server))"
        models = ClaudeLLMs.list_ollama_models(base)
        @test [m.name for m in models] == ["llama3.2:latest", "llama2:latest"]
        @test models[2].context_length == 4096

        llm = ClaudeLLMs.OllamaLLM(model="llama3.2:latest", base_url=base)
        prompt = "x" ^ 60000  # about 20k tokens
        @test ClaudeLLMs.complete(llm, prompt) == template_json
        sent = JSON.parse(String(requests["/api/chat"].body))
        @test sent["format"] == "json"
        @test sent["stream"] == false
        @test sent["options"]["num_ctx"] >= 20000 + 8192
        @test ClaudeLLMs.ollama_context_size(ClaudeLLMs.OllamaLLM(model="m", base_url=base, num_ctx=4096), prompt) == 4096

        # The context size stays the same for a slightly shorter follow-up prompt,
        # so Ollama neither reloads the model nor discards the cached document.
        first_size = JSON.parse(String(requests["/api/chat"].body))["options"]["num_ctx"]
        ClaudeLLMs.complete(llm, "x" ^ 57000)
        @test JSON.parse(String(requests["/api/chat"].body))["options"]["num_ctx"] == first_size

        context_limit[] = 4096
        llm = ClaudeLLMs.OllamaLLM(model="llama3.2:latest", base_url=base)
        error = try ClaudeLLMs.complete(llm, prompt); nothing catch caught; caught end
        @test error isa ClaudeLLMs.LLMConnectionError
        @test occursin("accepts at most 4096 tokens", sprint(showerror, error))
        context_limit[] = 131072
        done_reason[] = "length"
        @test_throws ClaudeLLMs.LLMConnectionError ClaudeLLMs.complete(llm, "short")
        done_reason[] = "stop"

        unreachable = ClaudeLLMs.OllamaLLM(model="m", base_url="http://127.0.0.1:1")
        @test_throws ClaudeLLMs.LLMConnectionError ClaudeLLMs.complete(unreachable, "x")
        @test_throws ClaudeLLMs.LLMConnectionError ClaudeLLMs.list_ollama_models("http://127.0.0.1:1")

        compatible = ClaudeLLMs.OpenAICompatibleLLM(base_url=base * "/v1/chat/completions", model="qwen", api_key="k")
        @test compatible.base_url == base * "/v1"
        response = ClaudeLLMs.complete(compatible, "prompt")
        @test HTTP.header(requests["/v1/chat/completions"], "Authorization") == "Bearer k"
        # Prose around the JSON object is tolerated.
        @test ClaudeLLMs.parse_template_response(response) isa TaxonomyOntologyConverter.Template.IntermediateTemplate
        @test !occursin("\"k\"", sprint(show, compatible))
        bad = ClaudeLLMs.OpenAICompatibleLLM(base_url=base * "/v1", model="qwen", api_key="bad")
        error = try ClaudeLLMs.complete(bad, "x"); nothing catch caught; caught end
        @test error isa ClaudeLLMs.LLMConnectionError
        @test occursin("invalid key", sprint(showerror, error))
        no_key = ClaudeLLMs.OpenAICompatibleLLM(base_url=base * "/v1", model="qwen")
        ClaudeLLMs.complete(no_key, "x")
        @test HTTP.header(requests["/v1/chat/completions"], "Authorization", "") == ""

        @test_throws ArgumentError ClaudeLLMs.OllamaLLM(model="")
        @test_throws ArgumentError ClaudeLLMs.OpenAICompatibleLLM(base_url="", model="m")
        @test ClaudeLLMs.describe_llm(compatible) == "qwen at $base/v1"
    finally
        HTTP.forceclose(server)
    end
end


@testset "Interface notices when its window closes" begin
    closed = Threads.Atomic{Int}(0)
    server, _ = Converter.start_interface(port=0, close_grace=0.5,
                                          on_close=() -> Threads.atomic_add!(closed, 1))
    try
        base = "http://127.0.0.1:$(HTTP.port(server))"
        # A reload says goodbye, then reconnects at once: the program keeps running.
        @test HTTP.post(base * "/api/goodbye").status == 204
        @test HTTP.get(base * "/api/status").status == 200
        sleep(1.2)
        @test closed[] == 0
        # Closing the window says goodbye and nothing reconnects.
        HTTP.post(base * "/api/goodbye")
        sleep(1.2)
        @test closed[] == 1
        # Other web sites cannot close it.
        @test HTTP.post(base * "/api/goodbye", ["Origin" => "https://evil.example"]; status_exception=false).status == 403
    finally
        close(server)
    end
end
