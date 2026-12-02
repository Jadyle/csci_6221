using HTTP

export OllamaLLM, OpenAICompatibleLLM, LLMConnectionError, list_ollama_models, auto_llm

"""
Raised when a model server cannot be reached or answers with an error.
"""
struct LLMConnectionError <: Exception
    provider::String
    message::String
end

Base.showerror(io::IO, error::LLMConnectionError) = print(io, error.provider, " error: ", error.message)

const OLLAMA_DEFAULT_URL = "http://localhost:11434"
# Roughly 3 characters per token for English prose; deliberately pessimistic.
const _CHARS_PER_TOKEN = 3
const _OUTPUT_TOKEN_ALLOWANCE = 8192
const _MIN_USEFUL_CONTEXT = 16384

function _normalize_url(url::AbstractString)
    value = strip(String(url))
    isempty(value) && throw(ArgumentError("server address must not be empty"))
    occursin("://", value) || (value = "http://" * value)
    return String(rstrip(value, '/'))
end

_estimate_tokens(text::AbstractString) = cld(ncodeunits(text), _CHARS_PER_TOKEN)

function _body_text(body)
    body === nothing && return ""
    return body isa AbstractVector{UInt8} ? String(copy(body)) : string(body)
end

function _server_error_message(body)
    text = _body_text(body)
    try
        parsed = JSON.parse(text)
        error_info = get(parsed, "error", nothing)
        error_info isa AbstractString && return error_info
        error_info isa AbstractDict && return string(get(error_info, "message", text))
    catch
    end
    return isempty(text) ? "no response body" : first(text, 500)
end

function _post_json(provider, url, headers, payload; timeout=1800)
    response = try
        HTTP.post(url, vcat(["Content-Type" => "application/json"], headers), JSON.json(payload);
                  status_exception=false, retry=false, read_idle_timeout=timeout)
    catch error
        error isa InterruptException && rethrow()
        throw(LLMConnectionError(provider, "could not reach $url ($(sprint(showerror, error)))"))
    end
    response.status == 200 || throw(LLMConnectionError(provider,
        "HTTP $(response.status): $(_server_error_message(response.body))"))
    return JSON.parse(_body_text(response.body))
end

# ---------------------------------------------------------------------------
# Ollama (local models)
# ---------------------------------------------------------------------------

"""
    OllamaLLM(; model, base_url="http://localhost:11434", num_ctx=nothing, temperature=0.0)

Run extraction on a local model served by [Ollama](https://ollama.com). Nothing
leaves your computer and there is no per-request cost. `num_ctx` (the context
window in tokens) is sized to the prompt automatically unless given, because
Ollama's small default would silently cut long documents off. JSON output mode is
enabled so the model returns a single JSON object.
"""
struct OllamaLLM <: AbstractLLM
    model::String
    base_url::String
    num_ctx::Union{Nothing,Int}
    temperature::Float64
    # Last automatic context size; reused while large enough, because changing it
    # reloads the model and discards the cached document prefix.
    last_num_ctx::Base.RefValue{Int}
end

function OllamaLLM(;
    model::AbstractString,
    base_url::AbstractString=get(ENV, "OLLAMA_HOST", OLLAMA_DEFAULT_URL),
    num_ctx::Union{Nothing,Integer}=nothing,
    temperature::Real=0.0,
)
    isempty(strip(model)) && throw(ArgumentError("an Ollama model name is required, e.g. \"llama3.2\""))
    return OllamaLLM(String(strip(model)), _normalize_url(base_url),
                     num_ctx === nothing ? nothing : Int(num_ctx), Float64(temperature), Ref(0))
end

"""
    list_ollama_models(base_url="http://localhost:11434") -> Vector{NamedTuple}

Models installed in a local Ollama server, newest first, as
`(name, parameter_size, context_length)`. `context_length` is `nothing` when
Ollama does not report it. Throws `LLMConnectionError` if Ollama is not running.
"""
function list_ollama_models(base_url::AbstractString=get(ENV, "OLLAMA_HOST", OLLAMA_DEFAULT_URL))
    url = _normalize_url(base_url) * "/api/tags"
    response = try
        HTTP.get(url; status_exception=false, retry=false, connect_timeout=3, read_idle_timeout=10)
    catch error
        error isa InterruptException && rethrow()
        throw(LLMConnectionError("Ollama", "Ollama is not running at $(_normalize_url(base_url))"))
    end
    response.status == 200 || throw(LLMConnectionError("Ollama",
        "HTTP $(response.status): $(_server_error_message(response.body))"))
    models = get(JSON.parse(_body_text(response.body)), "models", [])
    return [(
        name=String(model["name"]),
        parameter_size=string(get(get(model, "details", Dict()), "parameter_size", "")),
        context_length=(c = get(get(model, "details", Dict()), "context_length", nothing);
                        c isa Integer ? Int(c) : nothing),
    ) for model in models]
end

function _ollama_context_length(llm::OllamaLLM)
    info = try
        _post_json("Ollama", llm.base_url * "/api/show", Pair{String,String}[],
                   Dict("model" => llm.model); timeout=30)
    catch error
        error isa LLMConnectionError || rethrow()
        return nothing
    end
    for (key, value) in get(info, "model_info", Dict())
        endswith(key, ".context_length") && value isa Integer && return Int(value)
    end
    return nothing
end

function ollama_context_size(llm::OllamaLLM, prompt::AbstractString)
    llm.num_ctx === nothing || return llm.num_ctx
    needed = _estimate_tokens(prompt) + _OUTPUT_TOKEN_ALLOWANCE
    llm.last_num_ctx[] >= needed && return llm.last_num_ctx[]
    size = max(_MIN_USEFUL_CONTEXT, cld(needed, 4096) * 4096)
    limit = _ollama_context_length(llm)
    if limit !== nothing && needed > limit
        throw(LLMConnectionError("Ollama",
            "$(llm.model) accepts at most $limit tokens, but this document needs about $needed. " *
            "Choose a model with a longer context, or convert fewer PDF pages."))
    end
    size = limit === nothing ? size : min(size, limit)
    llm.last_num_ctx[] = size
    return size
end

function complete(llm::OllamaLLM, prompt::AbstractString)
    payload = Dict(
        "model" => llm.model,
        "messages" => [Dict("role" => "user", "content" => String(prompt))],
        "stream" => false,
        "format" => "json",
        "options" => Dict("num_ctx" => ollama_context_size(llm, prompt), "temperature" => llm.temperature),
    )
    response = _post_json("Ollama", llm.base_url * "/api/chat", Pair{String,String}[], payload)
    get(response, "done_reason", "stop") == "length" && throw(LLMConnectionError("Ollama",
        "the model's answer was cut off before it finished; try a larger model or fewer pages"))
    content = get(get(response, "message", Dict()), "content", "")
    isempty(strip(content)) && throw(LLMConnectionError("Ollama", "the model returned an empty answer"))
    return String(content)
end

# ---------------------------------------------------------------------------
# Any OpenAI-compatible chat-completions server
# ---------------------------------------------------------------------------

"""
    OpenAICompatibleLLM(; base_url, model, api_key="", max_tokens=nothing)

Call any server that implements the OpenAI-style `/chat/completions` endpoint:
local servers such as LM Studio (`http://localhost:1234/v1`), llama.cpp's
`llama-server` (`http://localhost:8080/v1`), vLLM, or Ollama's own
`http://localhost:11434/v1`, and hosted APIs that offer the same interface.
`api_key` is sent as a Bearer token when given; local servers usually need none.
"""
struct OpenAICompatibleLLM <: AbstractLLM
    base_url::String
    model::String
    api_key::String
    max_tokens::Union{Nothing,Int}
end

function OpenAICompatibleLLM(;
    base_url::AbstractString,
    model::AbstractString,
    api_key::AbstractString="",
    max_tokens::Union{Nothing,Integer}=nothing,
)
    isempty(strip(model)) && throw(ArgumentError("a model name is required"))
    url = replace(_normalize_url(base_url), r"/chat/completions$" => "")
    return OpenAICompatibleLLM(url, String(strip(model)), String(strip(api_key)),
                               max_tokens === nothing ? nothing : Int(max_tokens))
end

Base.show(io::IO, llm::OpenAICompatibleLLM) =
    print(io, "OpenAICompatibleLLM(base_url=\"", llm.base_url, "\", model=\"", llm.model, "\")")

function complete(llm::OpenAICompatibleLLM, prompt::AbstractString)
    payload = Dict{String,Any}(
        "model" => llm.model,
        "messages" => [Dict("role" => "user", "content" => String(prompt))],
        "temperature" => 0,
    )
    llm.max_tokens === nothing || (payload["max_tokens"] = llm.max_tokens)
    headers = isempty(llm.api_key) ? Pair{String,String}[] : ["Authorization" => "Bearer " * llm.api_key]
    response = _post_json("Model server", llm.base_url * "/chat/completions", headers, payload)
    choices = get(response, "choices", [])
    isempty(choices) && throw(LLMConnectionError("Model server", "the response contained no choices"))
    choice = first(choices)
    get(choice, "finish_reason", "stop") == "length" && throw(LLMConnectionError("Model server",
        "the model's answer was cut off before it finished; raise max_tokens or convert fewer pages"))
    content = get(get(choice, "message", Dict()), "content", nothing)
    (content isa AbstractString && !isempty(strip(content))) ||
        throw(LLMConnectionError("Model server", "the model returned an empty answer"))
    return String(content)
end

prefers_staged(::OllamaLLM) = true
prefers_staged(::OpenAICompatibleLLM) = true

describe_llm(llm::OllamaLLM) = "Ollama — $(llm.model) (on this computer)"
describe_llm(llm::OpenAICompatibleLLM) = "$(llm.model) at $(llm.base_url)"

"""
    auto_llm() -> Union{AbstractLLM,Nothing}

Pick a provider without configuration: a local Ollama model when Ollama is
running (the newest installed model whose context holds at least 16k tokens),
otherwise Claude when `ANTHROPIC_API_KEY` is set, otherwise `nothing`.
"""
function auto_llm()
    try
        models = list_ollama_models()
        usable = filter(m -> m.context_length === nothing || m.context_length >= _MIN_USEFUL_CONTEXT, models)
        isempty(usable) || return OllamaLLM(model=first(usable).name)
    catch error
        error isa LLMConnectionError || rethrow()
    end
    isempty(strip(get(ENV, "ANTHROPIC_API_KEY", ""))) || return ClaudeLLM()
    return nothing
end
