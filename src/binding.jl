# ── transport interface ─────────────────────────────────────────────────────
# A transport teaches Servo how to read its request type by implementing these
# three accessors; everything else (binding, coercion, auth, dispatch) is generic.

"""
    Servo.rawbody(request) -> AbstractVector{UInt8} | AbstractString | nothing

The raw request payload, or `nothing`/empty when the request has none. Implemented
by each transport for its concrete request type.
"""
function rawbody end

"""
    Servo.rawquery(request) -> iterable of String => String pairs

The request's query/request parameters as key => value string pairs (repeated keys
allowed; the first occurrence wins). Implemented by each transport.
"""
function rawquery end

"""
    Servo.clientip(request)

Best-effort client address used to key public-endpoint rate limiting. Defaults to
`nothing`, which pools all clients into a single bucket.
"""
clientip(request) = nothing

"""
    Servo.Response(status, body=""; headers=[])

Transport-neutral response a handler may return to control status and headers.
`body` must already be serialized (a string or bytes). Handlers that return any
other value get automatic serialization via the endpoint's `Format` and a 200
(or 204 for `nothing`).
"""
struct Response
    status::Int
    headers::Vector{Pair{String, String}}
    body::Union{String, Vector{UInt8}}
end
Response(status::Integer, body::Union{AbstractString, AbstractVector{UInt8}}=UInt8[];
         headers::AbstractVector=Pair{String, String}[]) =
    Response(status, convert(Vector{Pair{String, String}}, headers),
             body isa AbstractString ? String(body) : body isa Vector{UInt8} ? body : Vector{UInt8}(body))

"""
    Servo.header(response::Servo.Response, name, default="") -> String

The value of a response header, matching `name` case-insensitively.
"""
function header(r::Response, name::AbstractString, default::AbstractString="")
    for (k, v) in r.headers
        lowercase(k) == lowercase(name) && return v
    end
    return String(default)
end

# A transport-native response a raw handler returned (on HTTP: a streaming
# `HTTP.Response`), passed to the transport unchanged.
struct NativeResponse
    response::Any
end

# ── request handling ────────────────────────────────────────────────────────

"""
    Servo.handle(endpoint, pathparams, request) -> Union{Servo.Response, Servo.NativeResponse}

The generic request pipeline entrypoint, shared by all transports. Extracts the
query pairs and client address, plus body bytes for bound endpoints, from the
(concretely typed) transport request, then invokes the endpoint's type-erased
handler, which authenticates (or rate-limits a public endpoint), binds the
target function's arguments, and packages the result. Streaming HTTP responses
are returned in a `NativeResponse`. Transports translate request failures such
as `HTTPError` into their wire format.
"""
function handle(ep::Endpoint, pathparams::AbstractDict{Symbol, <:AbstractString}, req)
    pp = pathparams isa Dict{Symbol, String} ? pathparams :
        Dict{Symbol, String}(k => String(v) for (k, v) in pathparams)
    query = Dict{String, String}()
    for (k, v) in rawquery(req)
        haskey(query, k) || (query[String(k)] = String(v))
    end
    raw = ep.binder === nothing ? nothing : rawbody(req)
    body = raw === nothing ? UInt8[] :
        raw isa Vector{UInt8} ? raw :
        raw isa AbstractVector{UInt8} ? Vector{UInt8}(raw) :
        Vector{UInt8}(codeunits(String(raw)))
    ip = clientip(req)
    ipstr = ip === nothing ? "" : ip isa String ? ip : string(ip)
    return ep.handler(ep, pp, query, body, ipstr, req)
end

"""
The per-endpoint request pipeline, wrapped in a [`HandlerFn`](@ref) at endpoint
construction: auth (or public rate limiting), ambient request context, argument
binding via the endpoint's binder, and result packaging — all statically
compiled against the endpoint's concrete binder/auth/format types.
"""
struct RequestHandler{B, A <: AuthScheme, S <: Format} <: Function
    name::String
    binder::B
    auth::A
    format::S
end

function (h::RequestHandler)(call::HandlerCall)
    pr = checkauth(h.name, h.auth, call)
    context = RequestContext(pr, call.req, call.pathparams, call.query, call.endpoint)
    return @with REQUEST_CONTEXT => context begin
        toresponse(h.format, h.binder(h.format, call.pathparams, call.query, call.body))
    end
end

"""
The pipeline for raw-handler routes (see `Servo.register!(router, method, path,
handler; ...)`): same auth/rate-limit gate and ambient request context as bound
endpoints, but the handler receives the raw transport request and does its own
request reading — no argument binding. Path parameters captured by the route
pattern are available via `Servo.pathparams()`.
"""
struct RawHandler{F, A <: AuthScheme, S <: Format} <: Function
    name::String
    f::F
    auth::A
    format::S
end

function (h::RawHandler)(call::HandlerCall)
    pr = checkauth(h.name, h.auth, call)
    context = RequestContext(pr, call.req, call.pathparams, call.query, call.endpoint)
    return @with REQUEST_CONTEXT => context begin
        toresponse(h.format, withrequest(h.f.f, call.req, httponly(h.f.f)))
    end
end

# the shared gate: authenticate, or rate-limit an explicitly-Public route
function checkauth(name::String, auth::AuthScheme, call::HandlerCall)
    if auth isa Public
        auth.ratelimit && checkratelimit!(name, call.clientip)
        return nothing
    end
    pr = withrequest(req -> authenticate(auth, req), call.req, httponly(auth))
    pr === nothing && throw(HTTPError(401, "unauthorized"))
    return pr
end

toresponse(::Format, r::Response) = r
toresponse(::Format, r::NativeResponse) = r
toresponse(::Format, ::Nothing) = Response(204)
toresponse(fmt::Format, result) =
    Response(200, serialize(fmt, result); headers=["Content-Type" => mime(fmt)])

# ── statically-typed binding helpers ────────────────────────────────────────
# The endpoint macros generate a binder `(format, pathparams, query, body) ->
# result` whose body calls these with the parameter types as literal `Type`
# arguments, so every call is statically dispatched (juliac/trim friendly) and
# the binding order follows the function signature (later keyword defaults may
# reference earlier arguments, as in a normal Julia call).

hasquery(q::Dict{String, String}, name::String) = haskey(q, name)

# `ArgumentError.msg` is an `AbstractString` field; use it only when it is a
# `String`, so building the client message stays statically dispatched
argmsg(e::ArgumentError) = (m = e.msg; m isa String ? m : "invalid argument")

# return annotations keep binders fully inferable (so e.g. response types can be
# derived from a binder's return type)
function pathvalue(::Type{T}, pathparams::Dict{Symbol, String}, name::Symbol)::T where {T}
    return coerceparam(T, pathparams[name], name)
end

function queryvalue(::Type{T}, q::Dict{String, String}, name::Symbol)::T where {T}
    raw = get(q, String(name), nothing)
    raw === nothing && throw(HTTPError(400, "missing required query parameter `$name`"))
    return coerceparam(T, raw, name)
end

function bodyvalue(fmt::Format, ::Type{T}, body::Vector{UInt8}, name::Symbol)::T where {T}
    isempty(body) && throw(HTTPError(400, "request body required for `$name`"))
    try
        return deserialize(fmt, T, body)
    catch e
        e isa HTTPError && rethrow()
        # keep a parser's own message: it tells the client what to fix
        e isa ArgumentError && throw(HTTPError(400, "malformed request body for `$name`: $(argmsg(e))"))
        throw(HTTPError(400, "malformed request body for `$name`"))
    end
end

# ── the reflective fallback binder ──────────────────────────────────────────

function (b::GenericBinder)(fmt::Format, pathparams, query, body)
    args, kwargs = bind(b.params, fmt, pathparams, query, body)
    return b.target(args...; kwargs...)
end

"""
    Servo.bind(params, format, pathparams, query, body) -> (args, kwargs)

Reflectively extract and coerce a target function's arguments: path parameters
(from the router match) and the request body in positional order, query
parameters as keyword arguments. Absent optional query parameters are simply not
passed, so the function's own defaults apply. This is the
[`GenericBinder`](@ref) implementation; macro-registered endpoints use a
generated statically-typed binder instead.
"""
function bind(params::Vector{Param}, fmt::Format, pathparams::Dict{Symbol, String},
              query::Dict{String, String}, body::Vector{UInt8})
    args = Any[]
    kwargs = Pair{Symbol, Any}[]
    for p in params
        if p.source == :path
            push!(args, coerceparam(p.type, pathparams[p.name], p.name))
        elseif p.source == :query
            raw = get(query, String(p.name), nothing)
            if raw !== nothing
                push!(kwargs, p.name => coerceparam(p.type, raw, p.name))
            elseif p.required
                throw(HTTPError(400, "missing required query parameter `$(p.name)`"))
            end
        else # :body
            push!(args, bodyvalue(fmt, p.type, body, p.name))
        end
    end
    return args, kwargs
end

# ── string -> typed value coercion for path/query parameters ────────────────

function coerceparam(::Type{T}, raw::AbstractString, name::Symbol) where {T}
    try
        return coerce(T, raw)
    catch e
        e isa HTTPError && rethrow()
        throw(HTTPError(400, "invalid value \"$raw\" for parameter `$name`: expected $T"))
    end
end

nonnothing(::Type{T}) where {T} = T isa Union ?
    (T.a === Nothing ? T.b : T.b === Nothing ? T.a : T) : T

coerce(::Type{Any}, raw::AbstractString) = String(raw)
coerce(::Type{T}, raw::AbstractString) where {T <: AbstractString} = convert(T, String(raw))
coerce(::Type{Bool}, raw::AbstractString) =
    raw in ("1", "t", "T", "true", "True", "TRUE") ? true :
    raw in ("0", "f", "F", "false", "False", "FALSE") ? false :
    throw(ArgumentError("invalid Bool: $raw"))
coerce(::Type{T}, raw::AbstractString) where {T <: Number} = parse(T, raw)
coerce(::Type{T}, raw::AbstractString) where {E, T <: AbstractVector{E}} =
    convert(T, E[coerce(E, x) for x in split(raw, ',')])
function coerce(::Type{T}, raw::AbstractString) where {T}
    if T isa Union && Nothing <: T
        return isempty(raw) ? nothing : coerce(nonnothing(T), raw)
    end
    # anything that knows how to parse itself from a string (Dates.Date, UUID, ...)
    hasmethod(parse, Tuple{Type{T}, String}) && return parse(T, String(raw))
    return T(String(raw))
end
