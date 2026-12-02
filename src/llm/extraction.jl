export MockLLM, ExtractionResponseError, ExtractionValidationError
export parse_template_response, extract_template

"""
    MockLLM(response) / MockLLM([response1, response2, ...])

A deterministic LLM implementation for tests and offline examples. With several
responses, prompts get them in turn, starting again from the first after the
last. Every prompt received is recorded in `prompts`.
"""
mutable struct MockLLM <: AbstractLLM
    responses::Vector{String}
    prompts::Vector{String}
end

MockLLM(response::AbstractString) = MockLLM([String(response)], String[])
function MockLLM(responses::AbstractVector{<:AbstractString})
    isempty(responses) && throw(ArgumentError("MockLLM needs at least one response"))
    return MockLLM(String.(responses), String[])
end

function complete(llm::MockLLM, prompt::AbstractString)
    push!(llm.prompts, String(prompt))
    return llm.responses[mod1(length(llm.prompts), length(llm.responses))]
end

"""
Raised when the model response cannot be parsed into an intermediate template.
"""
struct ExtractionResponseError <: Exception
    cause::Exception
end

function Base.showerror(io::IO, error::ExtractionResponseError)
    print(io, "LLM response is not a valid intermediate-template JSON document: ")
    showerror(io, error.cause)
end

"""
Raised when the parsed intermediate template fails Julia-side validation.
"""
struct ExtractionValidationError <: Exception
    issues::Vector{ValidationIssue}
end

function Base.showerror(io::IO, error::ExtractionValidationError)
    print(io, "LLM extraction produced an invalid intermediate template:")
    for issue in error.issues
        print(io, "\n- ", issue.path, " [", issue.code, "]: ", issue.message)
    end
end

"""
    parse_template_response(response) -> IntermediateTemplate

Deserialize an LLM response without validating it. This lets a caller keep
response parsing and Julia-side template validation as distinct pipeline stages.
A single Markdown code fence around the JSON, which models sometimes add despite
the prompt, is removed first.
"""
function parse_template_response(response::AbstractString)
    fenced = match(r"^\s*```[A-Za-z]*[ \t]*\r?\n(.*)\r?\n```\s*$"s, response)
    content = fenced === nothing ? response : fenced[1]
    try
        return from_json(content)::IntermediateTemplate
    catch error
        error isa InterruptException && rethrow()
        # Smaller models often wrap the JSON object in prose; retry with just
        # the outermost {...} before reporting the original error.
        first_brace = findfirst('{', content)
        last_brace = findlast('}', content)
        if first_brace !== nothing && last_brace !== nothing && last_brace > first_brace &&
           (first_brace > firstindex(content) || last_brace < lastindex(content))
            try
                return from_json(content[first_brace:last_brace])::IntermediateTemplate
            catch inner
                inner isa InterruptException && rethrow()
            end
        end
        throw(ExtractionResponseError(error))
    end
end

"""
    extract_template(llm::AbstractLLM, taxonomy)

Prompt an LLM to extract a JSON intermediate template, deserialize the response,
and return the template only if Julia-side validation succeeds.
"""
function extract_template(llm::AbstractLLM, taxonomy)
    prompt = build_extraction_prompt(taxonomy)
    response = complete(llm, prompt)
    response isa AbstractString ||
        throw(ArgumentError("complete must return a string response, got $(typeof(response))"))

    template = parse_template_response(response)

    issues = validate(template)
    isempty(issues) || throw(ExtractionValidationError(issues))
    return template::IntermediateTemplate
end
