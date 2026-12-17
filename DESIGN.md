# Servo 1.0 design

Servo is an **application driver**: you have a Julia package that does something
useful (the "domain" layer), and Servo turns it into a running service that
others can call. This document describes the 2.0 interface, rebuilt top-down from
the lessons of three bottoms-up implementations (Servo 1.x, Roam, league-easy).

## Principles

1. **Explicit over ambient.** An endpoint's routing, argument binding, auth, and
   serialization are all declared *at the endpoint*, not implied by which global
   router it happened to be registered on. The failure mode this kills: an
   endpoint that is accidentally public.
2. **The route table is data.** `Endpoint` and `Router` are plain, introspectable
   values (method, path, typed params, auth scheme, format). API catalogs, docs,
   client/MCP tool generation can walk them instead of being hand-maintained.
3. **Fail at load time.** Structural mistakes — missing auth, path/argument
   mismatches, a format whose implementation isn't loaded — throw when the app
   *loads* (macro expansion / endpoint construction), never on the first request.
4. **Small core, open seams.** The core defines interfaces in terms of plain
   Julia; concrete serialization (JSON) plugs in through a package extension, and
   transports plug in through a three-function accessor interface.
5. **Minimal dependencies.** Servo depends on `Figgy` (config) and `HTTP` (the
   flagship transport). `JSON` (the default format, extension `ServoJSONExt`)
   is a weak dependency — an app does `using Servo, JSON`.
6. **Trim-compilable core.** juliac `--trim=safe` must be able to verify the
   core request path (league-easy's deployment constraint). This is enforced by
   a JuliaC trim workload in the test suite and shaped several choices below.

## The layer model

An endpoint invocation crosses four independently-pluggable concerns:

```
        ┌────────────────────────────────────────────────────────┐
request │ Transport   how bytes arrive/leave    (HTTP, TCP, gRPC)│
   │    ├────────────────────────────────────────────────────────┤
   ▼    │ Routing     which endpoint?           (method + path)  │
        ├────────────────────────────────────────────────────────┤
        │ Auth        who is calling?           (AuthScheme)     │
        ├────────────────────────────────────────────────────────┤
        │ Binding     transport data → args     (Params + Format)│
        ├────────────────────────────────────────────────────────┤
        │ Domain      your function             (plain Julia)    │
        └────────────────────────────────────────────────────────┘
```

The generic pipeline (`Servo.handle`) is transport-independent:

```
authenticate (or rate-limit if Public)
→ bind(endpoint, pathparams, request) → (args, kwargs)
→ endpoint.target(args...; kwargs...)
→ toresponse: Servo.Response passthrough | nothing → 204 | value → serialize(format)
```

## Core model

```julia
struct Endpoint          # concrete: no type parameters
    name::String                            # e.g. "simulate" (the function name)
    method::Symbol                          # :GET, :POST, :PUT, :DELETE, :PATCH, :QUERY
    path::String                            # "/v1/users/{id}"
    segments::Vector{Segment}               # parsed pattern (see Routing below)
    params::Vector{Param}                   # name, type, source, required
    target::Any                             # the domain function (introspection)
    binder::Any                             # (format, pathparams, query, body) -> result
    auth::AuthScheme                        # mandatory
    format::Format                          # payload (de)serialization
    handler::HandlerFn                      # type-erased request pipeline
end
```

Requests are served through the `handler`, a **type-erased but statically
dispatched** pipeline (the "cfunction trick", shared with Reseau): at endpoint
construction, the endpoint's concrete binder/auth/format are closed over in a
`RequestHandler`, and a `@generated` per-handler-type `@cfunction` (the handler
object rides in the first C argument; the request crosses as a pointer to a
concrete mutable `HandlerCall`) yields a fixed-signature `ccall`. So one single
mechanism serves every endpoint: `Endpoint` is a concrete struct, the route
table is a `Vector{Endpoint}` with no abstract dispatch anywhere from router
match to handler invocation, and *inside* each handler everything still compiles
against that endpoint's concrete types — which is exactly what juliac
`--trim=safe` verification needs. Two consequences:

- **endpoints are constructed at runtime** (registration in `Servo.@init` /
  `__init__`): the handler captures a function pointer that would go stale in a
  precompile image;
- generated binders are wrapped in a non-`Function` `Binder{F}` struct — bare
  closures passed through keyword arguments get de-specialized by Julia's
  `::Function` heuristic, which would make handler construction dynamic.

The endpoint macros *generate* the binder from the function signature with every
parameter type as a literal `Type` argument, so extraction, coercion,
deserialization, and the final call all dispatch statically. Hand-constructed
endpoints fall back to a reflective `GenericBinder` that interprets `params`
dynamically at request time (fine for ordinary apps; not trim-verifiable).

`Param.source` is one of `:path`, `:query`, `:body`. The binding convention
(derived from the function signature by the `@GET`/`@POST`/… macros):

- positional argument whose name matches a `{segment}` → path parameter, coerced
  from its string form to the declared type (`Int`, `Float64`, `Bool`,
  `Vector{T}` via comma-split, `Union{Nothing,T}`, anything with
  `parse(T, ::String)`);
- the final positional argument *not* matching a path segment → the request
  body, deserialized via the endpoint's `Format` (`POST`/`PUT`/`PATCH` only —
  a stray body arg on `GET` is a load-time error, since it's almost always a
  misspelled path param);
- keyword arguments → query parameters, coerced like path params. **Keywords
  without defaults are required** (400 when absent); with defaults, an absent
  query param simply isn't passed so the function's own default applies.

Coercion failures, missing required params, and malformed bodies are all
`HTTPError(400, ...)` naming the offending parameter — never a raw string handed
to your function (a 1.x bug class).

### Return protocol

A handler may return:

- any value → serialized with the endpoint's format, status 200;
- `nothing` → 204 No Content;
- `Servo.Response(status, body; headers)` → passed through verbatim (201/302/
  custom content types) — non-trivial endpoints no longer need to abandon the
  macros (the Roam limitation);
- or throw `Servo.HTTPError(status, msg; headers, body)` (helpers: `badrequest`,
  `unauthorized`, `forbidden`, `notfound`). `headers` carry e.g.
  `WWW-Authenticate` or `Retry-After`; `body` replaces the envelope for clients
  that expect another error shape (OAuth errors, legacy bodies). An uncaught
  `ArgumentError` is a 400 by default, so domain validation can stay
  independent of Servo. An endpoint can catch it and throw an explicit
  `HTTPError` to replace that policy. Any other exception logs the backtrace
  and returns a sanitized 500.

Errors serialize into a stable envelope with the endpoint's format:
`{"error": {"message": ..., "code": ...}}`.

Apps with their own exception types (or their own envelope) pass
`onerror(exception, endpoint, request) -> Servo.Response | nothing` to
`httphandler`/`serve!`/`run!`. It sees every exception first, including Servo's
own 404/405/401/400 `HTTPError`s, inside the `catch` (so `catch_backtrace()`
works, e.g. for incident alerts); `nothing` keeps the default mapping.

## Routing

`Servo.Router` speaks (a superset of) HTTP.Router's route grammar, per segment:

| pattern | matches | binds |
|---|---|---|
| `widgets` | exactly `widgets` | — |
| `{id}` | any single segment | `id`, coerced to the argument's type |
| `*` | any single segment | nothing |
| `{rest...}` | all remaining segments (≥1; final only) | `rest::String`, slash-joined |
| `**` | all remaining segments (≥1; final only) | nothing |

The named catch-all is a Servo addition — HTTP.Router's `**` can't expose what
it matched. `{id:regex}` constraints are deliberately dropped: their dominant
use (reject non-numeric ids) is better served by typed parameters (`id::Int` →
400 with a message); routing-fallthrough-by-regex can return later as a capture
constraint if ever needed.

**Specificity is specified, not emergent.** When several patterns match,
compare them segment-by-segment from the left — literal > single-segment match
(`{name}`/`*`) > catch-all — first difference wins, full tie goes to the
earlier registration. This reproduces HTTP.Router's exact-first backtracking
winner on every overlap, but as a two-line documented rule. Registering a
second route with the same *match shape* (`/users/{id}` vs `/users/*`) replaces
the first with a warning. Each route with literals is indexed under one
literal and its segment position. Registration chooses the shortest candidate
list at that time. Patterns without literals are always candidates. Matching
still checks the entire pattern and breaks ties by registration order. The
ordered `Vector{Endpoint}` remains available for introspection. Update routes
through `register!` and `empty!` so the index stays in sync.

**Raw handlers** are the escape hatch (and the HTTP.Router migration path) for
routes that don't fit the endpoint model — file serving, proxies, protocol
facades (OAuth callbacks, MCP):

```julia
Servo.register!(router, :GET, "/files/**", req -> Servo.Response(200, ...);
                auth=Servo.Public())
```

The handler gets the raw transport request and returns a `Servo.Response` (or
`nothing`/a value, serialized with the route's `format`); captures are available
via `Servo.pathparams()`, the whole query via `Servo.query()`, and the matched
endpoint via `Servo.endpoint()` (its `method` and `path` name the route as
registered). No binding, no
format negotiation — but **auth is not an escape hatch**: raw routes declare
`auth` like every other endpoint, public ones get the default rate limiting
(`Servo.Public(ratelimit=false)` opts a route out, e.g. for internal callers
that batch).

On HTTP, a raw handler may also return an `HTTP.Response`. Buffered bodies
(strings, byte vectors) are sent as usual. Any other body, such as an SSE
stream or a protocol library's own response, is wrapped in a `Servo.StreamBody`:
one concrete body type that calls the wrapped body's `body_read!`/`body_close!`/
`body_closed` through function pointers specialized on its type (the
`HandlerFn` trick again). So `httphandler` returns a closed set of response
types and the server's write path stays statically dispatched under juliac
--trim, streams included.

Routing matches a request by `Servo.pathsegments(req.target)`: the query and
empty segments are dropped and each segment is percent-decoded once. Middleware
that classifies requests by path before the router runs (rate limits, access
logs) should use the same function, so it reads every path the way routing does.
A 405 lists the methods the path has routes for in `Allow`.

`HEAD` requests are routed like `GET`, and HTTP.jl sends no body. A streaming
body is closed before Servo returns it, since HTTP.jl's stream server would
otherwise read an endless stream such as SSE forever.

**Trim:** type the handler's request argument, `f(req::HTTP.Request)`, and an
auth scheme's `authenticate(::MyScheme, req::HTTP.Request)`. `HTTP.Request` is
parametric in its body type, so Servo narrows the erased request to the types
HTTP.jl's server produces (plus in-process requests with a `String` body)
before calling them; for callees that accept only `HTTP.Request`, the open
fallback is folded away at compile time. Untyped handlers cost one dynamic
dispatch.

`httphandler` returns exactly three concrete types: `HTTP.Response{String}`,
`HTTP.Response{Vector{UInt8}}`, and `HTTP.Response{Servo.StreamBody}`. App
middleware wrapped around it must keep to that set. A fourth type (for example
`HTTP.Response(204)`, whose body is `EmptyBody`) widens the server's response
to the abstract `HTTP.Response`, and the verifier then reports dynamic calls
inside HTTP.jl's write path, far from the cause. Build extra responses with a
`String` or `Vector{UInt8}` body (`HTTP.Response(204, UInt8[])`).

### Migrating from HTTP.Router

- `register!(r, "GET", "/api/thing/{id}", handler)` → same call plus `auth=...`;
  handlers can keep returning `HTTP.Response`, read captures from
  `Servo.pathparams()` instead of `HTTP.getparams(req)` — or better, become
  bound endpoints and receive typed arguments. Domain code that throws
  `HTTP.StatusError` maps through `onerror`.
- `*` positional wildcards (league-easy's `extract_path_param(req, 3)` pattern)
  → name the segment (`{id}`) and take it as an argument; index drift disappears.
- `{id:[0-9]+}` → `id::Int`.
- The nested-router auth pattern (`register!(pub, "/v1/**", authed_router)`) has
  no equivalent because it has no *need*: auth is declared per endpoint.
- Method-wildcard registrations (mostly used for those mounts) are dropped;
  OPTIONS is handled centrally by the CORS middleware.

## Seam 1: Format (serialization)

```julia
abstract type Format end
serialize(f, value)             -> String | Vector{UInt8}
deserialize(f, ::Type{T}, body) -> T
mime(f)                         -> String
```

`JSONFormat()` is the *marker* (defined dep-free in core, and the default for
endpoints); its implementation lives in the `ServoJSONExt` package extension,
active when JSON.jl is loaded. Constructing a JSON endpoint without JSON loaded
is an immediate `ArgumentError` telling you the fix. `TextFormat()` is a complete
zero-dep reference implementation (and what the builtin `/status`, `/version`
endpoints use).

Adding e.g. protobuf or MessagePack = a subtype + three methods, in another
extension or a user package.

## Seam 2: Transport

A transport teaches Servo to read its request type with three accessors —

```julia
Servo.rawbody(req)   -> bytes | string | nothing
Servo.rawquery(req)  -> iterable of String => String pairs
Servo.clientip(req)  -> anything hashable (rate-limit key) | nothing
```

— then drives `matchroute` + `handle` itself and translates `Servo.Response` /
`HTTPError` onto its wire. The HTTP implementation ([src/http.jl](src/http.jl))
is ~100 lines; the test suite contains a second, ~10-line mock transport that
exercises the whole pipeline without HTTP.

### How other implementations would look

- **gRPC**: routing by service/method name rather than path — register endpoints
  with a path like `/pkg.Service/Method` (no captures); `rawbody` returns the
  message bytes; a `ProtobufFormat <: Format` deserializes into the generated
  struct types; `rawquery` returns metadata pairs. Status codes map from
  `HTTPError` (400→INVALID_ARGUMENT, 401→UNAUTHENTICATED, 429→RESOURCE_EXHAUSTED).
- **JSON-RPC (single-POST dispatch)**: the transport parses `{method, params, id}`,
  synthesizes a route lookup on `method`, presents named `params` via `rawquery`
  and positional ones via `rawbody`, and wraps results/errors in the JSON-RPC
  envelope. Same endpoints, no HTTP semantics assumed.
- **Raw TCP + MessagePack**: a framed protocol where each frame carries
  (path, query pairs, payload); implement the three accessors over the frame
  struct, serve with a `Sockets.accept` loop calling `handle`.

The seam deliberately does *not* abstract response streaming, server push, or
transport-specific auth material beyond "the request object" — those can extend
the interface when a real second transport lands, rather than being speculated
now.

## Auth

```julia
abstract type AuthScheme end
authenticate(scheme, request) -> principal | nothing   # nothing ⇒ 401
struct Public <: AuthScheme end                        # explicit opt-out
BearerAuth(validator)                                  # standard bearer flow
```

**Every endpoint must declare `auth`.** The macros accept the literal `public`
(reads well, becomes `Public()`) or any `AuthScheme` value; omitting it errors at
macro-expansion time, i.e. when the app package is loaded/precompiled. The
`Endpoint` constructor enforces the same for non-macro registration.

- The *principal* is whatever `authenticate` returns — a user id, JWT claims, a
  rich context struct. Handlers read it with `Servo.principal()` (and the raw
  request with `Servo.request()`) — `ScopedValue`s, so the context propagates
  into tasks spawned inside a handler. Servo uses ScopedValues.jl directly; it
  supplies Julia 1.10 support and forwards to Base.ScopedValues on Julia 1.11+.
- `Public` endpoints skip authentication but get the default **rate limiter**
  installed by `run!`: a token bucket keyed by (endpoint, client IP), configured
  via `public_ratelimit_rps` / `public_ratelimit_burst` (defaults 5/20), and
  answering with a 429 and `Retry-After`; `Public(ratelimit=false)` opts an
  endpoint out. The
  client IP is the connection's peer address unless `client_ip_header` names a
  header set by a trusted proxy (`Fly-Client-IP`, or `X-Forwarded-For`, whose
  last entry is used). Client-sent forwarding headers are never trusted by
  default, since a forged value would get a fresh bucket per request. For the
  same reason an IPv6 client is keyed by its /64 prefix: it can usually send
  from any address in that prefix.
- `BearerAuth(validator)` implements the shared bearer flow. Servo extracts the
  token with `bearertoken(request)`, then calls
  `authenticatebearer(validator, token, request)`. Its default method invokes
  `validator(token, request)`. An application can use a function or extend
  `authenticatebearer` for its own validator type. The validator owns token
  verification, token-store checks, and construction of the principal.
- Concrete JWT/OIDC providers, API keys, HMAC sessions, and application
  authorization rules remain outside Servo. The `authenticate` contract and
  `BearerAuth` validator seam are the stable base for those policies.

## Declaring endpoints

```julia
module Soleil
using Servo, JSON, Solar

Servo.@init begin
    Servo.@POST "/v1/simulate" public function simulate(spec::Solar.SimulationConfig; year::Int=2026)
        return Solar.simulate(spec; year)
    end

    Servo.@GET "/v1/position/{lat}/{lon}" public function position(lat::Float64, lon::Float64; hour::Int=12)
        return Solar.solar_position(Solar.Location(lat, lon), hour)
    end
end

run!(profile=""; kw...) = Servo.run!("Soleil", profile; kw...)
run(profile=""; kw...) = Servo.run("Soleil", profile; kw...)

end
```

`Servo.@init` wraps the registrations in the module's `__init__` (guarded against
precompilation) — registration is a runtime side effect and must happen at load
time. Macros default to the global `Servo.ROUTER`; pass an explicit first
argument (`Servo.@GET myrouter "/path" ...`) for isolated routers (tests, or
multiple apps in one process). `format=SomeFormat()` overrides the JSON default
per endpoint.

## Running an app

```julia
Servo.run!(name, profile; router, host, port, configdir, configs, setup, accesslog, log)
Servo.run(...)   # run! + wait for SIGINT, then clean shutdown
```

`run!`:

1. loads config via Figgy, weakest → strongest: `config.toml` → env
   (`PROFILE`/`PORT`/`VERSION` only) → program args (`--key=value`) → `configs`
   kwarg → explicit `profile` argument → `config-<profile>.toml` →
   `.config-<profile>.toml` (secrets, gitignored). `Servo.config("a.b")` reads it
   anywhere, with dotted-key traversal;
2. calls `setup` once. This callback can read the loaded config and perform
   required idempotent provisioning. A failure stops startup before the
   listener opens;
3. installs the public rate limiter;
4. registers builtin `GET /status` ("ok") and `GET /version` (the `version`
   config key) unless the app already claimed those routes or passed
   `builtins=false`;
5. serves HTTP with the error-envelope handler, access logging (method and
   path, never the query string), and CORS for the origins in `cors_origins`.
   Without that key, the `local` profile allows every origin and other
   profiles send no CORS headers. Preflight `OPTIONS` is answered centrally,
   ending 1.x's per-route OPTIONS registration wart. Allowing every origin
   sends `Access-Control-Allow-Origin: *` without credentials, so browsers
   don't send cookies and other sites can't read a signed-in user's data. An
   origin in `cors_origins` is echoed back with credentials allowed, and those
   responses carry `Vary: Origin`.

## Fixed from the 1.x lineage

- **Concurrency bug**: 1.x shared one `args = []` buffer per route across
  concurrent requests; binding is now pure per-request.
- **200-only responses** → the return protocol above.
- **Silent coercion fallback** (failed parse returned the raw string; untyped
  args got regex-guessed types) → typed 400s; untyped params are always `String`.
- **No error middleware** → uniform envelope + sanitized 500s on every route.
- **OPTIONS/CORS per-route hacks** → handled once in the CORS middleware.
- **Public-by-router-choice** → mandatory per-endpoint auth declaration.
- **Opaque route table** → `Endpoint`/`Router` are inspectable data.
- **Positional-with-default args** treated as query params (ambiguous with
  optional positional) → rejected at expansion; query params are keyword-only.

## Trim compilation

`test/trim_compile_tests.jl` compiles `test/servo_trim_safe.jl` with JuliaC
(`--trim=safe`, same harness as Figgy/JSON/StructUtils). The workload builds an
app at runtime and exercises endpoint declaration + validation, routing, the
type-erased handler path, statically-bound coercion, auth, rate limiting,
TextFormat + JSON serialization, Figgy config loading, and a real server
started with `run!`.

The harness *attributes* verifier findings: **Servo-attributable findings must
be zero on every supported Julia**, while findings matching known upstream gaps
(`_TRIM_UPSTREAM_PATTERNS`) are tolerated, and the harness automatically resumes
full compile-and-run verification on the first Julia where upstream is clean.
Current upstream status (2026-07):

- **ScopedValues** forwards to Base.ScopedValues on current Julia, whose scope
  storage (a HAMT keyed by an abstract type) is not yet trim-verifiable.
- **Typed `JSON.parse` materialization** is a known JSON.jl gap (see JSON's own
  trim entrypoints test); the workload covers `JSON.json` writing and verifies
  Servo's body-binding path via `TextFormat`.

Trim-shaped code choices: the type-erased `HandlerFn` mechanism (see above),
generated static binders, `target::Any` and the `Binder{F}` wrapper (uncalled
`Function`-typed args de-specialize and force dynamic `apply_type`), explicit
lock/unlock instead of closure-capturing `lock() do` in `matchroute`, typed
rate-limiter keys, concrete `HandlerCall` fields (no unions across the erased
boundary), and one-concrete-source-per-call Figgy loading.

## Deliberately deferred

Managed cleanup hooks (DB pools etc.), background/scheduled task registry,
metrics/observability, transport-neutral streaming responses (raw HTTP handlers
can stream today), config schemas/validation,
provider-specific auth schemes, authorization policies, request-id propagation.
