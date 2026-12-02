# Start the Taxonomy–Ontology Converter in its own window.
#
#   julia --project=. bin/interface.jl
#
# The extraction model is chosen automatically: a local Ollama model if Ollama
# is running, else Claude if ANTHROPIC_API_KEY is set. It can be changed in the
# window with [change], or on the command line:
#
#   --provider ollama  --model llama3.2                 local model via Ollama (free)
#   --provider openai  --base-url http://localhost:1234/v1 --model <name>
#                                                       any OpenAI-compatible server
#                                                       (key from OPENAI_API_KEY if set)
#   --provider claude  [--model claude-opus-5-5]        Claude API (ANTHROPIC_API_KEY)
#   --provider demo                                     canned answer for the
#                                                       Bandara et al. (2020) paper only
#
# Other options: --port 9000, --browser (a browser tab instead of a window),
# --no-open (open nothing; visit the printed address yourself).
# Closing the window quits; in --browser or --no-open mode press Ctrl-C.
using TaxonomyOntologyConverter

const LLM = TaxonomyOntologyConverter.LLM

function option_value(name, default)
    index = findfirst(==(name), ARGS)
    index === nothing && return default
    index < length(ARGS) || error("$name needs a value")
    return ARGS[index + 1]
end

provider = option_value("--provider", "auto")
model = option_value("--model", "")
base_url = option_value("--base-url", "")

llm = if provider == "auto"
    LLM.auto_llm()
elseif provider == "ollama"
    isempty(model) && error("--provider ollama needs --model, e.g. --model llama3.2")
    LLM.OllamaLLM(model=model, base_url=isempty(base_url) ? LLM.OLLAMA_DEFAULT_URL : base_url)
elseif provider == "openai"
    (isempty(base_url) || isempty(model)) && error("--provider openai needs --base-url and --model")
    LLM.OpenAICompatibleLLM(base_url=base_url, model=model, api_key=get(ENV, "OPENAI_API_KEY", ""))
elseif provider == "claude"
    LLM.ClaudeLLM(model=isempty(model) ? LLM.CLAUDE_DEFAULT_MODEL : model)
elseif provider == "demo"
    LLM.MockLLM([read(joinpath(@__DIR__, "..", "examples", name), String) for name in
                  ("privacy-paper-location.json", "privacy-paper-extraction.json")])
else
    error("unknown --provider '$provider'; use auto, ollama, openai, claude or demo")
end
llm === nothing &&
    @warn "No extraction model found. Choose one in the window with [change], or start Ollama."

open_mode = "--no-open" in ARGS ? :none : "--browser" in ARGS ? :browser : :window
serve_interface(; llm=llm, port=parse(Int, option_value("--port", "8080")), open=open_mode)
