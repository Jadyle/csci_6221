using HTTP
using JSON
using Random: RandomDevice

export serve_interface, start_interface

const _INTERFACE_HTML_PATH = joinpath(@__DIR__, "index.html")
include_dependency(_INTERFACE_HTML_PATH)
const _INTERFACE_HTML = read(_INTERFACE_HTML_PATH, String)

const _INTERFACE_MAX_UPLOAD_BYTES = 50 * 1024 * 1024
const _INTERFACE_EXTENSIONS = Set(keys(Taxonomy._TAXONOMY_FORMATS))
# Documents that may present a taxonomy in prose: locate it before extracting.
# Structured inputs (JSON, CSV, XML) are taken to be the taxonomy itself.
const _PROSE_EXTENSIONS = Set([".pdf", ".txt", ".md", ".markdown", ".html", ".htm"])
const _LOOPBACK_HOSTS = ("127.0.0.1", "localhost", "::1")
# Sent by the page; a custom header makes browsers block cross-site requests
# (they would need a CORS preflight, which this server never approves).
const _CLIENT_HEADER = "X-Converter-Client"

struct InterfaceResult
    input_name::String
    owl_path::String
    text::String
    template_json::String
end

mutable struct InterfaceState
    llm::Any
    workdir::String
    port::Int
    results::Dict{String,InterfaceResult}
    progress::Dict{String,String}   # job ID chosen by the page => current step
    lock::ReentrantLock
    last_request::Float64           # time() of the latest request from the page
    on_close::Function              # called when the page has closed for good
    close_grace::Float64            # seconds to wait for a reload before on_close
end

_json_response(status::Integer, payload) = HTTP.Response(
    status;
    headers=["Content-Type" => "application/json; charset=utf-8", "Cache-Control" => "no-store"],
    body=JSON.json(payload),
)
_error_response(status::Integer, message::AbstractString) =
    _json_response(status, Dict("error" => String(message)))

"""
    parse_page_range(text) -> Union{Nothing,UnitRange{Int}}

Parse a page range typed in the interface: `""` (all pages), `"5"`, `"1-14"`,
or `"1–14"` with an en dash.
"""
function parse_page_range(text::AbstractString)
    value = replace(strip(text), r"[–—]" => "-")
    isempty(value) && return nothing
    single = match(r"^(\d{1,5})$", value)
    single === nothing || (page = parse(Int, single[1]); return page:page)
    range = match(r"^(\d{1,5})\s*-\s*(\d{1,5})$", value)
    range === nothing && throw(ArgumentError("page range must look like 1-14, got '$text'"))
    first_page, last_page = parse(Int, range[1]), parse(Int, range[2])
    (first_page >= 1 && last_page >= first_page) ||
        throw(ArgumentError("page range must go from page 1 or later to a later page, got '$text'"))
    return first_page:last_page
end

"""
    safe_filename(name) -> String

Reduce an uploaded file name to a safe base name: no directories, and only
letters, digits, spaces, dots, dashes, and underscores.
"""
function safe_filename(name::AbstractString)
    decoded = HTTP.unescapeuri(String(name))
    base = last(split(decoded, r"[/\\]"))
    cleaned = replace(base, r"[^A-Za-z0-9._ -]" => "_")
    cleaned = lstrip(strip(cleaned), '.')
    cleaned = first(cleaned, 120)
    return isempty(cleaned) ? "input" : String(cleaned)
end

function _host_allowed(req::HTTP.Request, port::Integer)
    host = lowercase(HTTP.header(req, "Host", ""))
    return host in ("127.0.0.1:$port", "localhost:$port", "[::1]:$port")
end

function _origin_allowed(req::HTTP.Request, port::Integer)
    origin = HTTP.header(req, "Origin", "")
    isempty(origin) && return true
    return lowercase(origin) in
           ("http://127.0.0.1:$port", "http://localhost:$port", "http://[::1]:$port")
end

function _index_handler(::InterfaceState, ::HTTP.Request)
    return HTTP.Response(200;
        headers=[
            "Content-Type" => "text/html; charset=utf-8",
            "Content-Security-Policy" =>
                "default-src 'self'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; frame-ancestors 'none'",
            "X-Content-Type-Options" => "nosniff",
        ],
        body=_INTERFACE_HTML,
    )
end

_current_llm(state::InterfaceState) = lock(() -> state.llm, state.lock)

_status_handler(state::InterfaceState, ::HTTP.Request) =
    _json_response(200, Dict("llm" => LLM.describe_llm(_current_llm(state))))

# The page's settings form: what is configured now, never including API keys.
function _llm_settings(llm)
    llm isa LLM.OllamaLLM &&
        return Dict("provider" => "ollama", "model" => llm.model, "base_url" => llm.base_url)
    llm isa LLM.OpenAICompatibleLLM &&
        return Dict("provider" => "openai", "model" => llm.model, "base_url" => llm.base_url)
    llm isa LLM.ClaudeLLM && return Dict("provider" => "claude", "model" => llm.model)
    llm === nothing && return Dict("provider" => "none")
    return Dict("provider" => "other")
end

function _settings_handler(state::InterfaceState, ::HTTP.Request)
    llm = _current_llm(state)
    settings = _llm_settings(llm)
    ollama_url = get(settings, "provider", "") == "ollama" ? settings["base_url"] : LLM.OLLAMA_DEFAULT_URL
    ollama = try
        Dict("running" => true, "base_url" => ollama_url, "models" => [
            Dict("name" => m.name, "parameter_size" => m.parameter_size, "context_length" => m.context_length)
            for m in LLM.list_ollama_models(ollama_url)])
    catch error
        error isa LLM.LLMConnectionError || rethrow()
        Dict("running" => false, "base_url" => ollama_url, "models" => [])
    end
    return _json_response(200, Dict(
        "llm" => LLM.describe_llm(llm),
        "current" => settings,
        "ollama" => ollama,
        "claude_key_in_environment" => !isempty(strip(get(ENV, "ANTHROPIC_API_KEY", ""))),
    ))
end

function _llm_from_settings(settings::AbstractDict)
    text(key, default="") = strip(string(something(get(settings, key, default), default)))
    provider = text("provider")
    if provider == "ollama"
        return LLM.OllamaLLM(model=text("model"), base_url=text("base_url", LLM.OLLAMA_DEFAULT_URL))
    elseif provider == "openai"
        return LLM.OpenAICompatibleLLM(base_url=text("base_url"), model=text("model"), api_key=text("api_key"))
    elseif provider == "claude"
        key = text("api_key")
        isempty(key) && (key = get(ENV, "ANTHROPIC_API_KEY", ""))
        model = text("model", LLM.CLAUDE_DEFAULT_MODEL)
        return LLM.ClaudeLLM(api_key=key, model=isempty(model) ? LLM.CLAUDE_DEFAULT_MODEL : model)
    end
    throw(ArgumentError("unknown provider '$provider'"))
end

function _update_settings_handler(state::InterfaceState, req::HTTP.Request)
    HTTP.header(req, _CLIENT_HEADER, "") == "1" ||
        return _error_response(403, "requests must come from the converter page")
    llm = try
        settings = JSON.parse(String(copy(req.body)))
        settings isa AbstractDict || throw(ArgumentError("settings must be a JSON object"))
        _llm_from_settings(settings)
    catch error
        error isa InterruptException && rethrow()
        message = error isa ArgumentError ? error.msg : "invalid settings: " * sprint(showerror, error)
        return _error_response(400, message)
    end
    lock(() -> (state.llm = llm), state.lock)
    @info "Extraction model changed" model = LLM.describe_llm(llm)
    return _json_response(200, Dict("llm" => LLM.describe_llm(llm), "current" => _llm_settings(llm)))
end

function _convert_handler(state::InterfaceState, req::HTTP.Request)
    HTTP.header(req, _CLIENT_HEADER, "") == "1" ||
        return _error_response(403, "requests must come from the converter page")
    name = safe_filename(HTTP.header(req, "X-Filename", ""))
    extension = lowercase(splitext(name)[2])
    extension in _INTERFACE_EXTENSIONS || return _error_response(415,
        "unsupported file type '$extension'; use PDF, TXT, Markdown, JSON, CSV, HTML or XML")
    body = req.body isa AbstractVector{UInt8} ? req.body : Vector{UInt8}(something(req.body, UInt8[]))
    isempty(body) && return _error_response(400, "the uploaded file is empty")

    query = HTTP.queryparams(something(HTTP.URI(req.target).query, ""))
    pages = try
        parse_page_range(get(query, "pages", ""))
    catch error
        error isa ArgumentError || rethrow()
        return _error_response(400, error.msg)
    end
    extension == ".pdf" || pages === nothing ||
        return _error_response(400, "a page range can only be used with PDF files")
    focus = strip(get(query, "focus", ""))
    focus = isempty(focus) ? nothing : first(focus, 300)
    locate = extension in _PROSE_EXTENSIONS
    job = HTTP.header(req, "X-Job-Id", "")
    occursin(r"^[0-9a-f]{16,32}$", job) || (job = "")
    report(step) = isempty(job) || lock(() -> (state.progress[job] = step), state.lock)

    id = bytes2hex(rand(RandomDevice(), UInt8, 12))
    directory = mkpath(joinpath(state.workdir, id))
    input_path = joinpath(directory, name)
    write(input_path, body)
    output_name = splitext(name)[1] * ".owl"
    output_path = joinpath(directory, output_name)

    # Run the conversion off the server's interactive threads.
    llm = _current_llm(state)
    extraction = locate && llm isa LLM.AbstractLLM && LLM.prefers_staged(llm) ? :staged : :single
    outcome = fetch(Threads.@spawn :default begin
        try
            convert_taxonomy(input_path; llm=llm, output_path=output_path, pages=pages,
                             repair=true, locate=locate, focus=focus, extraction=extraction,
                             progress=report)
        catch error
            error isa InterruptException && rethrow()
            error
        finally
            isempty(job) || lock(() -> delete!(state.progress, job), state.lock)
        end
    end)
    if outcome isa Exception
        message = sprint(showerror, outcome)
        outcome isa ConversionError || (message = "unexpected error: " * message)
        return _error_response(422, message)
    end

    result = InterfaceResult(
        name, outcome.output_path, outcome.taxonomy.content, Template.to_json(outcome.template),
    )
    lock(state.lock) do
        state.results[id] = result
    end
    base = "/api/results/$id"
    return _json_response(200, Dict(
        "input" => name,
        "pages" => pages === nothing ? nothing : [first(pages), last(pages)],
        "output" => output_name,
        "classes" => length(outcome.ontology.classes),
        "object_properties" => length(outcome.ontology.object_properties),
        "repairs" => outcome.repairs,
        "taxonomy" => outcome.target === nothing ? nothing : Dict(
            "title" => outcome.target.title,
            "subject" => outcome.target.subject,
            "location" => outcome.target.location,
            "categories" => outcome.target.categories,
        ),
        "links" => Dict("owl" => "$base/owl", "text" => "$base/text", "template" => "$base/template"),
    ))
end

function _progress_handler(state::InterfaceState, req::HTTP.Request)
    job = HTTP.getparam(req, "job")
    step = occursin(r"^[0-9a-f]{16,32}$", job) ? lock(() -> get(state.progress, job, nothing), state.lock) : nothing
    return _json_response(200, Dict("step" => step))
end

function _result_handler(state::InterfaceState, req::HTTP.Request)
    id = HTTP.getparam(req, "id")
    kind = HTTP.getparam(req, "kind")
    occursin(r"^[0-9a-f]{24}$", id) || return _error_response(404, "result not found")
    result = lock(state.lock) do
        get(state.results, id, nothing)
    end
    result === nothing && return _error_response(404, "result not found")
    common = ["X-Content-Type-Options" => "nosniff", "Cache-Control" => "no-store"]
    if kind == "owl"
        filename = basename(result.owl_path)
        return HTTP.Response(200;
            headers=vcat(common, [
                "Content-Type" => "application/rdf+xml",
                "Content-Disposition" => "attachment; filename=\"$filename\""]),
            body=read(result.owl_path))
    elseif kind == "text"
        return HTTP.Response(200;
            headers=vcat(common, ["Content-Type" => "text/plain; charset=utf-8"]), body=result.text)
    elseif kind == "template"
        return HTTP.Response(200;
            headers=vcat(common, ["Content-Type" => "application/json; charset=utf-8"]),
            body=result.template_json)
    end
    return _error_response(404, "result not found")
end

# The page sends this when its window or tab closes. A reload also sends it, so
# wait briefly: if the page reconnects within `close_grace` seconds, keep going.
function _goodbye_handler(state::InterfaceState, ::HTTP.Request)
    said_goodbye = lock(() -> state.last_request, state.lock)
    errormonitor(Threads.@spawn begin
        sleep(state.close_grace)
        reconnected = lock(() -> state.last_request > said_goodbye, state.lock)
        reconnected || state.on_close()
    end)
    return HTTP.Response(204)
end

function _interface_handler(state::InterfaceState)
    router = HTTP.Router()
    HTTP.register!(router, "GET", "/", req -> _index_handler(state, req))
    HTTP.register!(router, "GET", "/api/status", req -> _status_handler(state, req))
    HTTP.register!(router, "GET", "/api/settings", req -> _settings_handler(state, req))
    HTTP.register!(router, "POST", "/api/settings", req -> _update_settings_handler(state, req))
    HTTP.register!(router, "POST", "/api/convert", req -> _convert_handler(state, req))
    HTTP.register!(router, "GET", "/api/results/{id}/{kind}", req -> _result_handler(state, req))
    HTTP.register!(router, "GET", "/api/progress/{job}", req -> _progress_handler(state, req))
    HTTP.register!(router, "POST", "/api/goodbye", req -> _goodbye_handler(state, req))
    return function (req::HTTP.Request)
        # Reject other host names (DNS rebinding) and cross-site origins.
        _host_allowed(req, state.port) || return _error_response(403, "forbidden host")
        _origin_allowed(req, state.port) || return _error_response(403, "forbidden origin")
        lock(() -> (state.last_request = time()), state.lock)
        return router(req)
    end
end

# Chromium-based browsers can show a page as a standalone app window, without
# tabs or an address bar.
function _app_browser()
    candidates = if Sys.isapple()
        apps = ["Google Chrome.app/Contents/MacOS/Google Chrome",
                "Microsoft Edge.app/Contents/MacOS/Microsoft Edge",
                "Chromium.app/Contents/MacOS/Chromium",
                "Brave Browser.app/Contents/MacOS/Brave Browser"]
        [joinpath(root, app) for root in ("/Applications", joinpath(homedir(), "Applications")) for app in apps]
    elseif Sys.iswindows()
        roots = filter(!isempty, [get(ENV, "ProgramFiles", ""), get(ENV, "ProgramFiles(x86)", ""),
                                  get(ENV, "LOCALAPPDATA", "")])
        [joinpath(root, app) for root in roots for app in (
            joinpath("Google", "Chrome", "Application", "chrome.exe"),
            joinpath("Microsoft", "Edge", "Application", "msedge.exe"))]
    else
        filter(!isnothing, [Sys.which(name) for name in
            ("google-chrome", "google-chrome-stable", "chromium", "chromium-browser", "microsoft-edge", "brave-browser")])
    end
    index = findfirst(isfile, candidates)
    return index === nothing ? nothing : candidates[index]
end

function _open_window(url::AbstractString)
    executable = _app_browser()
    executable === nothing && return nothing
    profile = mktempdir()  # a separate profile so the window is its own process
    command = `$executable --app=$url --user-data-dir=$profile --window-size=900,860
               --no-first-run --no-default-browser-check --disable-extensions`
    try
        return run(pipeline(command; stdout=devnull, stderr=devnull); wait=false)
    catch error
        error isa InterruptException && rethrow()
        return nothing
    end
end

function _open_browser(url::AbstractString)
    command = Sys.isapple() ? `open $url` :
              Sys.iswindows() ? `cmd /c start "" $url` : `xdg-open $url`
    try
        run(pipeline(command; stdout=devnull, stderr=devnull); wait=false)
    catch
        @info "Open $url in your browser."
    end
    return nothing
end

"""
    start_interface(; llm=nothing, host="127.0.0.1", port=8080, open=:none) -> (server, window)

Start the drag-and-drop interface and return the running server and, when
`open = :window`, the process of its app window (else `nothing`). `open` is
`:window` (a standalone window from Chrome, Edge, Chromium or Brave, falling
back to the default browser), `:browser` (a browser tab) or `:none`. Files are
converted with `convert_taxonomy` using `llm`, which can be changed from the
page. Uploads and results are kept in a temporary folder removed when Julia
exits. The server only listens on a loopback address, so it is reachable from
this computer alone. Stop it with `close(server)`.

When the page closes (not when it reloads), `on_close` is called after
`close_grace` seconds without the page reconnecting; `serve_interface` uses this
to quit when the window is closed.
"""
function start_interface(;
    llm=nothing,
    host::AbstractString="127.0.0.1",
    port::Integer=8080,
    open::Symbol=:none,
    on_close::Function=() -> nothing,
    close_grace::Real=4.0,
)
    open in (:window, :browser, :none) ||
        throw(ArgumentError("open must be :window, :browser or :none"))
    host in _LOOPBACK_HOSTS ||
        throw(ArgumentError("the interface only listens on this computer; use 127.0.0.1, localhost or ::1"))
    llm === nothing || llm isa LLM.AbstractLLM ||
        throw(ArgumentError("llm must implement LLM.AbstractLLM"))
    # Bind first so port 0 (any free port) is known before the handler is built;
    # requests that arrive in between get 503.
    handler = Ref{Function}(_ -> _error_response(503, "starting"))
    server = HTTP.serve!(req -> handler[](req), host, port;
                         max_body_bytes=_INTERFACE_MAX_UPLOAD_BYTES)
    bound_port = HTTP.port(server)
    state = InterfaceState(llm, mktempdir(), bound_port, Dict{String,InterfaceResult}(),
                           Dict{String,String}(), ReentrantLock(), time(), on_close, Float64(close_grace))
    handler[] = _interface_handler(state)
    url = "http://" * (host == "::1" ? "[::1]" : host) * ":$bound_port/"
    println("Taxonomy–Ontology Converter running at ", url)
    println("Extraction model: ", LLM.describe_llm(llm))
    flush(stdout)
    window = nothing
    if open == :window
        window = _open_window(url)
        window === nothing && (@info "No Chrome, Edge, Chromium or Brave found; opening a browser tab instead.";
                               _open_browser(url))
    elseif open == :browser
        _open_browser(url)
    end
    return server, window
end

"""
    serve_interface(; open=:window, kwargs...)

Start the interface with `start_interface` and block until it stops. With
`open = :window`, closing the window quits the program (a reload does not).
Ctrl-C quits in every mode. Quitting does not wait for a conversion in progress.
"""
function serve_interface(; open::Symbol=:window, kwargs...)
    server_ref = Ref{Any}(nothing)
    stopping = Threads.Atomic{Bool}(false)
    function stop(reason)
        Threads.atomic_xchg!(stopping, true) && return nothing
        println(reason)
        flush(stdout)
        server_ref[] === nothing || HTTP.forceclose(server_ref[])
        return nothing
    end
    on_close = open == :window ? () -> stop("Window closed; stopping the converter.") : () -> nothing
    server, window = start_interface(; open=open, on_close=on_close, kwargs...)
    server_ref[] = server
    if window !== nothing
        # Where closing the last window ends the browser process (Windows, Linux).
        errormonitor(Threads.@spawn begin
            wait(window)
            stop("Window closed; stopping the converter.")
        end)
    end
    try
        wait(server)
    catch error
        error isa InterruptException || rethrow()
        stop("Stopping the converter.")
    finally
        window !== nothing && process_running(window) && kill(window)
    end
    return nothing
end
