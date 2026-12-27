"""
    Servo.Router()

An ordered, introspectable collection of [`Endpoint`](@ref)s with pure-Julia path
matching. Routers are plain values: construct as many as you like (isolated
routers make endpoints unit-testable) and pass one to `Servo.run!`/`Servo.serve!`.
The `@GET`/`@POST`/… macros default to the global `Servo.ROUTER` for convenience.
Use `register!` and `empty!` to update a router. Treat the `endpoints` vector and
its patterns as read-only. `Router(endpoints, lock)` takes a shallow copy of the
endpoint list so each router can update its own index independently.
"""
struct Router
    endpoints::Vector{Endpoint}
    lock::ReentrantLock
    # An index into `endpoints`: `literals[pos][text]` lists the routes filed
    # under the literal `text` at segment `pos`, and `fallback` lists the routes
    # with no literal segment. Each route is in exactly one list.
    literals::Vector{Dict{String,Vector{Int}}}
    fallback::Vector{Int}

    function Router(endpoints, lk)
        routes = lock(() -> collect(Endpoint, endpoints), lk)
        r = new(routes, lk, Dict{String,Vector{Int}}[], Int[])
        for (i, ep) in pairs(r.endpoints)
            indexroute!(r, ep, i)
        end
        return r
    end
end

# A matching path has to contain every literal at its position. Index the
# route under just one of them so a lookup visits each candidate once. Pick
# the shortest list to avoid putting a whole API under a shared prefix or
# suffix. A pattern with no literals is always a candidate.
function indexroute!(r::Router, ep::Endpoint, i::Int)
    best = nothing
    for pos in reverse(eachindex(ep.segments))
        seg = ep.segments[pos]
        seg.kind === :literal || continue
        while length(r.literals) < pos
            push!(r.literals, Dict{String,Vector{Int}}())
        end
        ids = get!(Vector{Int}, r.literals[pos], seg.text)
        if best === nothing || length(ids) < length(best)
            best = ids
            isempty(ids) && break
        end
    end
    push!(best === nothing ? r.fallback : best, i)
    return
end

# A replacement has the same literals at the same positions, even when the
# shortest list has changed since registration.
literalkey(s::Segment) = s.kind === :literal ? s.text : nothing
literalkey(s::AbstractString) = s

# The list for a literal that no route has at that position. Never add to it.
# Giving a missing list the same type as a real one keeps the walk in
# `candidates` free of allocations.
const NOCANDIDATES = Int[]

# The indices of the endpoints that can match `segs` (a request path's segments,
# or a pattern's segments when looking for a route to replace): the routes filed
# under the literal at each position of `segs`, plus every route without a
# literal. Callers still check each candidate against the whole pattern.
function candidates(r::Router, segs)
    positions = 0:min(length(r.literals), length(segs))
    buckets = (i == 0 ? r.fallback : get(r.literals[i], literalkey(segs[i]), NOCANDIDATES) for i in positions)
    return Iterators.flatten(buckets)
end

Router() = Router((), ReentrantLock())

function Base.empty!(r::Router)
    lock(r.lock) do
        empty!(r.endpoints)
        empty!(r.literals)
        empty!(r.fallback)
    end
    return r
end

"""default router used by the endpoint macros and `Servo.run!` when none is given"""
const ROUTER = Router()

"""
    Servo.register!([router], endpoint) -> endpoint

Add an endpoint to a router. Registering a second endpoint with the same method
and path shape replaces the first (with a warning) — convenient for interactive
redefinition.
"""
# same route shape: literal segments equal, and non-literal segments of the same
# match class in the same positions. Names don't matter — `/users/{id}`,
# `/users/{uid}`, and `/users/*` all match exactly the same requests, as do
# `/files/**` and `/files/{rest...}`.
shapeclass(s::Segment) = s.kind === :literal ? s.text : s.kind === :catchall ? "**" : "*"
sameshape(a::Vector{Segment}, b::Vector{Segment}) = length(a) == length(b) &&
    all(shapeclass(x) == shapeclass(y) for (x, y) in zip(a, b))

function register!(r::Router, ep::Endpoint)
    lock(r.lock) do
        slot = 0
        for i in candidates(r, ep.segments)
            prev = r.endpoints[i]
            if prev.method == ep.method && sameshape(prev.segments, ep.segments)
                slot = slot == 0 ? i : min(slot, i)
            end
        end
        if slot == 0
            push!(r.endpoints, ep)
            indexroute!(r, ep, length(r.endpoints))
        else
            @warn "replacing already-registered endpoint" method=ep.method path=ep.path
            r.endpoints[slot] = ep
        end
    end
    return ep
end
register!(ep::Endpoint) = register!(ROUTER, ep)

"""
    Servo.register!([router], method, path, handler; auth, name="", format=TextFormat())

Raw-handler registration — the escape hatch (and the `HTTP.Router` migration
path) for routes that don't fit the endpoint model: static/file serving, proxies,
protocol facades (OAuth callbacks, MCP), etc. `handler` is called as
`handler(request)` with the raw transport request (e.g. an `HTTP.Request`) and
may return a [`Servo.Response`](@ref), `nothing` (204), or a value to serialize
with `format` (200). HTTP handlers can also return an `HTTP.Response` directly
or via [`Servo.fromhttp`](@ref). Throw [`HTTPError`](@ref) for error statuses.

No argument binding is performed; path parameters captured by the route pattern
are available inside the handler via [`Servo.pathparams()`](@ref). The full path
grammar applies (`{name}`, `*`, `{name...}`, `**`), and `method` may be a Symbol
or a String.

The auth contract is *not* an escape hatch: raw routes still declare `auth`
explicitly (`auth=Servo.Public()` gets the default rate limiting under `run!`,
like any public endpoint).
"""
# the `where {F}` forces specialization on the handler (bare `::Function` args
# de-specialize); everything that does not depend on `F` is in `endpoint_metadata`
function register!(r::Router, method::Union{Symbol, AbstractString}, path::AbstractString, handler::F;
                   auth=nothing, name::AbstractString="", format::Format=TextFormat()) where {F}
    m = method isa Symbol ? method : Symbol(uppercase(String(method)))
    nm, segments, params = endpoint_metadata(m, path, nothing, auth, name, format)
    h = HandlerFn(RawHandler(nm, RawFn(handler), auth, format))
    return register!(r, Endpoint(nm, m, String(path), segments, params, handler, nothing, nothing, auth, format, h))
end
register!(method::Union{Symbol, AbstractString}, path::AbstractString, handler; kw...) =
    register!(ROUTER, method, path, handler; kw...)

# "/a/b%20c/" -> ["a", "b%20c"]; transports are responsible for any unescaping
splitsegments(path::AbstractString) = String[String(s) for s in split(path, '/'; keepempty=false)]

"""
    Servo.matchroute(router, method, path_or_segments)
        -> (endpoint, pathparams::Dict{Symbol,String}) | :method_not_allowed | nothing

Find the endpoint matching the request. Returns `nothing` when no pattern matches
the path (404) and `:method_not_allowed` when a pattern matches the path but not
this method (405).

**Specificity** (which endpoint wins when several patterns match) is defined, not
emergent: compare the two patterns segment by segment from the left, ranking
literal > single-segment match (`{name}`/`*`) > catch-all (`{name...}`/`**`); the
first position that differs decides, and a full tie goes to the earlier-registered
endpoint. So `/users/me` beats `/users/{id}`, `/a/{x}/c` beats `/{y}/b/c`, and
`/a/**` beats `/{x}/{y}` because the first segment decides the match.
"""
matchroute(r::Router, method::AbstractString, path::AbstractString) =
    matchroute(r, routemethod(method), splitsegments(path))

function matchroute(r::Router, method::Symbol, segs::AbstractVector{<:AbstractString})
    # explicit lock/unlock: a `lock() do` closure would box the scan state below
    lock(r.lock)
    try
        return _matchroute(r, method, segs)
    finally
        unlock(r.lock)
    end
end

function _matchroute(r::Router, method::Symbol, segs::AbstractVector{<:AbstractString})
    # The index of the best endpoint so far, or 0. An index, unlike an optional
    # `Endpoint`, needs no heap allocation when a better match replaces it.
    best = 0
    pathmatched = false
    for i in candidates(r, segs)
        ep = r.endpoints[i]
        matches(ep.segments, segs) || continue
        if ep.method != method
            pathmatched = true
        elseif best == 0 || morespecific(ep.segments, r.endpoints[best].segments, i < best)
            best = i
        end
    end
    # Only materialize captures for the winning route. Method mismatches
    # and less specific patterns do not need a dictionary or joined path.
    if best != 0
        ep = r.endpoints[best]
        return (ep, captureparams(ep.segments, segs))
    end
    return pathmatched ? :method_not_allowed : nothing
end

# The methods with a route for `segs`, sorted, for a 405 response's `Allow`
# header. Every pattern that matches the path counts, since routing would use any
# of them, and `HEAD` is allowed wherever `GET` is because `HEAD` routes like `GET`.
function allowedmethods(r::Router, segs::AbstractVector{<:AbstractString})
    methods = String[]
    lock(r.lock)
    try
        for i in candidates(r, segs)
            ep = r.endpoints[i]
            matches(ep.segments, segs) || continue
            method = String(ep.method)
            method in methods || push!(methods, method)
        end
    finally
        unlock(r.lock)
    end
    "GET" in methods && !("HEAD" in methods) && push!(methods, "HEAD")
    return sort!(methods)
end

function matches(pattern::Vector{Segment}, segs::AbstractVector{<:AbstractString})
    n = length(pattern)
    if !isempty(pattern) && last(pattern).kind === :catchall
        length(segs) >= n || return false   # a catch-all consumes at least one segment
    else
        length(segs) == n || return false
    end
    for i in 1:n
        p = pattern[i]
        p.kind === :literal && p.text != segs[i] && return false
    end
    return true
end

function captureparams(pattern::Vector{Segment}, segs::AbstractVector{<:AbstractString})
    params = Dict{Symbol, String}()
    for i in eachindex(pattern)
        p = pattern[i]
        if p.kind === :capture
            params[p.sym] = String(segs[i])
        elseif p.kind === :catchall
            isempty(p.text) || (params[p.sym] = join(view(segs, i:length(segs)), '/'))
        end # :wildcard matches anything, binds nothing
    end
    return params
end

# specificity rank of one segment: literal > capture/wildcard > catch-all
segrank(s::Segment) = s.kind === :literal ? 2 : s.kind === :catchall ? 0 : 1

# `a` is more specific than `b`, both having matched the same path: leftmost
# rank difference decides (positions past a catch-all-terminated pattern rank 0).
# On a full tie the earlier registration wins: pass `earlier = true` when `a` was
# registered before `b`. Candidates come from several index lists, so they can
# arrive out of registration order.
function morespecific(a::Vector{Segment}, b::Vector{Segment}, earlier::Bool=false)
    for i in 1:max(length(a), length(b))
        ra = i <= length(a) ? segrank(a[i]) : 0
        rb = i <= length(b) ? segrank(b[i]) : 0
        ra == rb || return ra > rb
    end
    return earlier
end
