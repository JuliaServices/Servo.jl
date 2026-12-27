using Test, Servo, JSON
import HTTP

# ── a minimal second transport, defined in ~10 lines: used to test the generic
# pipeline (routing, binding, auth, formats) without HTTP in the loop
struct TestRequest
    query::Vector{Pair{String, String}}
    body::Union{Nothing, String, Vector{UInt8}}
    ip::Union{Nothing, String}
end
TestRequest(; query=Pair{String, String}[], body=nothing, ip=nothing) = TestRequest(query, body, ip)
Servo.rawquery(r::TestRequest) = r.query
Servo.rawbody(r::TestRequest) = r.body
Servo.clientip(r::TestRequest) = r.ip

# a custom auth scheme against the mock transport
struct KeyAuth <: Servo.AuthScheme
    key::String
end
Servo.authenticate(a::KeyAuth, req::TestRequest) =
    any(kv -> kv.first == "key" && kv.second == a.key, req.query) ? "user-1" : nothing

# a custom auth scheme against the HTTP transport
struct HeaderAuth <: Servo.AuthScheme
    key::String
end
Servo.authenticate(a::HeaderAuth, req::HTTP.Request) =
    HTTP.header(req, "X-Api-Key", "") == a.key ? "api-user" : nothing

struct TestBearerRequest
    token::Union{Nothing,String}
end
Servo.bearertoken(req::TestBearerRequest) = req.token

struct TestBearerValidator
    accepted::String
end
function Servo.authenticatebearer(
    validator::TestBearerValidator,
    token::AbstractString,
    request::TestBearerRequest,
)
    return token == validator.accepted ? (; token, request) : nothing
end

struct Widget
    id::Int
    tags::Vector{String}
end

# eval an expression, unwrapping LoadError so macro-expansion errors are inspectable
function evalerror(expr)
    try
        Base.eval(@__MODULE__, expr)
        return nothing
    catch e
        while e isa LoadError
            e = e.error
        end
        return e
    end
end

const NOPARAMS = Dict{Symbol, String}()

@testset "Servo" begin

@testset "endpoint validation" begin
    ok(; kw...) = Servo.Endpoint(; method=:GET, path="/x", target=() -> 1,
                                   auth=Servo.Public(), format=Servo.TextFormat(), kw...)
    @test ok() isa Servo.Endpoint

    # auth is mandatory and must be an AuthScheme
    e = @test_throws ArgumentError Servo.Endpoint(; method=:GET, path="/x", target=() -> 1)
    @test occursin("auth", e.value.msg)
    @test_throws ArgumentError Servo.Endpoint(; method=:GET, path="/x", target=() -> 1, auth=:public)

    # method/path validation
    @test_throws ArgumentError ok(; method=:FETCH)
    @test_throws ArgumentError ok(; path="no-slash")
    @test_throws ArgumentError ok(; path="/a/{x}/{x}", params=[Servo.Param(:x, Int, :path)])
    @test_throws ArgumentError ok(; path="/a/b{x}")

    # path params must line up with placeholders, both directions
    @test_throws ArgumentError ok(; path="/a/{id}")
    @test_throws ArgumentError ok(; params=[Servo.Param(:id, Int, :path)])

    # body args: only one, only last, not on GET/DELETE
    @test_throws ArgumentError ok(; params=[Servo.Param(:b, String, :body)])  # GET
    @test_throws ArgumentError Servo.Endpoint(; method=:POST, path="/x", target=identity,
        auth=Servo.Public(), format=Servo.TextFormat(),
        params=[Servo.Param(:a, String, :body), Servo.Param(:b, String, :body)])
    @test_throws ArgumentError Servo.Endpoint(; method=:POST, path="/x/{id}", target=identity,
        auth=Servo.Public(), format=Servo.TextFormat(),
        params=[Servo.Param(:b, String, :body), Servo.Param(:id, Int, :path)])

    @test_throws ArgumentError Servo.Param(:x, Int, :header)
end

@testset "macro expansion" begin
    # missing auth is an expansion-time error with a helpful message
    e = evalerror(:(Servo.@GET "/noauth" function noauth() end))
    @test e isa ArgumentError && occursin("auth", e.msg)
    # positional defaults are rejected: query params are keyword-only
    e = evalerror(:(Servo.@GET "/posdefault" public function f(x=1) end))
    @test e isa ArgumentError && occursin("keyword", e.msg)
    # path must be a string literal
    e = evalerror(:(Servo.@GET 42 public function f() end))
    @test e isa ArgumentError
    # anonymous functions are rejected
    e = evalerror(:(Servo.@GET "/anon" public () -> 1))
    @test e isa ArgumentError && occursin("named function", e.msg)
end

@testset "router" begin
    r = Servo.Router()
    tep(method, path; params=Servo.Param[]) = Servo.register!(r, Servo.Endpoint(;
        method, path, target=() -> 1, params, auth=Servo.Public(), format=Servo.TextFormat()))
    tep(:GET, "/users/{id}"; params=[Servo.Param(:id, Int, :path)])
    tep(:GET, "/users/me")
    tep(:PUT, "/users/{id}"; params=[Servo.Param(:id, Int, :path)])

    m = Servo.matchroute(r, "GET", "/users/42")
    @test m isa Tuple && m[2] == Dict(:id => "42")
    # literal segment beats a parameter capture
    m = Servo.matchroute(r, "GET", "/users/me")
    @test m isa Tuple && m[1].path == "/users/me"
    @test Servo.matchroute(r, "GET", "/nope") === nothing
    @test Servo.matchroute(r, "POST", "/users/42") === :method_not_allowed
    @test Servo.matchroute(r, "GET", "/users/1/2") === nothing

    # re-registering the same shape replaces (with a warning), even with a renamed param
    n = length(r.endpoints)
    @test_logs (:warn, r"replacing") Servo.register!(r, Servo.Endpoint(;
        method=:GET, path="/users/{uid}", target=() -> 2,
        params=[Servo.Param(:uid, Int, :path)], auth=Servo.Public(), format=Servo.TextFormat()))
    @test length(r.endpoints) == n

    # the route table is introspectable data
    @test all(ep -> ep.auth isa Servo.Public, r.endpoints)
    @test Set(ep.method for ep in r.endpoints) == Set([:GET, :PUT])
end

@testset "route lookup allocations" begin
    auth = Servo.Public()
    handler = req -> "ok"
    alone = Servo.Router()
    Servo.register!(alone, :GET, "/items/{id}", handler; auth)
    shared = Servo.Router()
    Servo.register!(shared, :GET, "/items/{rest...}", handler; auth)
    for method in (:GET, :PUT, :DELETE)
        Servo.register!(shared, method, "/items/{id}", handler; auth)
    end
    segs = ["items", "42"]
    @test Servo.matchroute(shared, :GET, segs) == (shared.endpoints[2], Dict(:id => "42"))
    missing = ["other", "42"]
    @test Servo.matchroute(shared, :GET, missing) === nothing
    allocated(r, method, segs=segs) = @allocated Servo.matchroute(r, method, segs)
    allocated(alone, :GET); allocated(alone, :PUT); allocated(shared, :GET); allocated(shared, :POST)
    allocated(shared, :GET, missing)
    # Captures are built once, for the endpoint that wins. Other endpoints that
    # match the path add nothing, and a 404 or a 405 builds none.
    @test allocated(shared, :GET) <= allocated(alone, :GET)
    @test allocated(shared, :POST) == 0
    @test allocated(alone, :PUT) == 0
    @test allocated(shared, :GET, missing) == 0
end

@testset "wildcards & catch-alls" begin
    r = Servo.Router()
    tep(method, path; params=Servo.Param[]) = Servo.register!(r, Servo.Endpoint(;
        method, path, target=() -> 1, params, auth=Servo.Public(), format=Servo.TextFormat()))

    # `*` matches any single segment, binds nothing
    tep(:GET, "/files/*/meta")
    m = Servo.matchroute(r, "GET", "/files/anything/meta")
    @test m isa Tuple && isempty(m[2])
    @test Servo.matchroute(r, "GET", "/files/a/b/meta") === nothing

    # `{name...}` matches the remainder (at least one segment), binds it joined
    tep(:GET, "/files/{path...}"; params=[Servo.Param(:path, String, :path)])
    m = Servo.matchroute(r, "GET", "/files/a/b/c.txt")
    @test m isa Tuple && m[2] == Dict(:path => "a/b/c.txt")
    m = Servo.matchroute(r, "GET", "/files/solo")
    @test m isa Tuple && m[2] == Dict(:path => "solo")
    @test Servo.matchroute(r, "GET", "/files") === nothing

    # anonymous `**`: matches the remainder, binds nothing
    tep(:GET, "/pub/**")
    m = Servo.matchroute(r, "GET", "/pub/x/y/z")
    @test m isa Tuple && isempty(m[2])
    @test Servo.matchroute(r, "GET", "/pub") === nothing

    # grammar/validation errors
    @test_throws ArgumentError tep(:GET, "/a/**/b")                       # catch-all not final
    @test_throws ArgumentError tep(:GET, "/a/{x...}/b"; params=[Servo.Param(:x, String, :path)])
    @test_throws ArgumentError tep(:GET, "/a/{x}/{x...}"; params=[Servo.Param(:x, String, :path)])
    @test_throws ArgumentError tep(:GET, "/a/{x...}"; params=[Servo.Param(:x, Int, :path)])  # catch-all must be String
    @test_throws ArgumentError tep(:GET, "/a/b{x}c")

    # shape conflicts: `{id}` vs `*` and `{rest...}` vs `**` match the same requests
    n = length(r.endpoints)
    @test_logs (:warn, r"replacing") tep(:GET, "/files/{f}/meta"; params=[Servo.Param(:f, String, :path)])
    @test_logs (:warn, r"replacing") tep(:GET, "/pub/{rest...}"; params=[Servo.Param(:rest, String, :path)])
    @test length(r.endpoints) == n

    # macro form: a named catch-all binds like any other path parameter
    ep = Servo.@GET r "/docs/{page...}" public format=Servo.TextFormat() function docpage(page::String)
        "doc:$page"
    end
    @test [(p.name, p.source, p.type) for p in ep.params] == [(:page, :path, String)]
    m = Servo.matchroute(r, "GET", "/docs/guide/intro")
    @test m isa Tuple
    resp = Servo.handle(m[1], m[2], TestRequest())
    @test resp.status == 200 && String(resp.body) == "doc:guide/intro"
end

@testset "specificity" begin
    # leftmost segment rank decides: literal > {name}/* > catch-all — and the
    # winner is independent of registration order
    function build(order)
        r = Servo.Router()
        tep(path; params=Servo.Param[]) = Servo.register!(r, Servo.Endpoint(;
            method=:GET, path, target=() -> 1, params, auth=Servo.Public(), format=Servo.TextFormat()))
        specs = Dict(
            "/a/{x}/c" => [Servo.Param(:x, String, :path)],
            "/{y}/b/c" => [Servo.Param(:y, String, :path)],
            "/a/**" => Servo.Param[],
            "/a/{x}/{z}" => [Servo.Param(:x, String, :path), Servo.Param(:z, String, :path)],
        )
        for p in order
            tep(p; params=specs[p])
        end
        return r
    end
    for order in (["/a/{x}/c", "/{y}/b/c", "/a/**", "/a/{x}/{z}"],
                  ["/a/**", "/a/{x}/{z}", "/{y}/b/c", "/a/{x}/c"])
        r = build(order)
        m = Servo.matchroute(r, "GET", "/a/b/c")
        @test m isa Tuple && m[1].path == "/a/{x}/c"      # leftmost literal wins
        m = Servo.matchroute(r, "GET", "/a/q/z")
        @test m isa Tuple && m[1].path == "/a/{x}/{z}"    # fixed-length beats catch-all
        m = Servo.matchroute(r, "GET", "/a/only")
        @test m isa Tuple && m[1].path == "/a/**"         # catch-all still catches the rest
    end
end

@testset "raw route metadata and captures for overlapping paths" begin
    r = Servo.Router()
    auth = Servo.Public()
    handler = req -> "ok"
    fallback = Servo.register!(r, :GET, "/files/{bucket}/{rest...}", handler; auth)
    @test [(p.name, p.type, p.source) for p in fallback.params] ==
          [(:bucket, String, :path), (:rest, String, :path)]
    exact = Servo.register!(r, "GET", "/files/public/{name}", handler; auth)
    Servo.register!(r, :PUT, "/files/{id}/{name}", handler; auth)
    @test Servo.matchroute(r, "GET", "/files/public/info") == (exact, Dict(:name => "info"))
    @test Servo.matchroute(r, "GET", "/files/1/a/b") == (fallback, Dict(:bucket => "1", :rest => "a/b"))
    @test Servo.matchroute(r, "DELETE", "/files/public/info") === :method_not_allowed
    @test Servo.allowedmethods(r, ["files", "public", "info"]) == ["GET", "HEAD", "PUT"]
    @test_throws ArgumentError Servo.register!(r, :GET, "/files/{id}/{id}", handler; auth)
    @test_throws ArgumentError Servo.register!(r, :GET, "/files/{rest...}/tail", handler; auth)
    @test_throws ArgumentError Servo.register!(r, :GET, "/files/bad-auth", handler; auth=:public)
    @test_throws ArgumentError Servo.register!(r, :FETCH, "/files/bad-method", handler; auth)
    ep = Servo.Endpoint(; method=:GET, path="/files/{id}", target=handler,
        params=[Servo.Param(:id, String, :path)], rawhandler=handler, auth, format=Servo.TextFormat())
    @test ep.binder === nothing
    @test Servo.handle(ep, Dict(:id => "1"), TestRequest()).body == "ok"
    @test_throws ArgumentError Servo.Endpoint(; method=:GET, path="/files/{id}", target=handler,
        rawhandler=handler, auth)
    @test_throws ArgumentError Servo.Endpoint(; method=:GET, path="/files/{id}", target=handler,
        params=[Servo.Param(:id, String, :path)], binder=Servo.Binder((f, p, q, b) -> nothing),
        rawhandler=handler, auth)
end

@testset "indexed routes and replacement" begin
    r = Servo.Router()
    auth = Servo.Public()
    add(m, p) = Servo.register!(r, m, p, req -> "ok"; auth)
    root = add(:GET, "/")
    fallback = add(:GET, "/{any...}")
    a = add(:GET, "/v1/teams/{id}/info")
    add(:GET, "/v1/users/{id}/info")
    add(:GET, "/v1/groups/{id}/info")
    add(:DELETE, "/v1/teams/{id}/info")
    specific = add(:GET, "/v1/teams/new/info")
    add(:POST, "/v1/{kind}/{item}/info")
    @test Servo.matchroute(r, "GET", "/")[1] === root
    @test Servo.matchroute(r, "GET", "/other")[1] === fallback
    @test Servo.matchroute(r, "GET", "/v1/teams/new/info")[1] === specific
    segs = split("v1/teams/7/info", '/')
    @test Servo.matchroute(r, :GET, segs) == (a, Dict(:id => "7"))
    @test Servo.allowedmethods(r, segs) == ["DELETE", "GET", "HEAD", "POST"]
    @test_logs (:warn, r"replacing") add(:GET, "/v1/teams/{team}/info")
    @test length(r.endpoints) == 8
    @test Servo.matchroute(r, :GET, segs) == (r.endpoints[3], Dict(:team => "7"))
    # Emptying the source router must not invalidate the copy's index.
    copied = Servo.Router(r.endpoints, r.lock)
    # A pre-populated vector can contain equal shapes. A full tie still
    # goes to the earlier endpoint, including after replacement.
    tied = Servo.Router([a, r.endpoints[3]], ReentrantLock())
    @test Servo.matchroute(tied, :GET, segs)[1] === a
    @test_logs (:warn, r"replacing") Servo.register!(tied, :GET, "/v1/teams/{newid}/info", req -> "ok"; auth)
    @test Servo.matchroute(tied, :GET, segs)[2] == Dict(:newid => "7")
    @test empty!(r) === r
    @test Servo.matchroute(r, :GET, segs) === nothing
    @test isempty(Servo.allowedmethods(r, segs))
    @test Servo.matchroute(copied, :GET, segs)[2] == Dict(:team => "7")
    again = add(:GET, "/v1/teams/{id}/info")
    @test Servo.matchroute(r, :GET, segs)[1] === again
    add(:GET, "/{x}/{y}")
    firstliteral = add(:GET, "/a/**")
    @test Servo.matchroute(r, "GET", "/a/b")[1] === firstliteral
end

@testset "the index finds what a scan of every endpoint finds" begin
    r = Servo.Router()
    auth = Servo.Public()
    handler = req -> "ok"
    # Every pattern of up to three segments built from two literals, a capture
    # and a wildcard, with and without a catch-all tail. A capture and a
    # wildcard have the same shape, so many registrations replace an endpoint.
    # POST requires the literal "a", so skipping its bucket changes Allow.
    @test_logs match_mode=:any (:warn, r"replacing") begin
        for len in 0:3, choice in Iterators.product(ntuple(_ -> 1:4, len)...), tail in ("", "/**")
            parts = [("a", "b", "{x$i}", "*")[c] for (i, c) in enumerate(choice)]
            path = "/" * join(parts, "/") * tail
            Servo.register!(r, :GET, path, handler; auth)
            "a" in parts && Servo.register!(r, :POST, path, handler; auth)
        end
    end
    # Three distinct shapes per position for GET. POST excludes all shapes
    # without "a". Each shape is registered with and without a catch-all.
    @test length(r.endpoints) == 2 * sum(3^n + (3^n - 2^n) for n in 0:3)

    # The most specific pattern for the method and every method with a matching
    # pattern, found by checking each endpoint in turn.
    function scan(method, segs)
        best = nothing
        methods = String[]
        for ep in r.endpoints
            Servo.matches(ep.segments, segs) || continue
            String(ep.method) in methods || push!(methods, String(ep.method))
            if ep.method == method && (best === nothing || Servo.morespecific(ep.segments, best.segments))
                best = ep
            end
        end
        "GET" in methods && push!(methods, "HEAD")
        return best === nothing ? (isempty(methods) ? nothing : :method_not_allowed) : best, sort!(methods)
    end
    differing = String[]
    for len in 0:4, choice in Iterators.product(ntuple(_ -> ("a", "b", "c"), len)...), method in (:GET, :POST, :DELETE)
        segs = String[choice...]
        want, methods = scan(method, segs)
        got = Servo.matchroute(r, method, segs)
        (got isa Tuple ? got[1] : got) === want && Servo.allowedmethods(r, segs) == methods ||
            push!(differing, "$method /" * join(segs, "/"))
    end
    @test isempty(differing)
end

@testset "raw handlers" begin
    r = Servo.Router()

    # auth is not an escape hatch: raw routes must declare it too
    e = @test_throws ArgumentError Servo.register!(r, :GET, "/raw", req -> Servo.Response(200, "x"))
    @test occursin("auth", e.value.msg)

    # raw handler: gets the raw transport request, reads captures via pathparams()
    ep = Servo.register!(r, "GET", "/raw/{id}/**", function rawroute(req)
        pp = Servo.pathparams()
        Servo.Response(200, "id=$(pp[:id]) type=$(nameof(typeof(req)))")
    end; auth=Servo.Public())
    @test ep isa Servo.Endpoint
    @test ep.method == :GET   # String method accepted
    @test [(p.name, p.source) for p in ep.params] == [(:id, :path)]  # captures introspectable
    m = Servo.matchroute(r, "GET", "/raw/7/a/b")
    @test m isa Tuple
    resp = Servo.handle(m[1], m[2], TestRequest())
    @test resp.status == 200 && String(resp.body) == "id=7 type=TestRequest"
    @test Servo.pathparams() == Dict{Symbol, String}()  # ambient state cleared

    # non-Response returns: value -> serialized with the route's format; nothing -> 204
    Servo.register!(r, :GET, "/rawval", req -> "plain"; auth=Servo.Public())
    m = Servo.matchroute(r, "GET", "/rawval")
    resp = Servo.handle(m[1], m[2], TestRequest())
    @test resp.status == 200 && String(resp.body) == "plain"
    @test ("Content-Type" => "text/plain; charset=utf-8") in resp.headers
    Servo.register!(r, :GET, "/rawjson", req -> (; ok = true); auth=Servo.Public(), format=Servo.JSONFormat())
    m = Servo.matchroute(r, "GET", "/rawjson")
    resp = Servo.handle(m[1], m[2], TestRequest())
    @test String(resp.body) == "{\"ok\":true}"
    Servo.register!(r, :DELETE, "/rawnothing", req -> nothing; auth=Servo.Public())
    m = Servo.matchroute(r, "DELETE", "/rawnothing")
    @test Servo.handle(m[1], m[2], TestRequest()).status == 204

    # real auth schemes work on raw routes, and principal() is set
    Servo.register!(r, :GET, "/rawsecret", req -> "hi $(Servo.principal())"; auth=KeyAuth("sekrit"))
    m = Servo.matchroute(r, "GET", "/rawsecret")
    resp = Servo.handle(m[1], m[2], TestRequest(; query=["key" => "sekrit"]))
    @test String(resp.body) == "hi user-1"
    e = @test_throws Servo.HTTPError Servo.handle(m[1], m[2], TestRequest(; query=["key" => "nope"]))
    @test e.value.status == 401

    # public raw routes get the default rate limiting
    Servo.PUBLIC_RATE_LIMITER[] = Servo.RateLimiter(; rps=0.1, burst=1.0)
    try
        m = Servo.matchroute(r, "GET", "/rawval")
        @test Servo.handle(m[1], m[2], TestRequest(; ip="9.9.9.9")).status == 200
        e = @test_throws Servo.HTTPError Servo.handle(m[1], m[2], TestRequest(; ip="9.9.9.9"))
        @test e.value.status == 429
    finally
        Servo.PUBLIC_RATE_LIMITER[] = nothing
    end
end

@testset "raw handler bodies" begin
    router = Servo.Router()
    ep = Servo.register!(router, :POST, "/raw-body",
        req -> Servo.Response(200, string(length(req.body))); auth=Servo.Public())
    params = Dict{Symbol, String}()
    for n in (1024, 1 << 20)
        data = fill(0x61, n)
        req = HTTP.Request("POST", "/raw-body", [], data)
        body = req.body
        response = Servo.handle(ep, params, req)
        @test response.body == string(n)
        @test req.body === body
        @test length(req.body) == n
        @test String(req.body) == String(copy(data))
        # Raw routes read the original request; unused binding buffers must not
        # make allocation grow with the request body size.
        allocations = [@allocated(Servo.handle(ep, params, req)) for _ in 1:5]
        @test minimum(allocations) < 4096
    end

    # A raw handler owns stream reads. Servo must neither materialize nor close
    # the body before the handler receives it, including a partially read body.
    source = IOBuffer(b"prefix:payload")
    read(source, 7)
    reads = Ref(0)
    body = HTTP.CallbackBody(dst -> (reads[] += 1; readbytes!(source, dst, length(dst))),
        () -> close(source))
    req = HTTP.Request("POST", "/raw-stream", [], body)
    ep = Servo.register!(router, :POST, "/raw-stream", function(req)
        data = Vector{UInt8}(undef, 7)
        n = HTTP.body_read!(req.body, data)
        Servo.Response(200, String(data[1:n]))
    end; auth=Servo.Public())
    try
        @test Servo.handle(ep, params, req).body == "payload"
        @test reads[] == 1
        @test req.body === body
        @test isopen(source)
    finally
        HTTP.body_close!(body)
    end
end

@testset "binding & coercion over the mock transport" begin
    r = Servo.Router()

    ep = Servo.@GET r "/items/{id}" public format=Servo.TextFormat() function getitem(
            id::Int; verbose::Bool=false, tags::Vector{String}=String[],
            limit::Union{Nothing, Int}=nothing, owner)
        "id=$id verbose=$verbose tags=$(join(tags, '|')) limit=$limit owner=$owner"
    end
    @test ep isa Servo.Endpoint
    @test ep.name == "getitem"
    @test [p.source for p in ep.params] == [:path, :query, :query, :query, :query]
    @test ep.params[5].required  # `owner` has no default

    resp = Servo.handle(ep, Dict(:id => "7"),
        TestRequest(; query=["owner" => "jake", "verbose" => "true", "tags" => "a,b", "limit" => "3"]))
    @test resp.status == 200
    @test String(resp.body) == "id=7 verbose=true tags=a|b limit=3 owner=jake"

    # optional query params absent -> function defaults apply
    resp = Servo.handle(ep, Dict(:id => "7"), TestRequest(; query=["owner" => "jake"]))
    @test String(resp.body) == "id=7 verbose=false tags= limit=nothing owner=jake"

    # required query param missing -> 400; bad values -> 400
    e = @test_throws Servo.HTTPError Servo.handle(ep, Dict(:id => "7"), TestRequest())
    @test e.value.status == 400 && occursin("owner", e.value.message)
    e = @test_throws Servo.HTTPError Servo.handle(ep, Dict(:id => "abc"), TestRequest(; query=["owner" => "j"]))
    @test e.value.status == 400 && occursin("id", e.value.message)
    e = @test_throws Servo.HTTPError Servo.handle(ep, Dict(:id => "7"),
        TestRequest(; query=["owner" => "j", "limit" => "many"]))
    @test e.value.status == 400 && occursin("limit", e.value.message)

    # body binding: TextFormat body -> trailing String positional
    ep = Servo.@POST r "/shout" public format=Servo.TextFormat() function shout(msg::String)
        uppercase(msg)
    end
    @test [p.source for p in ep.params] == [:body]
    resp = Servo.handle(ep, NOPARAMS, TestRequest(; body="hey"))
    @test resp.status == 200 && String(resp.body) == "HEY"
    e = @test_throws Servo.HTTPError Servo.handle(ep, NOPARAMS, TestRequest())
    @test e.value.status == 400 && occursin("body", e.value.message)

    # nothing -> 204, Servo.Response passes through untouched
    ep = Servo.@DELETE r "/items/{id}" public format=Servo.TextFormat() function rmitem(id::Int)
        nothing
    end
    @test Servo.handle(ep, Dict(:id => "1"), TestRequest()).status == 204
    ep = Servo.@POST r "/created" public format=Servo.TextFormat() function created(body::String)
        Servo.Response(201, "made"; headers=["Location" => "/created/1"])
    end
    resp = Servo.handle(ep, NOPARAMS, TestRequest(; body="x"))
    @test resp.status == 201 && ("Location" => "/created/1") in resp.headers

    # the QUERY method carries a body (its trailing positional arg) plus query params
    ep = Servo.@QUERY r "/search" public format=Servo.TextFormat() function searchit(needle::String; limit::Int=2)
        "$needle/$limit"
    end
    @test ep.method == :QUERY
    @test [p.source for p in ep.params] == [:body, :query]
    resp = Servo.handle(ep, NOPARAMS, TestRequest(; body="abc", query=["limit" => "5"]))
    @test resp.status == 200 && String(resp.body) == "abc/5"

    # handler HTTPError helpers surface as-is
    ep = Servo.@GET r "/teapot" public format=Servo.TextFormat() function teapot()
        throw(Servo.HTTPError(418, "short and stout"))
    end
    e = @test_throws Servo.HTTPError Servo.handle(ep, NOPARAMS, TestRequest())
    @test e.value.status == 418
    @test Servo.principal() === nothing
    @test Servo.request() === nothing
    @test isempty(Servo.pathparams())
end

@testset "auth over the mock transport" begin
    r = Servo.Router()
    ep = Servo.@GET r "/whoami" KeyAuth("sekrit") format=Servo.TextFormat() function whoami()
        scoped = fetch(@async (
            principal = Servo.principal(),
            request_type = nameof(typeof(Servo.request())),
            pathparams = copy(Servo.pathparams()),
        ))
        "principal=$(scoped.principal) request=$(scoped.request_type) pathparams=$(length(scoped.pathparams))"
    end
    @test ep.auth == KeyAuth("sekrit")

    resp = Servo.handle(ep, NOPARAMS, TestRequest(; query=["key" => "sekrit"]))
    @test String(resp.body) == "principal=user-1 request=TestRequest pathparams=0"
    # outside a request, the scoped values are back to nothing
    @test Servo.principal() === nothing
    @test Servo.request() === nothing
    @test isempty(Servo.pathparams())

    e = @test_throws Servo.HTTPError Servo.handle(ep, NOPARAMS, TestRequest(; query=["key" => "wrong"]))
    @test e.value.status == 401

    # BearerAuth owns the common extraction flow. A validator owns token policy
    # and can return any useful principal.
    auth = Servo.BearerAuth(TestBearerValidator("open-sesame"))
    request = TestBearerRequest("open-sesame")
    principal = Servo.authenticate(auth, request)
    @test principal.token == "open-sesame"
    @test principal.request === request
    @test Servo.authenticate(auth, TestBearerRequest("wrong")) === nothing
    @test Servo.authenticate(auth, TestBearerRequest(nothing)) === nothing
end

@testset "rate limiting" begin
    rl = Servo.RateLimiter(; rps=10.0, burst=2.0)
    @test Servo.allow!(rl, ("a", "ip1"))
    @test Servo.allow!(rl, ("a", "ip1"))
    @test !Servo.allow!(rl, ("a", "ip1"))
    @test Servo.allow!(rl, ("b", "ip1"))  # separate buckets per key
    sleep(0.15)
    @test Servo.allow!(rl, ("a", "ip1"))  # refilled

    # public endpoints enforce the limiter installed by run!
    r = Servo.Router()
    ep = Servo.@GET r "/pub" public format=Servo.TextFormat() function pub() "ok" end
    Servo.PUBLIC_RATE_LIMITER[] = Servo.RateLimiter(; rps=0.1, burst=1.0)
    try
        @test Servo.handle(ep, NOPARAMS, TestRequest(; ip="1.2.3.4")).status == 200
        e = @test_throws Servo.HTTPError Servo.handle(ep, NOPARAMS, TestRequest(; ip="1.2.3.4"))
        @test e.value.status == 429
        # different client ip -> different bucket
        @test Servo.handle(ep, NOPARAMS, TestRequest(; ip="5.6.7.8")).status == 200
    finally
        Servo.PUBLIC_RATE_LIMITER[] = nothing
    end
end

include("ratelimit_tests.jl")
include("http_hardening_tests.jl")

@testset "JSON format extension" begin
    @test Base.get_extension(Servo, :ServoJSONExt) !== nothing
    @test Servo.mime(Servo.JSONFormat()) == "application/json; charset=utf-8"

    r = Servo.Router()
    # JSONFormat is the default; body materializes into a typed struct
    ep = Servo.@POST r "/widgets/{id}" public function makewidget(id::Int, w::Widget; dry::Bool=false)
        (; ok = !dry, echo = w, id)
    end
    @test [(p.name, p.source) for p in ep.params] == [(:id, :path), (:w, :body), (:dry, :query)]
    @test ep.format isa Servo.JSONFormat

    resp = Servo.handle(ep, Dict(:id => "9"),
        TestRequest(; body=JSON.json(Widget(9, ["red", "blue"]))))
    @test resp.status == 200
    out = JSON.parse(String(resp.body))
    @test out.ok == true && out.id == 9 && out.echo.tags == ["red", "blue"]

    # malformed body -> 400
    e = @test_throws Servo.HTTPError Servo.handle(ep, Dict(:id => "9"), TestRequest(; body="{oops"))
    @test e.value.status == 400 && occursin("malformed", e.value.message)
end

@testset "request-target parsing" begin
    @test Servo.splittarget("/a/b?x=1") == ("/a/b", "x=1")
    @test Servo.splittarget("/a/b") == ("/a/b", "")
    @test Servo.splittarget("/?") == ("/", "")

    @test Servo.percentdecode("plain") == "plain"
    @test Servo.percentdecode("a%20b") == "a b"
    @test Servo.percentdecode("%2Fetc%2f") == "/etc/"       # hex is case-insensitive
    @test Servo.percentdecode("a+b") == "a+b"               # '+' is literal in paths
    @test Servo.percentdecode("a+b"; plus=true) == "a b"    # ...but a space in queries
    @test Servo.percentdecode("100%") == "100%"             # malformed escapes pass through
    @test Servo.percentdecode("%GG%1") == "%GG%1"

    # the segments the router matches: query and empty segments dropped,
    # each segment decoded exactly once, an encoded '/' kept inside its segment
    @test Servo.pathsegments("/a/b?x=1") == ["a", "b"]
    @test Servo.pathsegments("/%76%31//users/") == ["v1", "users"]
    @test Servo.pathsegments("/files/a%2Fb") == ["files", "a/b"]
    @test Servo.pathsegments("/x/%2541") == ["x", "%41"]
    @test Servo.pathsegments("/?q=1") == String[]

    @test Servo.querypairs("") == Pair{String, String}[]
    @test Servo.querypairs("a=1&b=two") == ["a" => "1", "b" => "two"]
    @test Servo.querypairs("tag=a%20b&flag") == ["tag" => "a b", "flag" => ""]
    @test Servo.querypairs("q=a+b") == ["q" => "a b"]
    @test Servo.querypairs("&&a=1&") == ["a" => "1"]
    @test Servo.querypairs("=v") == ["" => "v"]
end

@testset "HTTP transport end-to-end" begin
    r = Servo.Router()
    Servo.@GET r "/hello/{name}" public function hello(name::String; excited::Bool=false)
        (; greeting = excited ? "HELLO $(uppercase(name))!" : "hello $name")
    end
    Servo.@POST r "/widgets" public function postwidget(w::Widget)
        (; got = w.id, n = length(w.tags))
    end
    Servo.@GET r "/secret" HeaderAuth("open-sesame") function secret()
        (; principal = Servo.principal())
    end
    Servo.@GET r "/bearer" Servo.BearerAuth(
        (token, _request) -> token == "open-sesame" ? "bearer-user" : nothing,
    ) function bearer()
        (; principal = Servo.principal())
    end
    Servo.@GET r "/boom" public function boom()
        error("kaboom")
    end
    Servo.@GET r "/invalid" public function invalid()
        throw(ArgumentError("invalid endpoint argument"))
    end
    Servo.@GET r "/invalid-override" public function invalidoverride()
        try
            throw(ArgumentError("invalid endpoint argument"))
        catch error
            error isa ArgumentError || rethrow()
            throw(Servo.HTTPError(422, "custom validation response"))
        end
    end
    Servo.@QUERY r "/find" public function findwidget(w::Widget)
        (; found = w.id, n = length(w.tags))
    end
    Servo.@GET r "/docs/{page...}" public format=Servo.TextFormat() function docpage(page::String)
        "doc:$page"
    end
    Servo.register!(r, "GET", "/mirror/**", function mirror(req)
        Servo.Response(200, HTTP.URI(req.target).path)
    end; auth=Servo.Public())
    Servo.register!(r, "GET", "/transport", function transport(req)
        Servo.Response(200, "$(req.proto_major)|$(Servo.clientip(req))")
    end; auth=Servo.Public())

    middleware_paths = String[]
    middleware = handler -> function(request)
        path = HTTP.URI(request.target).path
        push!(middleware_paths, path)
        if path == "/events"
            return HTTP.sse_stream(200) do stream
                write(stream, HTTP.SSEEvent("ready"; event="status"))
            end
        elseif path == "/middleware"
            return HTTP.Response(202, "handled by middleware")
        end
        response = handler(request)
        HTTP.setheader(response, "X-Test-Middleware" => "true")
        return response
    end
    server = Servo.serve!(
        r;
        host="127.0.0.1",
        port=0,
        middleware,
    )
    try
        port = Servo.port(server)
        base = "http://127.0.0.1:$port"
        get(url; kw...) = HTTP.get(base * url; status_exception=false, kw...)

        resp = get("/hello/world")
        @test resp.status == 200
        @test HTTP.header(resp, "Content-Type") == "application/json; charset=utf-8"
        @test HTTP.header(resp, "X-Test-Middleware") == "true"
        @test JSON.parse(String(resp.body)).greeting == "hello world"
        @test JSON.parse(String(get("/hello/world?excited=true").body)).greeting == "HELLO WORLD!"

        resp = get("/middleware")
        @test resp.status == 202
        @test String(resp.body) == "handled by middleware"
        @test "/middleware" in middleware_paths

        # query param coercion failure -> 400 with the JSON error envelope
        resp = get("/hello/world?excited=maybe")
        @test resp.status == 400
        err = JSON.parse(String(resp.body)).error
        @test err.code == 400 && occursin("excited", err.message)

        # JSON body in, JSON out
        resp = HTTP.post(base * "/widgets"; body=JSON.json(Widget(5, ["a"])), status_exception=false)
        @test resp.status == 200 && JSON.parse(String(resp.body)).got == 5
        # empty body -> 400
        @test HTTP.post(base * "/widgets"; status_exception=false).status == 400

        # auth over real HTTP headers
        @test get("/secret").status == 401
        resp = get("/secret"; headers=["X-Api-Key" => "open-sesame"])
        @test resp.status == 200 && JSON.parse(String(resp.body)).principal == "api-user"

        # Servo parses the standard scheme and passes only the token to the
        # application validator.
        @test get("/bearer").status == 401
        @test get("/bearer"; headers=["Authorization" => "Basic open-sesame"]).status == 401
        @test get("/bearer"; headers=["Authorization" => "Bearer"]).status == 401
        @test get("/bearer"; headers=["Authorization" => "Bearer open sesame"]).status == 401
        resp = get("/bearer"; headers=["Authorization" => "bEaReR open-sesame"])
        @test resp.status == 200
        @test JSON.parse(String(resp.body)).principal == "bearer-user"

        # routing errors: plain-text envelope (no endpoint matched)
        @test get("/nope").status == 404
        @test HTTP.put(base * "/hello/world"; status_exception=false).status == 405

        # unhandled handler exception -> sanitized 500 envelope
        resp = get("/boom")
        @test resp.status == 500
        @test JSON.parse(String(resp.body)).error.message == "internal server error"
        @test !occursin("kaboom", String(resp.body))

        # ArgumentError is invalid client input by default. An endpoint can
        # still catch it and throw an explicit HTTPError to replace the policy.
        resp = get("/invalid")
        @test resp.status == 400
        err = JSON.parse(String(resp.body)).error
        @test err.code == 400 && err.message == "invalid endpoint argument"

        resp = get("/invalid-override")
        @test resp.status == 422
        err = JSON.parse(String(resp.body)).error
        @test err.code == 422 && err.message == "custom validation response"

        # the QUERY method over real HTTP, with a JSON body
        resp = HTTP.request("QUERY", base * "/find"; body=JSON.json(Widget(3, ["q"])), status_exception=false)
        @test resp.status == 200
        @test JSON.parse(String(resp.body)).found == 3

        # catch-all endpoint: slash-joined, percent-decoded per segment
        @test String(get("/docs/guide/intro").body) == "doc:guide/intro"
        @test String(get("/docs/a%20b/c").body) == "doc:a b/c"
        @test get("/docs").status == 404

        # raw handler over real HTTP
        @test String(get("/mirror/x/y").body) == "/mirror/x/y"

        # A mounted protocol can stream an HTTP-native response. Normal paths
        # continue through Servo routing.
        resp = get("/events")
        @test resp.status == 200
        @test HTTP.header(resp, "Content-Type") == "text/event-stream"
        @test String(resp.body) == "event: status\ndata: ready\n\n"

        # The same server accepts cleartext HTTP/2 prior knowledge. This also
        # verifies that peer-address capture remains available on an h2 stream.
        resp = HTTP.get(base * "/transport"; protocol=:h2, status_exception=false)
        @test resp.status == 200
        @test String(resp.body) == "2|127.0.0.1"

        # Client-supplied forwarding headers are ignored unless configured.
        forged = ["X-Forwarded-For" => "203.0.113.9"]
        @test String(get("/transport"; headers=forged).body) == "1|127.0.0.1"
        try
            # The proxy appends the address it saw; earlier entries are forgeable.
            Servo.CLIENT_IP_HEADER[] = "X-Forwarded-For"
            resp = get("/transport"; headers=["X-Forwarded-For" => "203.0.113.9, 198.51.100.7"])
            @test String(resp.body) == "1|198.51.100.7"
            Servo.CLIENT_IP_HEADER[] = "Fly-Client-IP"
            @test String(get("/transport"; headers=["Fly-Client-IP" => "198.51.100.8"]).body) ==
                "1|198.51.100.8"
            # A missing header falls back to the transport peer.
            @test String(get("/transport").body) == "1|127.0.0.1"
        finally
            Servo.CLIENT_IP_HEADER[] = ""
        end
    finally
        close(server)
    end
end

@testset "client IP: the proxy's appended header line wins" begin
    # HAProxy's `option forwardfor` adds its own X-Forwarded-For line instead
    # of extending the client's, so the client's forged line comes first.
    req = HTTP.Request("GET", "/", ["X-Forwarded-For" => "203.0.113.9", "Accept" => "*/*",
                                    "X-Forwarded-For" => "198.51.100.7"])
    try
        Servo.CLIENT_IP_HEADER[] = "X-Forwarded-For"
        @test Servo.clientip(req) == "198.51.100.7"
    finally
        Servo.CLIENT_IP_HEADER[] = ""
    end
end

@testset "405 responses list the allowed methods" begin
    r = Servo.Router()
    Servo.register!(r, "GET", "/items/{id}", (req::HTTP.Request) -> "item"; auth=Servo.Public())
    Servo.register!(r, "DELETE", "/items/{id}", (req::HTTP.Request) -> nothing; auth=Servo.Public())
    Servo.register!(r, "POST", "/items/new", (req::HTTP.Request) -> "made"; auth=Servo.Public())
    Servo.register!(r, "POST", "/forms", (req::HTTP.Request) -> "posted"; auth=Servo.Public())
    handler = Servo.httphandler(r)

    resp = handler(HTTP.Request("PUT", "/items/7"))
    @test resp.status == 405
    @test HTTP.header(resp, "Allow") == "DELETE, GET, HEAD"
    # every pattern that matches the path counts, as routing would use it
    @test HTTP.header(handler(HTTP.Request("PUT", "/items/new")), "Allow") == "DELETE, GET, HEAD, POST"
    # HEAD routes like GET, so a path without GET refuses HEAD too
    resp = handler(HTTP.Request("HEAD", "/forms"))
    @test resp.status == 405
    @test HTTP.header(resp, "Allow") == "POST"
    # the header survives a custom onerror that keeps Servo's default response
    quiet = Servo.httphandler(r; onerror=(e, ep, req) -> nothing)
    @test HTTP.header(quiet(HTTP.Request("PATCH", "/forms")), "Allow") == "POST"
end

@testset "the matched endpoint is ambient" begin
    r = Servo.Router()
    Servo.register!(r, "GET", "/users/{id}", function (req)
        ep = Servo.endpoint()
        Servo.Response(200, "$(ep.method) $(ep.path)")
    end; auth=Servo.Public())
    m = Servo.matchroute(r, "GET", "/users/9")
    resp = Servo.handle(m[1], m[2], TestRequest())
    @test String(resp.body) == "GET /users/{id}"
    @test Servo.endpoint() === nothing   # cleared outside the handler

    # bound endpoints too, including tasks spawned inside the handler
    who = Servo.@GET r "/who" public format=Servo.TextFormat() function who()
        fetch(@async Servo.endpoint().name)
    end
    @test String(Servo.handle(who, NOPARAMS, TestRequest()).body) == "who"
    @test Servo.endpoint() === nothing
end

@testset "request method names are not interned" begin
    r = Servo.Router()
    Servo.register!(r, "GET", "/x", (req::HTTP.Request) -> "ok"; auth=Servo.Public())
    handler = Servo.httphandler(r)
    interned(s) = ccall(:jl_symbol_lookup, Ptr{Cvoid}, (Cstring,), s) != C_NULL
    method = "PROBE" * uppercase(string(rand(UInt128); base=36))
    @test handler(HTTP.Request(method, "/x")).status == 405
    @test handler(HTTP.Request(method, "/nope")).status == 404
    @test Servo.matchroute(r, method, "/x") === :method_not_allowed
    @test !interned(method)
    @test handler(HTTP.Request("HEAD", "/x")).status == 200
end

# a scheme typed on HTTP.Request, as HTTP apps write them
struct KeyHeaderAuth <: Servo.AuthScheme end
Servo.authenticate(::KeyHeaderAuth, req::HTTP.Request) =
    HTTP.header(req.headers, "X-Key", "") == "k" ? "key-user" : nothing

struct ProviderDown <: Exception end

# a stream that never ends on its own, like an SSE subscription
mutable struct EndlessBody <: HTTP.AbstractBody
    closed::Bool
end
HTTP.body_read!(b::EndlessBody, dst::Vector{UInt8}) = b.closed ? 0 : (dst[1] = UInt8('.'); 1)
HTTP.body_close!(b::EndlessBody) = (b.closed = true; nothing)
HTTP.body_closed(b::EndlessBody) = b.closed

@testset "HTTP errors, native responses, HEAD, and request accessors" begin
    r = Servo.Router()
    Servo.register!(r, "GET", "/typed/{id}", function typed(req::HTTP.Request)
        Servo.Response(200, "$(Servo.pathparams()[:id]):$(Servo.principal()):$(Servo.query()["q"])")
    end; auth=KeyHeaderAuth())
    Servo.register!(r, "GET", "/challenge", function challenge(req::HTTP.Request)
        throw(Servo.HTTPError(401; headers=["WWW-Authenticate" => "Bearer realm=\"x\""],
                              body="{\"error\":\"invalid_token\"}"))
    end; auth=Servo.Public())
    Servo.register!(r, "GET", "/logout", function logout(req::HTTP.Request)
        throw(Servo.HTTPError(401; headers=["Set-Cookie" => "session=; Max-Age=0",
                                            "Set-Cookie" => "csrf=; Max-Age=0",
                                            "WWW-Authenticate" => "Bearer",
                                            "WWW-Authenticate" => "Basic realm=\"x\"",
                                            "Content-Type" => "application/problem+json"]))
    end; auth=Servo.Public())
    Servo.register!(r, "GET", "/provider", function provider(req::HTTP.Request)
        throw(ProviderDown())
    end; auth=Servo.Public())
    Servo.register!(r, "GET", "/csv", function csv(req::HTTP.Request)
        HTTP.Response(201, ["Content-Disposition" => "attachment"], Vector{UInt8}("a,b"))
    end; auth=Servo.Public())
    Servo.register!(r, "GET", "/events", function events(req::HTTP.Request)
        HTTP.sse_stream(200) do stream
            write(stream, HTTP.SSEEvent("hi"))
        end
    end; auth=Servo.Public())
    Servo.register!(r, "GET", "/endless", function endless(req::HTTP.Request)
        HTTP.Response(200, EndlessBody(false))
    end; auth=Servo.Public())
    Servo.@GET r "/unlimited" Servo.Public(ratelimit=false) format=Servo.TextFormat() function unlimited()
        "ok"
    end
    Servo.@GET r "/method" public format=Servo.TextFormat() function method()
        Servo.withrequest((req::HTTP.Request) -> req.method)
    end

    onerror = function (e, ep, req)
        e isa ProviderDown && return Servo.Response(502, "provider down")
        e isa Servo.HTTPError && e.status == 404 && return Servo.Response(404, "{}"; headers=["Content-Type" => "application/json"])
        return nothing
    end
    handler = Servo.httphandler(r; onerror)

    # HTTP.Request-typed raw handlers and auth schemes, plus Servo.query()
    resp = handler(HTTP.Request("GET", "/typed/7?q=hi", ["X-Key" => "k"]))
    @test resp.status == 200 && String(resp.body) == "7:key-user:hi"
    @test handler(HTTP.Request("GET", "/typed/7?q=hi", ["X-Key" => "k"], "with body")).status == 200
    @test handler(HTTP.Request("GET", "/typed/7")).status == 401

    # HTTPError headers and verbatim body
    resp = handler(HTTP.Request("GET", "/challenge"))
    @test resp.status == 401
    @test HTTP.header(resp, "WWW-Authenticate") == "Bearer realm=\"x\""
    @test String(resp.body) == "{\"error\":\"invalid_token\"}"

    # repeated app headers all survive; an app header replaces the default
    resp = handler(HTTP.Request("GET", "/logout"))
    @test HTTP.headers(resp, "Set-Cookie") == ["session=; Max-Age=0", "csrf=; Max-Age=0"]
    challenges = join(HTTP.headers(resp, "WWW-Authenticate"), ",")
    @test occursin("Bearer", challenges) && occursin("Basic", challenges)
    @test HTTP.headers(resp, "Content-Type") == ["application/problem+json"]

    # onerror maps app exceptions and Servo's own errors; nothing keeps the default
    resp = handler(HTTP.Request("GET", "/provider"))
    @test resp.status == 502 && String(resp.body) == "provider down"
    resp = handler(HTTP.Request("GET", "/nope"))
    @test resp.status == 404 && String(resp.body) == "{}"
    @test handler(HTTP.Request("POST", "/csv")).status == 405

    # a buffered HTTP.Response passes through; a streaming one is wrapped in a
    # StreamBody that reads and closes the original stream
    resp = handler(HTTP.Request("GET", "/csv"))
    @test resp.status == 201 && String(resp.body) == "a,b"
    @test HTTP.header(resp, "Content-Disposition") == "attachment"
    resp = handler(HTTP.Request("GET", "/events"))
    @test resp.status == 200 && resp.body isa Servo.StreamBody
    @test HTTP.header(resp, "Content-Type") == "text/event-stream"
    buf = Vector{UInt8}(undef, 64)
    n = HTTP.body_read!(resp.body, buf)
    @test String(buf[1:n]) == "data: hi\n\n"
    HTTP.body_close!(resp.body)
    @test HTTP.body_closed(resp.body)

    # HEAD routes like GET
    @test handler(HTTP.Request("HEAD", "/csv")).status == 201
    # HEAD closes a streaming body before returning it; HTTP.jl's stream server
    # would otherwise read an endless body to its end, which never comes
    resp = handler(HTTP.Request("HEAD", "/endless"))
    @test resp.status == 200 && HTTP.body_closed(resp.body)
    @test !HTTP.body_closed(handler(HTTP.Request("GET", "/endless")).body)

    # typed endpoints read the raw request through Servo.withrequest
    @test String(handler(HTTP.Request("GET", "/method")).body) == "GET"

    # Public(ratelimit=false) skips the public rate limiter
    try
        Servo.PUBLIC_RATE_LIMITER[] = Servo.RateLimiter(; rps=0.0, burst=0.0)
        @test handler(HTTP.Request("GET", "/unlimited")).status == 200
        resp = handler(HTTP.Request("GET", "/csv"))
        @test resp.status == 429
        @test HTTP.header(resp, "Retry-After") == ""  # a zero rate never refills
        # a tiny rate caps Retry-After instead of overflowing Int into a 500
        Servo.PUBLIC_RATE_LIMITER[] = Servo.RateLimiter(; rps=1e-30, burst=1.0)
        @test handler(HTTP.Request("GET", "/csv")).status == 201
        resp = handler(HTTP.Request("GET", "/csv"))
        @test resp.status == 429 && HTTP.header(resp, "Retry-After") == "86400"
    finally
        Servo.PUBLIC_RATE_LIMITER[] = nothing
    end

    @test Servo.header(Servo.Response(200, "x"; headers=["Content-Type" => "text/plain"]), "content-type") == "text/plain"
    @test Servo.header(Servo.Response(200), "ETag", "none") == "none"

    # over a real server, through both serve! and a plain HTTP.serve!:
    # streams arrive intact, HEAD has no body
    plain = HTTP.serve!(handler, "127.0.0.1", 0)
    try
        resp = HTTP.get("http://127.0.0.1:$(HTTP.port(plain))/events")
        @test resp.status == 200 && String(resp.body) == "data: hi\n\n"
    finally
        close(plain)
    end
    server = Servo.serve!(r; host="127.0.0.1", port=0, onerror)
    try
        base = "http://127.0.0.1:$(Servo.port(server))"
        resp = HTTP.get(base * "/events")
        @test resp.status == 200 && String(resp.body) == "data: hi\n\n"
        resp = HTTP.request("HEAD", base * "/csv")
        @test resp.status == 201 && isempty(resp.body)
        @test HTTP.get(base * "/provider"; status_exception=false).status == 502
    finally
        close(server)
    end
end

@testset "CORS and access log middleware" begin
    ok = req -> HTTP.Response(200, ["Vary" => "Accept-Encoding"], "ok")
    origin(o) = ["Origin" => o]

    allowlist = Servo.cors_middleware(ok, ["https://app.example.com"])
    resp = allowlist(HTTP.Request("GET", "/", origin("https://app.example.com")))
    @test HTTP.header(resp, "Access-Control-Allow-Origin") == "https://app.example.com"
    @test HTTP.header(resp, "Access-Control-Allow-Credentials") == "true"
    @test HTTP.header(resp, "Vary") == "Accept-Encoding, Origin"
    resp = allowlist(HTTP.Request("GET", "/", origin("https://evil.example.com")))
    @test resp.status == 200
    @test HTTP.header(resp, "Access-Control-Allow-Origin") == ""
    @test HTTP.header(resp, "Vary") == "Accept-Encoding, Origin"

    # Preflight is answered without calling the handler and allows the
    # headers the browser asked for.
    preflight = HTTP.Request("OPTIONS", "/", [
        "Origin" => "https://app.example.com",
        "Access-Control-Request-Headers" => "X-Api-Key, Content-Type",
    ])
    resp = allowlist(preflight)
    @test resp.status == 204
    @test HTTP.header(resp, "Access-Control-Allow-Headers") == "X-Api-Key, Content-Type"
    @test occursin("POST", HTTP.header(resp, "Access-Control-Allow-Methods"))
    resp = allowlist(HTTP.Request("OPTIONS", "/", origin("https://evil.example.com")))
    @test resp.status == 204
    @test HTTP.header(resp, "Access-Control-Allow-Methods") == ""

    # Allow-all answers `*` without credentials, so browsers don't send cookies
    # cross-origin and other sites can't read a signed-in user's responses.
    anyorigin = Servo.cors_middleware(ok)
    for o in ("https://evil.example.com", "null")
        resp = anyorigin(HTTP.Request("GET", "/", origin(o)))
        @test HTTP.header(resp, "Access-Control-Allow-Origin") == "*"
        @test HTTP.header(resp, "Access-Control-Allow-Credentials") == ""
        @test HTTP.header(resp, "Vary") == "Accept-Encoding"
    end
    @test HTTP.header(anyorigin(HTTP.Request("GET", "/")), "Access-Control-Allow-Origin") == "*"
    resp = anyorigin(HTTP.Request("OPTIONS", "/", origin("https://evil.example.com")))
    @test resp.status == 204
    # one of httphandler's three response types, so wrapping it keeps the
    # server's write path statically dispatched under juliac --trim
    @test resp isa HTTP.Response{Vector{UInt8}}
    @test HTTP.header(resp, "Access-Control-Allow-Origin") == "*"
    @test HTTP.header(resp, "Access-Control-Allow-Credentials") == ""
    @test occursin("POST", HTTP.header(resp, "Access-Control-Allow-Methods"))

    # The access log records the path but never the query string.
    logged = Servo.accesslog_middleware(ok)
    @test_logs (:info, "GET /users/7") logged(HTTP.Request("GET", "/users/7?token=secret"))
end

@testset "HTTP middleware validation" begin
    @test_throws ArgumentError Servo.serve!(
        Servo.Router();
        host="127.0.0.1",
        port=0,
        middleware=_ -> 42,
    )
end

@testset "run! lifecycle & config" begin
    configdir = mktempdir()
    write(joinpath(configdir, "config.toml"), """
    greeting = "base"
    port = 8080
    """)
    write(joinpath(configdir, "config-local.toml"), """
    greeting = "hello local"

    [database]
    host = "localhost"
    """)
    write(joinpath(configdir, ".config-local.toml"), """
    apikey = "shh"
    """)

    r = Servo.Router()
    Servo.@GET r "/greet" public function greet()
        (; msg = Servo.config("greeting"))
    end

    setup_calls = Ref(0)
    setup_greeting = Ref("")
    setup = function ()
        setup_calls[] += 1
        setup_greeting[] = Servo.config("greeting")
        return nothing
    end
    run_middleware = handler -> req ->
        HTTP.URI(req.target).path == "/run-middleware" ?
            HTTP.Response(202, "run middleware") : handler(req)
    server = Servo.run!("TestApp", "local"; router=r, host="127.0.0.1", port=0,
                        configdir, configs=Dict("version" => "1.2.3"), setup,
                        middleware=run_middleware, accesslog=false, log=false)
    try
        port = Servo.port(server)
        base = "http://127.0.0.1:$port"

        # setup runs once, after profile configuration is available.
        @test setup_calls[] == 1
        @test setup_greeting[] == "hello local"

        # config layering: profile toml overrides base; secrets file and configs loaded
        @test Servo.profile() == "local"
        @test Servo.config("greeting") == "hello local"
        @test Servo.config("database.host") == "localhost"
        @test Servo.config("apikey") == "shh"
        @test Servo.config("missing", "fallback") == "fallback"
        @test JSON.parse(String(HTTP.get(base * "/greet").body)).msg == "hello local"
        resp = HTTP.get(base * "/run-middleware"; headers=["Origin" => "http://localhost:3000"],
                        status_exception=false)
        @test resp.status == 202
        @test String(resp.body) == "run middleware"
        @test HTTP.header(resp, "Access-Control-Allow-Origin") == "*"

        # builtin endpoints
        @test String(HTTP.get(base * "/status").body) == "ok"
        @test String(HTTP.get(base * "/version").body) == "1.2.3"

        # local profile -> CORS on for any origin (without credentials), preflight answered
        resp = HTTP.get(base * "/status"; headers=["Origin" => "http://localhost:3000"])
        @test HTTP.header(resp, "Access-Control-Allow-Origin") == "*"
        @test HTTP.header(resp, "Access-Control-Allow-Credentials") == ""
        resp = HTTP.request("OPTIONS", base * "/greet"; headers=["Origin" => "http://localhost:3000"],
                            status_exception=false)
        @test resp.status == 204
        @test HTTP.header(resp, "Access-Control-Allow-Methods") != ""

        # run! installed the public rate limiter
        @test Servo.PUBLIC_RATE_LIMITER[] isa Servo.RateLimiter
    finally
        close(server)
        Servo.PUBLIC_RATE_LIMITER[] = nothing
    end

    # builtins=false leaves /status and /version to the app
    r3 = Servo.Router()
    server = Servo.run!("TestApp", "prod"; router=r3, host="127.0.0.1", port=0, configdir,
                        builtins=false, accesslog=false, log=false)
    try
        @test isempty(r3.endpoints)
    finally
        close(server)
        Servo.PUBLIC_RATE_LIMITER[] = nothing
    end

    # A failed setup stops before Servo registers builtins or opens a listener.
    failed_router = Servo.Router()
    @test_throws ErrorException Servo.run!(
        "TestApp",
        "local";
        router=failed_router,
        host="127.0.0.1",
        port=0,
        configdir,
        setup=() -> error("provisioning failed"),
        accesslog=false,
        log=false,
    )
    @test isempty(failed_router.endpoints)

    # non-local profile: no CORS, and the configured rate limit is enforced
    r2 = Servo.Router()
    server = Servo.run!("TestApp", "prod"; router=r2, host="127.0.0.1", port=0, configdir,
                        configs=Dict("public_ratelimit_rps" => 0.01, "public_ratelimit_burst" => 2.0,
                                     "cors_origins" => "https://app.example.com, https://admin.example.com",
                                     "client_ip_header" => "Fly-Client-IP"),
                        accesslog=false, log=false)
    try
        port = Servo.port(server)
        base = "http://127.0.0.1:$port"
        @test Servo.profile() == "prod"
        @test Servo.config("greeting") == "base"  # no config-prod.toml -> base value
        resp = HTTP.get(base * "/status"; status_exception=false)
        @test resp.status == 200
        @test HTTP.header(resp, "Access-Control-Allow-Origin") == ""
        resp = HTTP.get(base * "/status"; headers=["Origin" => "https://admin.example.com"],
                        status_exception=false)
        @test HTTP.header(resp, "Access-Control-Allow-Origin") == "https://admin.example.com"
        resp = HTTP.get(base * "/status"; headers=["Origin" => "https://evil.example.com"],
                        status_exception=false)
        @test HTTP.header(resp, "Access-Control-Allow-Origin") == ""
        # retry=false: the client would otherwise honor Retry-After and wait
        resp = HTTP.get(base * "/status"; status_exception=false, retry=false)
        @test resp.status == 429
        @test HTTP.header(resp, "Retry-After") == "100"
        # the proxy-set client address keys its own bucket
        @test HTTP.get(base * "/status"; headers=["Fly-Client-IP" => "198.51.100.8"],
                       status_exception=false).status == 200
    finally
        close(server)
        Servo.PUBLIC_RATE_LIMITER[] = nothing
        Servo.CLIENT_IP_HEADER[] = ""
    end
end

@testset "typed config lookups" begin
    empty!(Servo.CONFIG)
    Servo.loadconfig!(; configs=Dict{String,Any}(
        "port" => "9001", "workers" => 4, "ratio" => 2, "rate" => " 1.5 ",
        "flag" => "TRUE", "off" => false, "bad" => "nope", "list" => ["a"],
    ), log=false)
    @test Servo.config("port", 8080) === 9001
    @test Servo.config("workers", 1) === 4
    @test Servo.config("missing", 7) === 7
    @test Servo.config("ratio", 1.0) === 2.0
    @test Servo.config("rate", 1.0) === 1.5
    @test Servo.config("flag", false) === true
    @test Servo.config("off", true) === false
    @test_throws ArgumentError Servo.config("bad", 1)
    @test_throws ArgumentError Servo.config("bad", false)
    @test_throws ArgumentError Servo.config("list", 1.0)
    @test Servo._origins(" https://a.example, https://b.example ") ==
          ["https://a.example", "https://b.example"]
    @test Servo._origins(["https://a.example"]) == ["https://a.example"]
    @test Servo._origins(Any["https://a.example"]) == ["https://a.example"]
    @test_throws ArgumentError Servo._origins(1)
    empty!(Servo.CONFIG)
end

@testset "canonical route paths" begin
    for (target, expected) in (
        ("/", "/"), ("///?x=1", "/"), ("/%76%31//users?x=1", "/v1/users"),
        ("/v1/items/a%2fb/c/", "/v1/items/a%2Fb/c"), ("/a%252Fb", "/a%252Fb"),
        ("/a%3fb?x=1", "/a%3Fb"), ("/%2541", "/%2541"), ("/100%", "/100%25"),
        ("/caf%C3%A9/a+b", "/café/a+b"),
    )
        path = Servo.routepath(target)
        @test path == expected
        @test Servo.pathsegments(path) == Servo.pathsegments(target)
        @test Servo.routepath(path) == path
    end
end

@testset "HTTP response conversion" begin
    bytes = UInt8[0x6f, 0x6b]
    for (body, expected) in (
        ("hello", "hello"), (bytes, bytes), (HTTP.BytesBody(bytes), bytes),
        (codeunits("str"), "str"), (HTTP.BytesBody(codeunits("str")), "str"),
    )
        r = HTTP.Response(201, body; headers=["X-K" => "1"])
        converted = Servo.fromhttp(r)
        @test converted isa Servo.Response && converted.status == 201
        @test Servo.header(converted, "X-K") == "1"
        @test converted.body === expected
        @test Servo.toresponse(Servo.TextFormat(), r).body === expected
    end
    for data in (copy(bytes), codeunits("ok"))
        body = HTTP.BytesBody(data)
        @test HTTP.body_read!(body, zeros(UInt8, 1)) == 1
        r = HTTP.Response(200, body)
        @test Servo.fromhttp(r).body == UInt8[0x6b]
        @test Servo.toresponse(Servo.TextFormat(), r).body == UInt8[0x6b]
        @test length(body) == 1
    end

    custom = EndlessBody(false)
    @test_throws ArgumentError Servo.fromhttp(HTTP.Response(200, custom))
    wrapped = HTTP.Response(200, Servo.StreamBody(custom))
    @test Servo.fromhttp(wrapped).response === wrapped
    @test Servo.toresponse(Servo.TextFormat(), wrapped).response === wrapped
    HTTP.body_close!(wrapped.body)
    @test HTTP.body_closed(custom)

    # Exercise both branches of the raw handler pipeline with an erased response.
    router = Servo.Router()
    current = Ref{HTTP.Response}(HTTP.Response(204))
    Servo.register!(router, :GET, "/response", function(req::HTTP.Request)
        return Servo.fromhttp(current[])
    end; auth=Servo.Public())
    handler = Servo.httphandler(router)
    @test handler(HTTP.Request("GET", "/response")).status == 204
    current[] = HTTP.Response(200, HTTP.EmptyBody(); content_length=42)
    @test handler(HTTP.Request("HEAD", "/response")).content_length == 42
    @test !HTTP.hasheader(current[], "Content-Length")
    current[] = HTTP.Response(200, HTTP.BytesBody(codeunits("str")))
    @test handler(HTTP.Request("GET", "/response")).body == "str"
    stream = HTTP.SSEStream()
    current[] = HTTP.Response(200, stream; headers=["Content-Type" => "text/event-stream"])
    head = handler(HTTP.Request("HEAD", "/response"))
    @test head isa HTTP.Response{Servo.StreamBody}
    @test HTTP.header(head, "Content-Type") == "text/event-stream"
    @test HTTP.body_closed(stream)
end

end # @testset "Servo"

# OpenAPI 1 requires Julia 1.11. CI disables only this optional extension on 1.10.
if get(ENV, "SERVO_TEST_OPENAPI", "true") == "true"
    include("openapi_tests.jl")
end
include("trim_compile_tests.jl")
