# JuliaC --trim=safe workload for Servo's core machinery: endpoint declaration
# (macros + validation), routing, the type-erased handler path (HandlerFn),
# statically-bound argument extraction/coercion, auth, public rate limiting,
# formats (TextFormat + the JSON extension), the concrete HTTP transport,
# Figgy-backed config loading, and a server started with `run!`.
#
# The app is built at *runtime* (from main), the required pattern for endpoints:
# their type-erased handlers capture function pointers that would go stale if
# baked into a compile-time image. Requests are dispatched through endpoints
# returned by `matchroute` — the erased handler path needs no concretely-typed
# endpoint references.
#
# Known upstream trim limitations (allowlisted by the harness, see
# trim_compile_tests.jl): ScopedValues.jl forwards to Base.ScopedValues on
# current Julia, whose scope storage is not yet trim-verifiable. Typed
# `JSON.parse` materialization is likewise a known JSON.jl gap, so the JSON
# format is exercised on the write side (TextFormat covers body binding).
using Servo, HTTP, JSON

struct TrimRequest
    query::Vector{Pair{String, String}}
    body::Union{Nothing, String}
    ip::Union{Nothing, String}
end
TrimRequest(; query = Pair{String, String}[], body = nothing, ip = nothing) =
    TrimRequest(query, body, ip)
Servo.rawquery(r::TrimRequest) = r.query
Servo.rawbody(r::TrimRequest) = r.body
Servo.clientip(r::TrimRequest) = r.ip

struct TrimAuth <: Servo.AuthScheme
    key::String
end
Servo.authenticate(a::TrimAuth, req::TrimRequest) =
    any(kv -> kv.first == "key" && kv.second == a.key, req.query) ? "trim-user" : nothing

# A scheme typed on the real HTTP request, as HTTP apps write them.
struct TrimHTTPAuth <: Servo.AuthScheme end
Servo.authenticate(::TrimHTTPAuth, req::HTTP.Request) =
    HTTP.header(req.headers, "X-Key", "") == "k" ? "http-user" : nothing

# A custom streaming body, like an app's own SSE body: emits `n` ticks.
mutable struct TickBody <: HTTP.AbstractBody
    n::Int
    closed::Bool
end
function HTTP.body_read!(b::TickBody, dst::Vector{UInt8})
    (b.closed || b.n == 0) && return 0
    b.n -= 1
    msg = codeunits("data: tick\n\n")
    copyto!(dst, 1, msg, 1, length(msg))
    return length(msg)
end
HTTP.body_close!(b::TickBody) = (b.closed = true; nothing)
HTTP.body_closed(b::TickBody) = b.closed

struct TrimWidget
    id::Int
    tags::Vector{String}
end

const NOPARAMS = Dict{Symbol, String}()

function _trim_assert(condition::Bool, msg::AbstractString)::Nothing
    condition || error(msg)
    return nothing
end

function _expect_httperror(f, status::Int, msg::AbstractString)::Nothing
    try
        f()
        error("$msg: expected HTTPError($status)")
    catch e
        e isa Servo.HTTPError || rethrow()
        e.status == status || error("$msg: expected status $status, got $(e.status)")
    end
    return nothing
end

function _expect_argumenterror(f, msg::AbstractString)::Nothing
    try
        f()
        error("$msg: expected ArgumentError")
    catch e
        e isa ArgumentError || rethrow()
    end
    return nothing
end

function _buildapp()
    r = Servo.Router()
    Servo.@GET r "/items/{id}" public format=Servo.TextFormat() function getitem(
            id::Int; verbose::Bool=false, tags::Vector{String}=String[],
            limit::Union{Nothing, Int}=nothing, owner::String)
        "id=$id verbose=$verbose tags=$(join(tags, '|')) limit=$limit owner=$owner"
    end
    Servo.@DELETE r "/items/{id}" public format=Servo.TextFormat() function rmitem(id::Int)
        nothing
    end
    Servo.@POST r "/echo" public format=Servo.TextFormat() function echo(msg::String)
        Servo.Response(201, uppercase(msg))
    end
    Servo.@QUERY r "/search" public format=Servo.TextFormat() function search(needle::String; limit::Int=3)
        "found:$needle:$limit"
    end
    Servo.@GET r "/widgets/{id}" public function getwidget(id::Int; dry::Bool=false)
        (; ok = !dry, id, n = 2)
    end
    Servo.@GET r "/secret" TrimAuth("open-sesame") format=Servo.TextFormat() function secret()
        Servo.principal() isa String && Servo.request() isa TrimRequest ? "granted" : "no-context"
    end
    Servo.@GET r "/pub" public format=Servo.TextFormat() function pub()
        Servo.request() isa HTTP.Request ? Servo.withrequest((req::HTTP.Request) -> "ok") : "ok"
    end
    Servo.@GET r "/explicit-error" public format=Servo.TextFormat() function expliciterror()
        throw(Servo.HTTPError(422, "custom response"))
    end
    Servo.@POST r "/argument-error" public format=Servo.TextFormat() function argumenterror(msg::String)
        throw(ArgumentError("invalid $msg"))
    end
    Servo.@GET r "/internal-error" public format=Servo.TextFormat() function internalerror()
        error("private failure")
    end
    Servo.@GET r "/docs/{page...}" public format=Servo.TextFormat() function docpage(page::String)
        "doc:$page"
    end
    # typing the request argument is what keeps the raw-handler call statically
    # resolvable under trim (untyped handlers work, at the cost of one dynamic call)
    Servo.register!(r, :GET, "/mirror/{id}/**", function mirror(req::TrimRequest)
        Servo.request() === req || return Servo.Response(500, "wrong request")
        Servo.Response(200, "mirror:" * Servo.pathparams()[:id])
    end; auth=Servo.Public())
    # The HTTP-typed raw handler and scheme an HTTP.Router migration produces.
    Servo.register!(r, :GET, "/http-raw/{id}", function httpraw(req::HTTP.Request)
        Servo.Response(200, "raw:" * Servo.pathparams()[:id] * ":" * String(Servo.principal()::String))
    end; auth=TrimHTTPAuth())
    # an HTTP.Response from a raw handler, and an HTTPError with headers
    Servo.register!(r, :GET, "/http-native", function httpnative(req::HTTP.Request)
        HTTP.Response(201, ["X-Made" => "yes"], "made")
    end; auth=Servo.Public())
    Servo.register!(r, :GET, "/stream", function stream(req::HTTP.Request)
        HTTP.Response(200, TickBody(2, false); headers=["Content-Type" => "text/event-stream"])
    end; auth=Servo.Public())
    Servo.register!(r, :GET, "/routeof/{id}", function routeof(req::HTTP.Request)
        ep = Servo.endpoint()::Servo.Endpoint
        Servo.Response(200, ep.path)
    end; auth=Servo.Public())
    Servo.register!(r, :GET, "/challenge", function challenge(req::HTTP.Request)
        throw(Servo.HTTPError(401, "no"; headers=["WWW-Authenticate" => "Bearer"], body="{}"))
    end; auth=Servo.Public(ratelimit=false))
    Servo.register!(r, :GET, "/head-empty", function headempty(req::HTTP.Request)
        HTTP.Response(200, HTTP.EmptyBody(); headers=["Content-Type" => "application/octet-stream"], content_length=Int64(9876))
    end; auth=Servo.Public())
    Servo.register!(r, :GET, "/binary-error", function binerror(req::HTTP.Request)
        throw(Servo.HTTPError(400; headers=["Content-Type" => "application/octet-stream"], body=UInt8[0x01, 0x02]))
    end; auth=Servo.Public())
    Servo.register!(r, :GET, "/fromhttp/{kind}", function fromhttp_route(req::HTTP.Request)
        kind = Servo.pathparams()[:kind]
        resp = kind == "str" ? HTTP.Response(200, "ok-str") :
            kind == "empty" ? HTTP.Response(204) :
            kind == "bytes" ? HTTP.Response(200, HTTP.BytesBody(codeunits("cu"))) :
            HTTP.Response(200, Servo.StreamBody(TickBody(1, false)))
        # Force the same abstract input as a handler with an erased return type.
        return Servo.fromhttp(Base.inferencebarrier(resp)::HTTP.Response)
    end; auth=Servo.Public())
    return r
end

# requests dispatch through matchroute results: Endpoint is a concrete struct,
# so this needs no per-endpoint typed references
function _getep(r::Servo.Router, method::String, path::String)
    m = Servo.matchroute(r, method, path)
    m isa Tuple || error("no route for $method $path")
    return m[1], m[2]
end

function _trim_routing(r::Servo.Router)::Nothing
    ep, pp = _getep(r, "GET", "/items/42")
    _trim_assert(ep.name == "getitem", "route name")
    _trim_assert(pp[:id] == "42", "path param captured")
    _trim_assert(Servo.matchroute(r, "PUT", "/items/42") === :method_not_allowed, "405")
    _trim_assert(Servo.matchroute(r, "GET", "/nope") === nothing, "404")
    _trim_assert(first(r.endpoints) === ep, "first registered endpoint")
    _trim_assert(Servo.pathsegments("/%76%31//items/a%2Fb?x=1") == ["v1", "items", "a/b"], "path segments")
    _trim_assert(Servo.routepath("/%76%31//items/a%2Fb?x=1") == "/v1/items/a%2Fb", "route path")
    _trim_assert(Servo.routepath("/?x=1") == "/", "root route path")
    _trim_assert(Servo.routepath("/%252F/%3f") == "/%252F/%3F", "escaped route path")

    # catch-all: binds the slash-joined remainder, needs at least one segment
    ep, pp = _getep(r, "GET", "/docs/guide/intro")
    _trim_assert(pp[:page] == "guide/intro", "catch-all capture")
    resp = Servo.handle(ep, pp, TrimRequest())
    _trim_assert(resp.status == 200 && resp.body == "doc:guide/intro", "catch-all bound value")
    _trim_assert(Servo.matchroute(r, "GET", "/docs") === nothing, "catch-all needs a segment")

    # raw handler: pathparams() ambient access, Response passthrough
    ep, pp = _getep(r, "GET", "/mirror/9/x/y")
    resp = Servo.handle(ep, pp, TrimRequest())
    _trim_assert(resp.status == 200 && resp.body == "mirror:9", "raw handler")
    _trim_assert(Servo.request() === nothing, "raw request scope cleared")
    _trim_assert(isempty(Servo.pathparams()), "raw path scope cleared")
    return nothing
end

function _trim_http_transport(r::Servo.Router)::Nothing
    handler = Servo.httphandler(r)

    # EmptyBody requests cover routing failures plus explicit, default, and
    # sanitized endpoint errors through the real HTTP transport.
    response = handler(HTTP.Request("GET", "/missing"))
    _trim_assert(response.status == 404, "HTTP transport 404 status")
    _trim_assert(String(response.body) == "no route for GET /missing", "HTTP transport 404 body")

    response = handler(HTTP.Request("GET", "/explicit-error"))
    _trim_assert(response.status == 422, "HTTP transport explicit error status")
    _trim_assert(String(response.body) == "custom response", "HTTP transport explicit error body")

    response = handler(HTTP.Request("GET", "/internal-error"))
    _trim_assert(response.status == 500, "HTTP transport internal error status")
    _trim_assert(String(response.body) == "internal server error", "HTTP transport hides internal errors")

    # A body-bearing request produces a separate HTTP.Request specialization.
    # It must retain the same ArgumentError-to-400 policy without dynamic
    # dispatch from the handler's catch block.
    response = handler(HTTP.Request("POST", "/argument-error", HTTP.Headers(), "request"))
    _trim_assert(response.status == 400, "HTTP body transport argument error status")
    _trim_assert(String(response.body) == "invalid request", "HTTP body transport argument error body")

    # HTTP-typed raw handlers and auth schemes, for both request body types
    # HTTP.jl's server produces.
    response = handler(HTTP.Request("GET", "/http-raw/5", ["X-Key" => "k"]))
    _trim_assert(response.status == 200, "HTTP raw handler status")
    _trim_assert(String(response.body) == "raw:5:http-user", "HTTP raw handler body")
    response = handler(HTTP.Request("GET", "/http-raw/5", ["X-Key" => "k"], UInt8[]))
    _trim_assert(response.status == 200, "HTTP raw handler with a byte body")
    response = handler(HTTP.Request("GET", "/http-raw/5"))
    _trim_assert(response.status == 401, "HTTP auth scheme denies")
    response = handler(HTTP.Request("HEAD", "/http-raw/5", ["X-Key" => "k"]))
    _trim_assert(response.status == 200, "HEAD routes like GET")

    response = handler(HTTP.Request("GET", "/http-native"))
    _trim_assert(response.status == 201 && String(response.body) == "made", "HTTP.Response passthrough")
    _trim_assert(HTTP.header(response, "X-Made") == "yes", "HTTP.Response headers")
    # a streaming body passes through httphandler behind one concrete type
    response = handler(HTTP.Request("GET", "/stream"))
    _trim_assert(response.status == 200, "stream status")
    buf = Vector{UInt8}(undef, 64)
    n = HTTP.body_read!(response.body, buf)
    _trim_assert(String(buf[1:n]) == "data: tick\n\n", "stream body")
    _trim_assert(!HTTP.body_closed(response.body), "stream open")
    HTTP.body_close!(response.body)
    _trim_assert(HTTP.body_closed(response.body), "stream closed")

    response = handler(HTTP.Request("PUT", "/http-native"))
    _trim_assert(response.status == 405, "HTTP transport 405 status")
    _trim_assert(HTTP.header(response, "Allow") == "GET, HEAD", "405 lists the allowed methods")
    response = handler(HTTP.Request("GET", "/routeof/3"))
    _trim_assert(String(response.body) == "/routeof/{id}", "matched endpoint is ambient")

    response = handler(HTTP.Request("GET", "/challenge"))
    _trim_assert(response.status == 401 && HTTP.header(response, "WWW-Authenticate") == "Bearer",
                 "HTTPError headers")

    response = handler(HTTP.Request("HEAD", "/head-empty"))
    _trim_assert(response isa Servo.HTTPResponse, "HEAD response matches Servo.HTTPResponse")
    _trim_assert(response.status == 200 && response.content_length == 9876, "HEAD preserves Content-Length")

    response = handler(HTTP.Request("GET", "/binary-error"))
    _trim_assert(response isa Servo.HTTPResponse && response.status == 400 && length(response.body) == 2,
                 "binary HTTPError body")

    response = handler(HTTP.Request("GET", "/fromhttp/str"))
    _trim_assert(response isa Servo.HTTPResponse && String(response.body) == "ok-str", "fromhttp String")
    response = handler(HTTP.Request("GET", "/fromhttp/empty"))
    _trim_assert(response isa Servo.HTTPResponse && response.status == 204, "fromhttp EmptyBody")
    response = handler(HTTP.Request("GET", "/fromhttp/bytes"))
    _trim_assert(response isa Servo.HTTPResponse && String(response.body) == "cu", "fromhttp CodeUnits BytesBody")
    response = handler(HTTP.Request("GET", "/fromhttp/stream"))
    _trim_assert(response isa Servo.HTTPResponse && response.status == 200, "fromhttp StreamBody")
    HTTP.body_close!(response.body)

    cors = Servo.cors_middleware(
        req -> HTTP.Response(200, ["Vary" => "Origin"], "ok"),
        ["https://app.example.com"],
    )
    cors_resp = cors(HTTP.Request("GET", "/", ["Origin" => "https://app.example.com"]))
    _trim_assert(HTTP.header(cors_resp, "Vary") == "Origin", "CORS Vary deduplicated")

    # onerror maps exceptions, including Servo's own 404
    mapped = Servo.httphandler(r; onerror = function (e, ep, req)
        e isa Servo.HTTPError && e.status == 404 && return Servo.Response(404, "{}")
        return nothing
    end)
    _trim_assert(String(mapped(HTTP.Request("GET", "/nope")).body) == "{}", "onerror 404")
    _trim_assert(mapped(HTTP.Request("GET", "/internal-error")).status == 500, "onerror default")
    return nothing
end

# A real server started the way apps start one, through `run!` and `serve!`:
# the server's write path must stay statically dispatched for every response
# type, streams included.
function _trim_http_server(r::Servo.Router)::Nothing
    server = Servo.run!("ServoTrim"; router = r, host = "127.0.0.1", port = 0, log = false)
    try
        base = "http://127.0.0.1:$(Servo.port(server))"
        response = HTTP.get(base * "/stream"; status_exception=false)
        _trim_assert(response.status == 200, "served stream status")
        _trim_assert(String(response.body) == "data: tick\n\ndata: tick\n\n", "served stream body")
        response = HTTP.get(base * "/pub"; status_exception=false)
        _trim_assert(String(response.body) == "ok", "served buffered body")
        response = HTTP.get(base * "/status"; status_exception=false)
        _trim_assert(String(response.body) == "ok", "served builtin status")
    finally
        close(server)
    end
    return nothing
end

function _trim_binding(r::Servo.Router)::Nothing
    ep, _ = _getep(r, "GET", "/items/7")
    resp = Servo.handle(ep, Dict(:id => "7"),
        TrimRequest(; query = ["owner" => "jake", "verbose" => "true", "tags" => "a,b", "limit" => "3"]))
    _trim_assert(resp.status == 200, "getitem status")
    _trim_assert(resp.body == "id=7 verbose=true tags=a|b limit=3 owner=jake", "getitem body")
    resp = Servo.handle(ep, Dict(:id => "7"), TrimRequest(; query = ["owner" => "jake"]))
    _trim_assert(resp.body == "id=7 verbose=false tags= limit=nothing owner=jake", "getitem defaults")

    _expect_httperror(400, "missing required query param") do
        Servo.handle(ep, Dict(:id => "7"), TrimRequest())
    end
    _expect_httperror(400, "bad path param") do
        Servo.handle(ep, Dict(:id => "abc"), TrimRequest(; query = ["owner" => "j"]))
    end
    _expect_httperror(400, "bad query param") do
        Servo.handle(ep, Dict(:id => "7"), TrimRequest(; query = ["owner" => "j", "limit" => "many"]))
    end

    # nothing -> 204; Servo.Response passthrough; empty body -> 400
    epdel, _ = _getep(r, "DELETE", "/items/1")
    _trim_assert(Servo.handle(epdel, Dict(:id => "1"), TrimRequest()).status == 204, "204")
    epecho, _ = _getep(r, "POST", "/echo")
    resp = Servo.handle(epecho, NOPARAMS, TrimRequest(; body = "hey"))
    _trim_assert(resp.status == 201 && resp.body == "HEY", "response passthrough")
    _expect_httperror(400, "missing body") do
        Servo.handle(epecho, NOPARAMS, TrimRequest())
    end

    # the QUERY method binds a body plus query parameters
    epq, _ = _getep(r, "QUERY", "/search")
    resp = Servo.handle(epq, NOPARAMS, TrimRequest(; body = "needle", query = ["limit" => "5"]))
    _trim_assert(resp.body == "found:needle:5", "QUERY binding")
    return nothing
end

function _trim_json(r::Servo.Router)::Nothing
    _trim_assert(JSON.json(TrimWidget(1, ["x"])) == "{\"id\":1,\"tags\":[\"x\"]}", "json struct write")
    ep, _ = _getep(r, "GET", "/widgets/9")
    resp = Servo.handle(ep, Dict(:id => "9"), TrimRequest())
    _trim_assert(resp.status == 200, "json status")
    _trim_assert(resp.headers == ["Content-Type" => "application/json; charset=utf-8"], "json content type")
    _trim_assert(resp.body == "{\"ok\":true,\"id\":9,\"n\":2}", "json response")
    resp = Servo.handle(ep, Dict(:id => "9"), TrimRequest(; query = ["dry" => "true"]))
    _trim_assert(resp.body == "{\"ok\":false,\"id\":9,\"n\":2}", "json response with query")
    return nothing
end

function _trim_auth_and_ratelimit(r::Servo.Router)::Nothing
    ep, _ = _getep(r, "GET", "/secret")
    resp = Servo.handle(ep, NOPARAMS, TrimRequest(; query = ["key" => "open-sesame"]))
    _trim_assert(resp.body == "granted", "scoped principal and request")
    _trim_assert(Servo.principal() === nothing, "principal cleared outside request")
    _trim_assert(Servo.request() === nothing, "request cleared outside request")
    _trim_assert(isempty(Servo.pathparams()), "path params cleared outside request")
    _expect_httperror(401, "bad credentials") do
        Servo.handle(ep, NOPARAMS, TrimRequest(; query = ["key" => "wrong"]))
    end

    rl = Servo.RateLimiter(; rps = 10.0, burst = 2.0)
    _trim_assert(Servo.allow!(rl, ("a", "1.2.3.4")), "bucket 1")
    _trim_assert(Servo.allow!(rl, ("a", "1.2.3.4")), "bucket 2")
    _trim_assert(!Servo.allow!(rl, ("a", "1.2.3.4")), "bucket exhausted")
    _trim_assert(Servo.allow!(rl, ("a", "5.6.7.8")), "separate key")

    pub, _ = _getep(r, "GET", "/pub")
    Servo.PUBLIC_RATE_LIMITER[] = Servo.RateLimiter(; rps = 0.1, burst = 1.0)
    try
        _trim_assert(Servo.handle(pub, NOPARAMS, TrimRequest(; ip = "1.2.3.4")).status == 200, "public ok")
        _expect_httperror(429, "public rate limited") do
            Servo.handle(pub, NOPARAMS, TrimRequest(; ip = "1.2.3.4"))
        end
    finally
        Servo.PUBLIC_RATE_LIMITER[] = nothing
    end
    return nothing
end

function _trim_validation()::Nothing
    # explicit stub binders: hand-constructed endpoints default to the
    # reflective GenericBinder, which is deliberately not trim-verifiable
    stub = Servo.Binder((fmt, pp, q, b) -> nothing)
    _expect_argumenterror("missing auth") do
        Servo.Endpoint(; method = :GET, path = "/x", target = () -> 1,
            binder = stub, format = Servo.TextFormat())
    end
    _expect_argumenterror("body arg on GET") do
        Servo.Endpoint(; method = :GET, path = "/x", target = () -> 1,
            params = [Servo.Param(:b, String, :body)], binder = stub,
            auth = Servo.Public(), format = Servo.TextFormat())
    end
    _expect_argumenterror("path/arg mismatch") do
        Servo.Endpoint(; method = :GET, path = "/a/{id}", target = () -> 1,
            binder = stub, auth = Servo.Public(), format = Servo.TextFormat())
    end
    return nothing
end

function _writefile(path::String, content::String)::Nothing
    # avoid the vararg `open(f, path, mode...)` method: its splat is dynamic under trim
    io = open(path, "w")
    write(io, content)
    close(io)
    return nothing
end

function _trim_config()::Nothing
    # ambient env would (correctly) override the config files; scrub for determinism
    delete!(ENV, "PORT")
    delete!(ENV, "PROFILE")
    delete!(ENV, "VERSION")
    configdir = mktempdir()
    _writefile(joinpath(configdir, "config.toml"), "greeting = \"base\"\nport = 8080\n")
    _writefile(joinpath(configdir, "config-trimtest.toml"), "greeting = \"hello trim\"\n\n[database]\nhost = \"localhost\"\n")
    _writefile(joinpath(configdir, ".config-trimtest.toml"), "apikey = \"shh\"\n")
    prof = Servo.loadconfig!(; profile = "trimtest", configdir, log = false)
    _trim_assert(prof == "trimtest", "profile resolved")
    _trim_assert(Servo.profile() == "trimtest", "profile()")
    _trim_assert((Servo.config("greeting")::String) == "hello trim", "profile overrides base")
    _trim_assert((Servo.config("database.host")::String) == "localhost", "dotted key")
    _trim_assert((Servo.config("apikey")::String) == "shh", "secrets file")
    _trim_assert((Servo.config("port")::Int) == 8080, "base config")
    _trim_assert((Servo.config("missing", "fallback")::String) == "fallback", "default")
    rm(configdir; recursive = true, force = true)
    return nothing
end

function run_servo_trim_sample()::Nothing
    r = _buildapp()
    _trim_routing(r)
    _trim_binding(r)
    _trim_json(r)
    _trim_auth_and_ratelimit(r)
    _trim_http_transport(r)
    _trim_http_server(r)
    _trim_validation()
    _trim_config()
    return nothing
end

function @main(args::Vector{String})::Cint
    _ = args
    run_servo_trim_sample()
    return 0
end

Base.Experimental.entrypoint(main, (Vector{String},))
