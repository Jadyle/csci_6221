using HTTP

export ClaudeLLM, ClaudeAPIError, describe_llm

const CLAUDE_API_VERSION = "2026-10-21"
const CLAUDE_FALLBACK_BETA = "server-side-fallback-2026-07-01"
const CLAUDE_DEFAULT_MODEL = "claude-opus-5-5"
const _CLAUDE_RETRY_STATUSES = (408, 409, 429, 500, 502, 503, 504, 529)

struct ClaudeAPIError <: Exception
    status::Int
    message::String
end

Base.showerror(io::IO, error::ClaudeAPIError) = print(io,
    "Claude API error", error.status > 0 ? " (HTTP $(error.status))" : "", ": ", error.message)

"""
    ClaudeLLM(; api_key=ENV["ANTHROPIC_API_KEY"], model="claude-opus-5-5", ...)

LLM provider that calls the Claude Messages API over HTTPS with a streamed
response. The API key is read from `ANTHROPIC_API_KEY` unless given. Server-side
refusal fallback is enabled, so a declined request is retried on a fallback
model within the same call. `effort` sets the reasoning depth
(`"low"`, `"medium"`, `"high"`, `"xhigh"`, `"max"`).
"""
struct ClaudeLLM <: AbstractLLM
    api_key::String
    model::String
    max_tokens::Int
    effort::String
    base_url::String
end

function ClaudeLLM(;
    api_key::AbstractString=get(ENV, "ANTHROPIC_API_KEY", ""),
    model::AbstractString=CLAUDE_DEFAULT_MODEL,
    max_tokens::Integer=64000,
    effort::AbstractString="high",
    base_url::AbstractString=get(ENV, "ANTHROPIC_BASE_URL", "https://api.anthropic.com"),
)
    isempty(strip(api_key)) && throw(ArgumentError(
        "no Claude API key: set the ANTHROPIC_API_KEY environment variable or pass api_key",
    ))
    max_tokens > 0 || throw(ArgumentError("max_tokens must be positive"))
    return ClaudeLLM(String(api_key), String(model), Int(max_tokens), String(effort),
                     String(rstrip(base_url, '/')))
end

# Never print the API key.
Base.show(io::IO, llm::ClaudeLLM) =
    print(io, "ClaudeLLM(model=\"", llm.model, "\", effort=\"", llm.effort, "\")")

"""
    describe_llm(llm) -> String

Short human-readable name of the configured LLM provider.
"""
describe_llm(::Nothing) = "none configured"
describe_llm(llm::AbstractLLM) = string(nameof(typeof(llm)))
describe_llm(llm::ClaudeLLM) = "Claude ($(llm.model))"

function claude_request_body(llm::ClaudeLLM, prompt::AbstractString)
    return Dict(
        "model" => llm.model,
        "max_tokens" => llm.max_tokens,
        "stream" => true,
        "output_config" => Dict("effort" => llm.effort),
        "fallbacks" => "default",
        "messages" => [Dict("role" => "user", "content" => String(prompt))],
    )
end

"""
Accumulates the text of a streamed Messages API response from its server-sent
events. Only `text` blocks are kept; thinking blocks are ignored. Text is reset
when the stream restarts or a refusal fallback hands the turn to another model,
so only the final model's answer remains.
"""
mutable struct ClaudeStreamState
    blocks::Dict{Int,String}
    text::IOBuffer
    stop_reason::Union{Nothing,String}
    model::Union{Nothing,String}
end

ClaudeStreamState() = ClaudeStreamState(Dict{Int,String}(), IOBuffer(), nothing, nothing)

function handle_stream_event!(state::ClaudeStreamState, data::AbstractString)
    isempty(strip(data)) && return state
    event = JSON.parse(data)
    kind = get(event, "type", "")
    if kind == "message_start"
        empty!(state.blocks)
        take!(state.text)
        state.model = get(get(event, "message", Dict()), "model", nothing)
    elseif kind == "content_block_start"
        block_type = get(event["content_block"], "type", "")
        state.blocks[event["index"]] = block_type
        block_type == "fallback" && take!(state.text)
    elseif kind == "content_block_delta"
        delta = event["delta"]
        if get(delta, "type", "") == "text_delta" && get(state.blocks, event["index"], "") == "text"
            write(state.text, delta["text"])
        end
    elseif kind == "message_delta"
        reason = get(get(event, "delta", Dict()), "stop_reason", nothing)
        reason === nothing || (state.stop_reason = reason)
    elseif kind == "error"
        error_info = get(event, "error", Dict())
        throw(ClaudeAPIError(0, string(get(error_info, "type", "error"), ": ",
                                       get(error_info, "message", "stream error"))))
    end
    return state
end

function finish_stream(state::ClaudeStreamState)
    text = String(take!(state.text))
    if state.stop_reason == "refusal"
        throw(ClaudeAPIError(0, "the model declined this request (stop_reason: refusal)"))
    elseif state.stop_reason == "max_tokens"
        throw(ClaudeAPIError(0, "the response was cut off at max_tokens; the extraction is incomplete"))
    elseif state.stop_reason === nothing
        throw(ClaudeAPIError(0, "the response stream ended before the message was complete"))
    end
    isempty(strip(text)) && throw(ClaudeAPIError(0, "the response contained no text"))
    return text
end

function _claude_error_message(body)
    text = body isa AbstractVector{UInt8} ? String(copy(body)) : string(something(body, ""))
    try
        parsed = JSON.parse(text)
        error_info = get(parsed, "error", Dict())
        return string(get(error_info, "type", "error"), ": ", get(error_info, "message", text))
    catch
        return isempty(text) ? "no response body" : first(text, 500)
    end
end

function complete(llm::ClaudeLLM, prompt::AbstractString)
    headers = [
        "content-type" => "application/json",
        "accept" => "text/event-stream",
        "x-api-key" => llm.api_key,
        "anthropic-version" => CLAUDE_API_VERSION,
        "anthropic-beta" => CLAUDE_FALLBACK_BETA,
    ]
    body = JSON.json(claude_request_body(llm, prompt))
    state = ClaudeStreamState()
    retry_status(attempt, err, req, resp) =
        resp === nothing ? nothing : (resp.status in _CLAUDE_RETRY_STATUSES ? true : nothing)
    response = HTTP.request(
        "POST", llm.base_url * "/v1/messages", headers, body;
        sse_callback=event -> handle_stream_event!(state, event.data),
        status_exception=false,
        retry_non_idempotent=true,
        retries=2,
        retry_if=retry_status,
        read_idle_timeout=300,
        max_sse_event_bytes=0,
    )
    response.status == 200 ||
        throw(ClaudeAPIError(response.status, _claude_error_message(response.body)))
    return finish_stream(state)
end

describe_llm(::MockLLM) = "offline mock (canned response)"
