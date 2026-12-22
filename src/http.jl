# HTTP transport: implements the transport accessor interface for HTTP.Request
# and owns the server lifecycle + HTTP-level middleware (error envelope, CORS,
# access log).

rawbody(req::HTTP.Request) = req.body
rawquery(req::HTTP.Request) = querypairs(last(splittarget(req.target)))

# ── request-target parsing ──────────────────────────────────────────────────
# URIs.jl's general parser (regex capture groups, `unescapeuri`, `decodeplus`)
# is dynamically dispatched internally — unresolvable under juliac --trim. A
# request target is a much smaller grammar than a full URI reference, so the
# server side parses it directly: split on '?', percent-decode per component.

"""split a raw request target into its path and query parts (either may be empty)"""
function splittarget(target::AbstractString)
    q = findfirst(==('?'), target)
    q === nothing && return SubString(target), SubString("")
    return SubString(target, firstindex(target), prevind(target, q)),
           SubString(target, nextind(target, q))
end

_hexval(b::UInt8) =
    UInt8('0') <= b <= UInt8('9') ? b - UInt8('0') :
    UInt8('A') <= b <= UInt8('F') ? b - UInt8('A') + 0x0a :
    UInt8('a') <= b <= UInt8('f') ? b - UInt8('a') + 0x0a : 0xff

"""percent-decode one path segment or query component (`plus`: '+' → space)"""
function percentdecode(s::AbstractString; plus::Bool=false)
    bytes = codeunits(s)
    any(b -> b == UInt8('%') || (plus && b == UInt8('+')), bytes) || return String(s)
    out = IOBuffer()
    i, n = 1, length(bytes)
    while i <= n
        b = bytes[i]
        if b == UInt8('%') && i + 2 <= n
            hi, lo = _hexval(bytes[i + 1]), _hexval(bytes[i + 2])
            if hi != 0xff && lo != 0xff
                write(out, hi << 4 | lo)
                i += 3
                continue
            end
        end
        write(out, plus && b == UInt8('+') ? UInt8(' ') : b)
        i += 1
    end
    return String(take!(out))
end

"""
    Servo.pathsegments(target) -> Vector{String}

The path segments the router matches for a request `target`. The query and empty
segments are dropped and each segment is percent-decoded once, so
`"/%76%31//users?x=1"` gives `["v1", "users"]`, and a `/` decoded inside a segment
stays in that segment. Middleware that treats requests differently by path before
the router runs, such as a rate limit or an access log, can classify requests by
these segments to agree with routing.
"""
pathsegments(target::AbstractString) =
    String[percentdecode(s) for s in splitsegments(first(splittarget(target)))]

"""
    Servo.routepath(target) -> String

The canonical path of a request `target` as the router matches it: the query
and empty segments are dropped, each segment is percent-decoded once, and any
`/` decoded inside a segment is written back as `%2F` so splitting on `/`
yields [`Servo.pathsegments`](@ref). For example, `"/%76%31//users?x=1"` gives
`"/v1/users"`, and `"/a%2Fb/c"` gives `"/a%2Fb/c"`.
"""
function routepath(target::AbstractString)::String
    segs = pathsegments(target)
    isempty(segs) && return "/"
    return string("/", join((replace(s, "/" => "%2F") for s in segs), "/"))
end

"""decode a raw query string into ordered key => value pairs"""
function querypairs(query::AbstractString)
    pairs = Pair{String, String}[]
    isempty(query) && return pairs
    for part in split(query, '&'; keepempty=false)
        eq = findfirst(==('='), part)
        if eq === nothing
            push!(pairs, percentdecode(part; plus=true) => "")
        else
            key = SubString(part, firstindex(part), prevind(part, eq))
            value = SubString(part, nextind(part, eq))
            push!(pairs, percentdecode(key; plus=true) => percentdecode(value; plus=true))
        end
    end
    return pairs
end

# Raw handlers and auth schemes receive the request from the type-erased
# HandlerCall slot. `HTTP.Request` is parametric in its body type, so a call on
# the erased value would need run-time dispatch, which juliac --trim cannot
# verify. Narrow first to the request types HTTP.jl's server produces, plus
# in-process requests built with a `String` body. `httponly` (constant-folded
# from the callee's methods) drops the open fallback for callees that only
# accept `HTTP.Request`.
@inline function withrequest(f::F, @nospecialize(req), httponly::Bool) where {F}
    req isa HTTP.Request{HTTP.BytesBody{Vector{UInt8}}} && return f(req)
    req isa HTTP.Request{HTTP.EmptyBody} && return f(req)
    req isa HTTP.Request{HTTP.BytesBody{Base.CodeUnits{UInt8, String}}} && return f(req)
    httponly && error("unsupported HTTP request body type for an HTTP.Request-typed handler")
    return f(req) # other transports' request types
end

"""
    Servo.withrequest(f)

Call `f(request)` with the current raw transport request (see
[`Servo.request`](@ref)). Typed endpoints use it to read the raw request, e.g.
`Servo.withrequest(req::HTTP.Request -> String(req.body))`. On HTTP the request
is narrowed to a concrete type first, so the call stays statically dispatched
under juliac --trim when `f` accepts only `HTTP.Request`.
"""
withrequest(f::F) where {F} = withrequest(f, request(), httponly(f))

# true when the callee accepts `HTTP.Request` but not arbitrary values; inference
# folds `hasmethod` for a concrete callee type
httponly(f) = hasmethod(f, Tuple{HTTP.Request}) && !hasmethod(f, Tuple{Any})
httponly(auth::AuthScheme) = hasmethod(authenticate, Tuple{typeof(auth), HTTP.Request}) &&
    !hasmethod(authenticate, Tuple{typeof(auth), Any})

function bearertoken(@nospecialize(req::HTTP.Request))
    # Reached through checkauth's Any-typed request slot: `@nospecialize` gives
    # one statically-invokable instance, and dispatching the header lookup on
    # the headers vector (not the request) keeps it concrete even though the
    # request type here is the abstract `Request` UnionAll.
    header = strip(String(HTTP.header(req.headers, "Authorization", "")))
    isempty(header) && return nothing
    parts = split(header)
    length(parts) == 2 || return nothing
    lowercase(String(parts[1])) == "bearer" || return nothing
    return String(parts[2])
end

"""
Header that carries the client address set by a trusted proxy, such as
`"Fly-Client-IP"` or `"X-Forwarded-For"`. Empty (the default) trusts only the
transport peer. `Servo.run!` sets it from the `client_ip_header` config key.
"""
const CLIENT_IP_HEADER = Ref("")

function clientip(req::HTTP.Request)
    name = CLIENT_IP_HEADER[]
    if !isempty(name)
        # A proxy appends the address it saw to the end of X-Forwarded-For,
        # sometimes as its own header line; earlier entries and lines come from
        # the client and can be forged.
        values = HTTP.headers(req.headers, name)
        isempty(values) || return String(strip(last(split(last(values), ','))))
    end
    # the context slot is Any-typed; narrowing here keeps `handle`'s client-key
    # conversion statically dispatched under juliac --trim
    ip = get(HTTP.get_request_context(req), :peerip, nothing)
    return ip isa String ? ip : nothing
end

"""
    Servo.httphandler(router; onerror=nothing) -> f(::HTTP.Request)::HTTP.Response

The HTTP request handler for a router: match, `Servo.handle`, and translate
results/errors into HTTP responses. Requests are matched by their
[`Servo.pathsegments`](@ref). `HEAD` requests are routed like `GET`
(HTTP.jl sends no body; a streaming body is closed before it is returned). A 405
response lists the methods the path has routes for in `Allow`.
Errors are serialized into a stable `(; error = (; message, code))` envelope
with the endpoint's format (plain text when no endpoint was matched).

`onerror(exception, endpoint, request)` runs first for every exception,
including Servo's own 404/405/401/400 `HTTPError`s, while the backtrace is still
available. It returns a `Servo.Response` to send, or `nothing` for the default
mapping: `HTTPError` → its status, `ArgumentError` → 400, anything else → a
logged, sanitized 500. `endpoint` is `nothing` when no route matched.

A raw handler may return an `HTTP.Response`. Buffered bodies (strings and byte
vectors) are sent as usual; any other body, such as an SSE stream, is streamed
through a [`Servo.StreamBody`](@ref), so the handler's return type stays a
closed set under juliac --trim. Return a concretely inferred response type:
an abstractly typed `HTTP.Response` (e.g. from a function declared
`::HTTP.Response`) costs a dynamic dispatch.
"""
function httphandler(router::Router; onerror::E=nothing) where {E}
    function respond(req::HTTP.Request)
        ep = nothing
        try
            path, _ = splittarget(req.target)
            segments = pathsegments(req.target)
            method = req.method == "HEAD" ? :GET : routemethod(req.method)
            m = matchroute(router, method, segments)
            m === nothing && throw(HTTPError(404, "no route for $(req.method) $path"))
            m === :method_not_allowed && throw(HTTPError(405, "$(req.method) not allowed for $path";
                headers=["Allow" => join(allowedmethods(router, segments), ", ")]))
            ep, pathparams = m
            resp = handle(ep, pathparams, req)
            resp isa NativeResponse || return httpresponse(resp)
            native = resp.response::HTTP.Response{StreamBody}
            # HTTP.jl's stream server reads a body to its end even for HEAD,
            # and an endless stream (SSE) has no end: close it up front.
            req.method == "HEAD" && HTTP.body_close!(native.body)
            return native
        catch e
            if onerror !== nothing
                r = onerror(e, ep, req)
                r === nothing || return httpresponse(r::Response)
            end
            # Narrow the catch value before reading its fields. A catch value
            # has type Any, so passing it through a generic error-mapping helper
            # leaves dynamic dispatch in every compiled HTTP.Request method.
            # These branches preserve the public policy and keep the transport
            # statically callable under JuliaC --trim.
            if e isa HTTPError
                return errorresponse(ep, e)
            elseif e isa ArgumentError
                return errorresponse(ep, HTTPError(400, argmsg(e)))
            end
            @error "unhandled exception in endpoint $(ep === nothing ? "<unmatched>" : ep.name)" exception=(e, catch_backtrace())
            return errorresponse(ep, HTTPError(500, "internal server error"))
        end
    end
    return function(req::HTTP.Request)
        res = respond(req)
        # An empty buffered body gives HTTP.jl a length of zero. On HEAD the
        # declared length describes the GET representation, including errors.
        if req.method == "HEAD" && res.content_length == 0
            len = tryparse(Int64, strip(HTTP.header(res.headers, "Content-Length", "")))
            len !== nothing && len > 0 && (res.content_length = len)
        end
        return res
    end
end

# Branch on the body union so each HTTP.Response constructor call is concrete,
# and pass the body positionally: HTTP's `body=` keyword adds an `EmptyBody`
# result type. With StreamBody, httphandler returns three concrete response
# types; a fourth would widen to the abstract `HTTP.Response`, leaving the
# server's write path dynamically dispatched under juliac --trim.
function httpresponse(r::Response)
    body = r.body
    body isa String && return HTTP.Response(r.status, body; headers=r.headers)
    return HTTP.Response(r.status, body::Vector{UInt8}; headers=r.headers)
end

"""
    Servo.StreamBody(body::HTTP.AbstractBody)

Any HTTP.jl response body behind one concrete type. Servo wraps streaming
bodies returned by raw handlers in it, so [`Servo.httphandler`](@ref) returns
a closed set of response types and the server's write path stays statically
dispatched under juliac --trim. Each body method calls the wrapped body through
a function pointer specialized on its type (the [`HandlerFn`](@ref) trick).
"""
struct StreamBody <: HTTP.AbstractBody
    read::Ptr{Cvoid}
    close::Ptr{Cvoid}
    closed::Ptr{Cvoid}
    objptr::Ptr{Cvoid}
    root::Any # keeps the wrapped body alive; never dispatched on
end

_bodyread(b::B, dst::Ptr{Cvoid}) where {B} = HTTP.body_read!(b, unsafe_pointer_to_objref(dst)::Vector{UInt8})::Int
_bodyclose(b::B) where {B} = (HTTP.body_close!(b); nothing)
_bodyclosed(b::B) where {B} = HTTP.body_closed(b)::Bool

function StreamBody(b::B) where {B <: HTTP.AbstractBody}
    objref = Base.cconvert(Ref{B}, b)
    return StreamBody(@cfunction(_bodyread, Int, (Ref{B}, Ptr{Cvoid})),
                      @cfunction(_bodyclose, Cvoid, (Ref{B},)),
                      @cfunction(_bodyclosed, Bool, (Ref{B},)),
                      Ptr{Cvoid}(Base.unsafe_convert(Ref{B}, objref)), objref)
end

HTTP.body_read!(s::StreamBody, dst::Vector{UInt8}) =
    GC.@preserve s dst ccall(s.read, Int, (Ptr{Cvoid}, Ptr{Cvoid}), s.objptr, pointer_from_objref(dst))
HTTP.body_close!(s::StreamBody) = GC.@preserve s ccall(s.close, Cvoid, (Ptr{Cvoid},), s.objptr)
HTTP.body_closed(s::StreamBody) = GC.@preserve s ccall(s.closed, Bool, (Ptr{Cvoid},), s.objptr)

function _buffered_http_response(r::HTTP.Response, body::Union{String, Vector{UInt8}})
    headers = r.headers
    if isempty(body) && r.content_length > 0 && isempty(HTTP.header(headers, "Content-Length", ""))
        headers = copy(headers)
        push!(headers, "Content-Length" => string(r.content_length))
    end
    return Response(r.status, body; headers)
end

function _stream_http_response(r::HTTP.Response, body::StreamBody)
    resp = HTTP.Response(r.status, body; reason=r.reason, headers=r.headers,
        trailers=r.trailers, content_length=r.content_length,
        proto_major=r.proto_major, proto_minor=r.proto_minor, close=r.close)
    # set after construction: a Union-typed keyword makes the call dynamic
    resp.request = r.request
    return NativeResponse(resp)
end

# An HTTP.Response returned by a raw handler: buffered bodies become a
# Servo.Response (without copying a byte vector or codeunits string); an
# already-wrapped StreamBody passes straight through; any other body is
# streamed through a StreamBody.
function toresponse(::Format, r::HTTP.Response)
    b = r.body
    b isa String && return _buffered_http_response(r, b)
    b isa Vector{UInt8} && return _buffered_http_response(r, b)
    b isa HTTP.EmptyBody && return _buffered_http_response(r, UInt8[])
    b isa HTTP.BytesBody{Vector{UInt8}} && return _buffered_http_response(r, b.data)
    b isa HTTP.BytesBody{Base.CodeUnits{UInt8, String}} && return _buffered_http_response(r, String(b.data))
    b isa HTTP.BytesBody && return _buffered_http_response(r, Vector{UInt8}(b.data))
    b isa StreamBody && return NativeResponse(r)
    return _stream_http_response(r, StreamBody(b))
end

"""
    Servo.fromhttp(r::HTTP.Response) -> Union{Servo.Response, Servo.NativeResponse}

Convert an `HTTP.Response` whose concrete body type is not statically known
(for example, from a raw handler declared `::HTTP.Response` that returns
several `HTTP.Response` body types) into a `Servo.Response` or
`Servo.NativeResponse` without dynamic dispatch under `juliac --trim=safe`.
Handles `String`, `Vector{UInt8}`, `HTTP.EmptyBody`, `HTTP.BytesBody` over
`Vector{UInt8}` or `Base.CodeUnits{UInt8, String}`, `HTTP.SSEStream`, and
[`Servo.StreamBody`](@ref). Wrap custom streaming bodies in
[`Servo.StreamBody`](@ref) before returning them.
"""
function fromhttp(@nospecialize(r::HTTP.Response))::Union{Response, NativeResponse}
    r isa HTTP.Response{String} && return _buffered_http_response(r, r.body)
    r isa HTTP.Response{Vector{UInt8}} && return _buffered_http_response(r, r.body)
    r isa HTTP.Response{HTTP.EmptyBody} && return _buffered_http_response(r, UInt8[])
    r isa HTTP.Response{HTTP.BytesBody{Vector{UInt8}}} &&
        return _buffered_http_response(r, r.body.data)
    r isa HTTP.Response{HTTP.BytesBody{Base.CodeUnits{UInt8, String}}} &&
        return _buffered_http_response(r, String(r.body.data))
    r isa HTTP.Response{StreamBody} && return NativeResponse(r)
    r isa HTTP.Response{HTTP.SSEStream} && return _stream_http_response(r, StreamBody(r.body))
    throw(ArgumentError("unsupported HTTP.Response body type in Servo.fromhttp; wrap custom streaming bodies in Servo.StreamBody"))
end

"""
    Servo.HTTPResponse

The closed union of concrete `HTTP.Response` types returned by
[`Servo.httphandler`](@ref) and Servo's HTTP middleware (`String`,
`Vector{UInt8}`, and [`Servo.StreamBody`](@ref)). Middleware chains targeting
`juliac --trim=safe` can annotate or narrow their return type to
`Servo.HTTPResponse` so HTTP.jl's write path stays statically dispatched.
"""
const HTTPResponse = Union{
    HTTP.Response{String},
    HTTP.Response{Vector{UInt8}},
    HTTP.Response{StreamBody},
}

function errorresponse(ep::Union{Endpoint, Nothing}, e::HTTPError)
    status, message = e.status, e.message
    headers = Pair{String, String}["Content-Type" =>
        ep === nothing ? "text/plain; charset=utf-8" : mime(ep.format)]
    ebody = e.body
    body::Union{String, Vector{UInt8}} = if ebody !== nothing
        ebody
    elseif ep !== nothing
        try
            errorbody(ep.format, message, status)
        catch
            message
        end
    else
        message
    end
    # app headers replace defaults of the same name and may repeat (Set-Cookie)
    filter!(d -> !any(h -> lowercase(h.first) == lowercase(d.first), e.headers), headers)
    append!(headers, e.headers)
    return httpresponse(Response(status, body; headers))
end

function _ensure_vary_origin!(headers)
    HTTP.headercontains(headers, "Vary", "Origin") && return
    HTTP.headercontains(headers, "Vary", "*") && return
    values = HTTP.headers(headers, "Vary")
    filter!(!isempty, values)
    push!(values, "Origin")
    HTTP.setheader(headers, "Vary" => join(values, ", "))
    return nothing
end

const CORS_ALLOW_HEADERS = "Origin, X-Requested-With, Content-Type, Accept, Authorization"
const CORS_ALLOW_METHODS = "GET, POST, PUT, DELETE, PATCH, QUERY, OPTIONS"

"""
    Servo.cors_middleware(handler, origins=nothing)

Answer CORS preflight (`OPTIONS`) requests with a 204 and add CORS headers to
responses. With `origins === nothing`, every origin may read responses, but
without credentials (`Access-Control-Allow-Origin: *`), so browsers don't send
cookies and other sites can't read a signed-in user's data. With a list, only
exact matches are allowed: an allowed `Origin` is echoed back with credentials
allowed, and every response carries `Vary: Origin`.

Preflight responses allow the headers the browser asked for.
"""
cors_middleware(handler, origins::Union{Nothing, Vector{String}}=nothing) =
    CORSHandler(handler, true, origins)

# The middleware are callable structs with an `enabled` flag, so `serve!` builds
# one concrete handler type whatever its `cors`/`accesslog` settings are.
struct CORSHandler{H}
    handler::H
    enabled::Bool
    origins::Union{Nothing, Vector{String}}
end

function (h::CORSHandler)(req::HTTP.Request)
    h.enabled || return h.handler(req)
    preflight = req.method == "OPTIONS"
    # Answer preflight directly so endpoints never deal with OPTIONS. A
    # byte-vector body keeps this one of httphandler's three response types.
    resp = preflight ? HTTP.Response(204, UInt8[]) : h.handler(req)
    origins = h.origins
    if origins === nothing
        HTTP.setheader(resp.headers, "Access-Control-Allow-Origin" => "*")
    else
        # The response depends on Origin even when it is denied, so shared
        # caches must not reuse it across origins.
        _ensure_vary_origin!(resp.headers)
        origin = HTTP.header(req.headers, "Origin", "")
        (isempty(origin) || !(origin in origins)) && return resp
        HTTP.setheader(resp.headers, "Access-Control-Allow-Origin" => origin)
        HTTP.setheader(resp.headers, "Access-Control-Allow-Credentials" => "true")
    end
    if preflight
        requested = HTTP.header(req.headers, "Access-Control-Request-Headers", "")
        HTTP.setheader(resp.headers, "Access-Control-Allow-Headers" =>
            isempty(requested) ? CORS_ALLOW_HEADERS : requested)
        HTTP.setheader(resp.headers, "Access-Control-Allow-Methods" => CORS_ALLOW_METHODS)
    end
    return resp
end

accesslog_middleware(handler) = AccessLogHandler(handler, true)

struct AccessLogHandler{H}
    handler::H
    enabled::Bool
end

function (h::AccessLogHandler)(req::HTTP.Request)
    h.enabled || return h.handler(req)
    start = time()
    resp = h.handler(req)
    # The path only: query strings can carry tokens or personal data.
    path, _ = splittarget(req.target)
    @info "$(req.method) $path" status=resp.status duration_ms=round(Int, (time() - start) * 1000)
    return resp
end

"""
    Servo.serve!(router=Servo.ROUTER; host="0.0.0.0", port=8080, middleware=identity,
                 onerror=nothing, cors=false, accesslog=false, kw...)

Start (non-blocking) an HTTP server for a router and return the server handle
(`wait` it to block, `close` it to stop). Prefer [`Servo.run!`](@ref), which also
loads config and applies profile conventions; `serve!` is the bare transport
entrypoint. Remaining `kw` pass through to `HTTP.listen!`.

`middleware` is called once with Servo's HTTP request handler and must return a
request handler. It can mount a protocol-native handler before Servo routing,
including handlers that return streaming HTTP response bodies. Servo's CORS and
access-log middleware wrap the result, so they also cover mounted paths.

`onerror` maps exceptions to responses; see [`Servo.httphandler`](@ref).

`cors` is `false` (no CORS headers), `true` (every origin, without credentials),
or a `Vector{String}` of allowed origins (with credentials); see
[`Servo.cors_middleware`](@ref).
"""
function serve!(router::Router=ROUTER; host="0.0.0.0", port::Integer=8080,
                middleware::M=identity, onerror::E=nothing, cors::Union{Bool, Vector{String}}=false,
                accesslog::Bool=false, kw...) where {M, E}
    mounted = middleware(httphandler(router; onerror))
    applicable(mounted, HTTP.Request("GET", "/")) || throw(ArgumentError(
        "middleware must return a handler callable with an HTTP.Request",
    ))
    handler = AccessLogHandler(
        CORSHandler(mounted, cors !== false, cors isa Vector{String} ? cors : nothing),
        accesslog,
    )

    # Use HTTP.jl's stream server because it exposes the transport peer before
    # the request handler runs. The public `peeraddr` API works for HTTP/1 and
    # HTTP/2, including TLS connections.
    return HTTP.listen!(host, port; kw...) do stream
        # Capture a String, not the optional peer address, so the request
        # closure has one concrete type.
        peer = HTTP.peeraddr(stream)
        peerip = peer === nothing ? "" : String(_peerip(peer))
        requesthandler = HTTP.streamhandler() do req
            isempty(peerip) || (HTTP.get_request_context(req)[:peerip] = peerip)
            return handler(req)
        end
        return requesthandler(stream)
    end
end

function _peerip(peer)
    endpoint = string(peer)
    if startswith(endpoint, '[')
        closing = findfirst(==(']'), endpoint)
        closing === nothing || return endpoint[2:prevind(endpoint, closing)]
    end
    parts = rsplit(endpoint, ':'; limit=2)
    return length(parts) == 2 ? first(parts) : endpoint
end

"""the local port a server (returned by `serve!`/`run!`) is bound to"""
port(server::HTTP.Server) = HTTP.port(server)
