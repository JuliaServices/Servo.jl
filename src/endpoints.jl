"""
    Servo.Param(name, type, source, required)

Describes one argument of an endpoint's target function and where its value comes
from: `:path` (a `{name}` segment), `:query` (a query/request parameter, passed as
a keyword argument), or `:body` (the request payload, deserialized with the
endpoint's `Format`). `required=false` is only meaningful for `:query` params —
when absent from the request the keyword is simply not passed, so the function's
own default applies.
"""
struct Param
    name::Symbol
    type::Type
    source::Symbol
    required::Bool

    function Param(name::Symbol, type::Type, source::Symbol, required::Bool=true)
        source in (:path, :query, :body) ||
            throw(ArgumentError("invalid param source `$source` for `$name`; expected :path, :query, or :body"))
        return new(name, type, source, required)
    end
end

const METHODS = (:GET, :POST, :PUT, :DELETE, :PATCH, :QUERY)
const METHOD_NAMES = map(String, METHODS)
const BODYLESS_METHODS = (:GET, :DELETE)  # QUERY carries a request body by design

# The route method for a request's method name. Client input is never turned
# into a Symbol: Symbols are never freed, so each new method name a client sent
# would stay in memory for good. Names outside `METHODS` map to `:UNROUTABLE`,
# which no endpoint can have (405 when the path matches, 404 otherwise).
function routemethod(method::AbstractString)
    i = findfirst(==(method), METHOD_NAMES)
    return i === nothing ? :UNROUTABLE : METHODS[i]
end

"""
    Servo.Segment

One parsed segment of an endpoint path pattern. `kind` is one of:

- `:literal` — matches exactly its text
- `:capture` — `{name}`: matches any single segment, binds it as a path parameter
- `:wildcard` — `*`: matches any single segment, binds nothing
- `:catchall` — `{name...}` or `**`: matches all remaining segments (at least
  one; must be the final segment). The named form binds the slash-joined
  remainder as a `String`; `**` binds nothing.
"""
struct Segment
    kind::Symbol
    text::String
    sym::Symbol   # Symbol(text), precomputed so matching never interns
end
Segment(kind::Symbol, text::AbstractString="") = Segment(kind, String(text), Symbol(text))

"""the path-parameter names a pattern binds (captures + named catch-all)"""
placeholdersyms(segments::Vector{Segment}) =
    Symbol[s.sym for s in segments if (s.kind === :capture || s.kind === :catchall) && !isempty(s.text)]

"""
    Servo.Endpoint(; method, path, target, params=Param[], auth, name="", format=JSONFormat(), returns=nothing)

One unit of exposed functionality: an addressable `method` + `path` routed to a
`target` function, with `params` describing how transport data binds to the
function's arguments, a mandatory `auth` scheme, and a `format` for payload
(de)serialization.

Endpoints are plain, introspectable values — the route table is real data that
tooling (docs, API catalogs, client/tool generation) can walk. `returns` is the
target's declared return type, if it has one; the endpoint macros record it.

All structural validation happens here, at construction time (i.e. when your app
loads): unknown methods, malformed paths, path/argument mismatches, misplaced body
arguments, missing auth, and unavailable formats all throw `ArgumentError`
immediately.

The `binder` is the callable that actually extracts/coerces arguments and invokes
`target`: `binder(format, pathparams, query, body) -> result`. The endpoint
macros generate a statically-typed binder from the function signature; endpoints
constructed by hand default to the reflective [`GenericBinder`](@ref).

Requests are served through `handler`, a type-erased [`HandlerFn`](@ref) built
at construction that closes over the endpoint's concrete binder/auth/format.
This makes `Endpoint` itself concrete (no type parameters — a `Vector{Endpoint}`
route table is fully typed, and dispatching a router match involves no dynamic
call), while the pipeline inside each handler stays statically compiled against
that endpoint's types. One consequence: **endpoints must be constructed at
runtime** (registration belongs in `Servo.@init` / your module's `__init__`),
since the handler captures a function pointer that would go stale if baked into
a precompile image.
"""
struct Endpoint
    name::String
    method::Symbol
    path::String
    segments::Vector{Segment}
    params::Vector{Param}
    target::Any   # introspection only; requests are invoked through `handler`
    binder::Any   # nothing for raw routes; otherwise introspection/inference (invoked inside `handler`)
    returns::Any  # the target's declared return type, or nothing; introspection only
    auth::AuthScheme
    format::Format
    handler::HandlerFn
end

"""
    GenericBinder(target, params)

The default endpoint binder: interprets `params` at request time, collecting
positional arguments into a `Vector{Any}` and keywords into pairs, then splats
into `target`. Fully general (any `Vector{Param}`), but dynamically dispatched —
the endpoint macros generate a static binder instead.
"""
struct GenericBinder
    target::Any
    params::Vector{Param}
end

"""
    Binder(f)

Wrapper for a binder callable `f(format, pathparams, query, body) -> result`.
Deliberately not a `Function` subtype: bare closures passed through keyword
arguments get de-specialized by Julia's `::Function` heuristic, which would make
the endpoint's handler construction dynamically dispatched (and juliac/trim
unverifiable); wrapping preserves the concrete type end to end.
"""
struct Binder{F}
    f::F
end
(b::Binder)(fmt, pathparams, query, body) = b.f(fmt, pathparams, query, body)

"""
    RawFn(f)

Wrapper for a raw route handler `f(request) -> result` — the same non-`Function`
trick as [`Binder`](@ref), preserving the handler's concrete type through
keyword arguments so the route's `RawHandler` construction and per-request call
stay statically dispatched. Deliberately not callable: the request pipeline
calls `f` directly, so the dispatch target is the handler's own method (typing
the handler's request argument, e.g. `f(req::HTTP.Request)`, is what lets the
trim verifier resolve the call).
"""
struct RawFn{F}
    f::F
end

# Check an endpoint's method, auth and format, parse its path, and return its
# display name, path segments and params. None of this depends on the type of the
# target or handler, so it is never inlined: a program with hundreds of endpoints
# compiles it once, not once per handler type. Pass `params = nothing` for a raw
# route, which binds no arguments: its params then list the path's captures.
@noinline function endpoint_metadata(method::Symbol, path::AbstractString,
                                     params::Union{Nothing, Vector{Param}}, auth,
                                     name::AbstractString, format::Format)
    auth === nothing && throw(ArgumentError(
        "endpoint `$method $path` does not declare an auth scheme: pass `auth=Servo.Public()` " *
        "to explicitly expose it without authentication, or provide a `Servo.AuthScheme`"))
    auth isa AuthScheme || throw(ArgumentError(
        "endpoint `$method $path`: `auth` must be a Servo.AuthScheme; got $(typeof(auth))"))
    method in METHODS || throw(ArgumentError(
        "endpoint `$method $path`: unsupported method; expected one of $(join(METHODS, ", "))"))
    checkformat(format)
    segments = parsepattern(path)
    if params === nothing
        params = Param[Param(s, String, :path) for s in placeholdersyms(segments)]
    else
        validateparams(method, path, segments, params)
    end
    nm = isempty(name) ? "$method $path" : String(name)
    return nm, segments, params
end

function Endpoint(; method::Symbol, path::AbstractString, target,
                    params::Vector{Param}=Param[], auth=nothing, binder=nothing,
                    rawhandler=nothing, name::AbstractString="", format::Format=JSONFormat(),
                    returns=nothing)
    nm, segments, params = endpoint_metadata(method, path, params, auth, name, format)
    if rawhandler !== nothing
        binder === nothing || throw(ArgumentError(
            "endpoint `$method $path`: `binder` and `rawhandler` are mutually exclusive"))
        rh = rawhandler isa RawFn ? rawhandler : RawFn(rawhandler)
        handler = HandlerFn(RawHandler(nm, rh, auth, format))
        return Endpoint(nm, method, String(path), segments, params, target, nothing, returns, auth, format, handler)
    end
    b = binder === nothing ? GenericBinder(target, params) :
        (binder isa Binder || binder isa GenericBinder) ? binder : Binder(binder)
    handler = HandlerFn(RequestHandler(nm, b, auth, format))
    return Endpoint(nm, method, String(path), segments, params, target, b, returns, auth, format, handler)
end

# "/users/{id}/files/{path...}" -> [literal "users", capture :id, literal "files", catchall :path]
function parsepattern(path::AbstractString)
    startswith(path, "/") || throw(ArgumentError("endpoint path must start with '/': `$path`"))
    parts = split(path, '/'; keepempty=false)
    segments = Segment[]
    for (i, seg) in enumerate(parts)
        m = match(r"^\{(\w+)(\.\.\.)?\}$", seg)
        s = if seg == "*"
            Segment(:wildcard)
        elseif seg == "**"
            Segment(:catchall)
        elseif m !== nothing
            name = m.captures[1]
            Symbol(name) in placeholdersyms(segments) &&
                throw(ArgumentError("duplicate path parameter `$name` in `$path`"))
            Segment(m.captures[2] === nothing ? :capture : :catchall, name)
        elseif occursin('{', seg) || occursin('}', seg)
            throw(ArgumentError(
                "malformed segment `$seg` in `$path`: a path parameter must be a full segment " *
                "like `{name}` (or `{name...}` for a trailing catch-all)"))
        else
            Segment(:literal, seg)
        end
        s.kind === :catchall && i != length(parts) && throw(ArgumentError(
            "`$seg` in `$path`: a catch-all (`**` or `{name...}`) must be the final segment"))
        push!(segments, s)
    end
    return segments
end

function validateparams(method::Symbol, path::AbstractString, segments::Vector{Segment}, params::Vector{Param})
    placeholders = placeholdersyms(segments)
    pathnames = [p.name for p in params if p.source == :path]
    for s in placeholders
        s in pathnames || throw(ArgumentError(
            "`$method $path`: path parameter `{$s}` has no matching function argument"))
    end
    for p in pathnames
        p in placeholders || throw(ArgumentError(
            "`$method $path`: argument `$p` is marked as a path parameter but the path has no `{$p}` segment"))
    end
    if !isempty(segments) && last(segments).kind === :catchall && !isempty(last(segments).text)
        ca = last(segments)
        for p in params
            p.source == :path && p.name == ca.sym && !(p.type === String || p.type === Any) &&
                throw(ArgumentError(
                    "`$method $path`: catch-all parameter `{$(ca.text)...}` binds the slash-joined " *
                    "remaining path; declare it as `$(ca.text)::String` (got $(p.type))"))
        end
    end
    bodyidxs = findall(p -> p.source == :body, params)
    if !isempty(bodyidxs)
        length(bodyidxs) > 1 && throw(ArgumentError(
            "`$method $path` declares more than one body argument " *
            "($(join((params[i].name for i in bodyidxs), ", "))); " *
            "only the final positional argument may bind the request body"))
        bodyidx = only(bodyidxs)
        method in BODYLESS_METHODS && throw(ArgumentError(
            "`$method $path`: argument `$(params[bodyidx].name)` does not match a path parameter, " *
            "so it would bind the request body, but $method requests have no body; " *
            "did you misspell a path parameter, or mean to make it a keyword (query) argument?"))
        lastpositional = findlast(p -> p.source in (:path, :body), params)
        bodyidx == lastpositional || throw(ArgumentError(
            "`$method $path`: the body argument `$(params[bodyidx].name)` must be the final positional argument"))
    end
    return
end
