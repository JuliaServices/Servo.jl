mutable struct TokenBucket
    tokens::Float64
    last::Float64
end

"""
    Servo.RateLimiter(; rps=5.0, burst=20.0, max_keys=0)

Per-key token-bucket rate limiter: each key accrues `rps` tokens per second up to
`burst`, and each request spends `cost` (default `1.0`). `Servo.run!` installs
one of these over all [`Public`](@ref) endpoints, keyed by (endpoint, client
address), configurable via the `public_ratelimit_rps` / `public_ratelimit_burst`
config keys. IPv6 clients are keyed by their /64 prefix (see
[`Servo.ratelimitkey`](@ref)).

Both `rps` and `burst` must be finite and nonnegative. A zero rate spends the
initial burst without refilling; a burst below `cost` rejects the request.
Refilling uses a monotonic clock. Above 8,192 keys, idle buckets are removed
lazily, at most once per full-refill interval. When `max_keys > 0`, the table is
hard-capped at `max_keys` entries: inserting a new key at capacity sweeps idle
buckets first and then evicts the least-recently-updated bucket(s) so memory
stays bounded even under high-cardinality floods.
"""
mutable struct RateLimiter
    const rps::Float64
    const burst::Float64
    const max_keys::Int
    const buckets::Dict{Tuple{String, String}, TokenBucket}
    const lock::ReentrantLock
    last_cleanup::Float64
end
function RateLimiter(rps::Real, burst::Real,
                     buckets::Dict{Tuple{String, String}, TokenBucket}, lock::ReentrantLock,
                     max_keys::Integer=0)
    rate, capacity, cap = Float64(rps), Float64(burst), Int(max_keys)
    isfinite(rate) && rate >= 0 || throw(ArgumentError("rps must be finite and nonnegative"))
    isfinite(capacity) && capacity >= 0 || throw(ArgumentError("burst must be finite and nonnegative"))
    cap >= 0 || throw(ArgumentError("max_keys must be nonnegative"))
    return RateLimiter(rate, capacity, cap, buckets, lock, -Inf)
end
RateLimiter(; rps::Real=5.0, burst::Real=20.0, max_keys::Integer=0) =
    RateLimiter(rps, burst, Dict{Tuple{String, String}, TokenBucket}(), ReentrantLock(), max_keys)

"""
    Servo.allow!(limiter, (name, client), cost=1.0) -> Bool

Spend `cost` tokens (default `1.0`) from the bucket for the `(name, client)`
string pair if available.
"""
function allow!(rl::RateLimiter, key::Tuple{String, String}, cost::Real=1.0)
    c = Float64(cost)
    isfinite(c) && c >= 0 || throw(ArgumentError("cost must be finite and nonnegative"))
    lock(rl.lock) do
        # Sample after acquiring the lock so timestamps follow request order.
        return _allow!(rl, key, Float64(time_ns()) * 1.0e-9, c)
    end
end

function _evict_oldest_bucket!(buckets::Dict{Tuple{String, String}, TokenBucket})
    found = false
    oldest_key = ("", "")
    oldest_last = Inf
    for (k, b) in buckets
        if !found || b.last < oldest_last
            found = true
            oldest_key = k
            oldest_last = b.last
        end
    end
    found && delete!(buckets, oldest_key)
    return nothing
end

function _sweep_idle_buckets!(rl::RateLimiter, now::Float64, interval::Float64)
    filter!(kv -> now - kv.second.last < interval, rl.buckets)
    rl.last_cleanup = now
    return nothing
end

# Caller holds rl.lock; now is monotonic seconds.
function _allow!(rl::RateLimiter, key::Tuple{String, String}, now::Float64, cost::Float64=1.0)
    rl.burst < cost && return false
    if length(rl.buckets) > 8192 && rl.rps > 0.0
        interval = rl.burst / rl.rps
        if now - rl.last_cleanup >= interval
            # ponytail: periodic O(n) cleanup; use an expiry index if bounded
            # single-request cleanup latency becomes necessary.
            _sweep_idle_buckets!(rl, now, interval)
        end
    end
    b = get(rl.buckets, key, nothing)
    if b === nothing
        if rl.max_keys > 0 && length(rl.buckets) >= rl.max_keys
            if rl.rps > 0.0
                _sweep_idle_buckets!(rl, now, rl.burst / rl.rps)
            end
            while length(rl.buckets) >= rl.max_keys
                _evict_oldest_bucket!(rl.buckets)
            end
        end
        b = TokenBucket(rl.burst, now)
        rl.buckets[key] = b
    else
        b.tokens = min(rl.burst, b.tokens + (now - b.last) * rl.rps)
        b.last = now
    end
    b.tokens >= cost || return false
    b.tokens -= cost
    return true
end

# set by `run!`; nothing disables public rate limiting (e.g. bare `serve!` in tests)
const PUBLIC_RATE_LIMITER = Ref{Union{RateLimiter, Nothing}}(nothing)

"""
    Servo.ratelimitkey(client::String) -> String

The public rate limiter's key for a client address. An IPv6 client usually
holds a whole /64 and can send from any address in it, so IPv6 addresses are
keyed by their /64 prefix; IPv4-mapped IPv6 addresses count as their IPv4
address. Other values (IPv4 addresses, `""`) are used unchanged.
"""
function ratelimitkey(client::String)
    occursin(':', client) || return client
    ip = try
        parse(Sockets.IPv6, first(split(client, '%'; limit=2))) # drop a zone index
    catch
        return client
    end
    ip.host >> 32 == 0xffff && return string(Sockets.IPv4(UInt32(ip.host & 0xffffffff)))
    return string(Sockets.IPv6(ip.host & ~(UInt128(1) << 64 - 1)), "/64")
end

function checkratelimit!(name::String, client::String)
    rl = PUBLIC_RATE_LIMITER[]
    rl === nothing && return
    allow!(rl, (name, ratelimitkey(client))) && return
    # ponytail: time to refill one whole token, an upper bound on the wait;
    # capped at a day so a tiny rate can't overflow Int
    headers = rl.rps > 0 ? ["Retry-After" => string(ceil(Int, min(1 / rl.rps, 86400.0)))] : Pair{String, String}[]
    throw(HTTPError(429, "rate limit exceeded"; headers))
end
