# Only bounded limiters maintain an access order. A circular list with a
# sentinel lets a new client at capacity evict the oldest in constant time.
mutable struct _BucketLink
    key::Tuple{String, String}
    prev::_BucketLink
    next::_BucketLink
    function _BucketLink(key)
        link = new(key)
        link.prev = link.next = link
        return link
    end
end

function _unlink!(link::_BucketLink)
    link.prev.next = link.next
    link.next.prev = link.prev
    return nothing
end

mutable struct TokenBucket
    tokens::Float64
    last::Float64
    const link::Union{_BucketLink, Nothing}
end
TokenBucket(tokens, last) = TokenBucket(tokens, last, nothing)

"""
    Servo.RateLimiter(; rps=5.0, burst=20.0, max_keys=0)

Per-key token-bucket rate limiter: each key accrues `rps` tokens per second up to
`burst`, and each request spends `cost` (default `1.0`). `Servo.run!` installs
one of these over all [`Public`](@ref) endpoints, keyed by (endpoint, client
address), configurable via the `public_ratelimit_rps`, `public_ratelimit_burst`
and `public_ratelimit_max_keys` config keys. IPv6 clients are keyed by their /64 prefix (see
[`Servo.ratelimitkey`](@ref)).

The rate and burst must be finite and nonnegative. A zero rate spends the initial burst
without refilling. Refilling uses a monotonic clock. By default, a table above
8,192 keys periodically drops fully refilled idle buckets and retains active ones.

With `max_keys > 0`, an incoming key at capacity evicts the least recently used
key, even if it has tokens to refill. An evicted client starts with a fresh burst
on its next request. This bounds memory at the expense of per-client history.
"""
mutable struct RateLimiter
    const rps::Float64
    const burst::Float64
    const max_keys::Int
    const order::_BucketLink
    const buckets::Dict{Tuple{String, String}, TokenBucket}
    const lock::ReentrantLock
    last_cleanup::Float64
end
function RateLimiter(rps::Real, burst::Real,
                     buckets::Dict{Tuple{String, String}, TokenBucket}, lock::ReentrantLock;
                     max_keys::Integer=0)
    rate, capacity, cap = Float64(rps), Float64(burst), Int(max_keys)
    isfinite(rate) && rate >= 0 || throw(ArgumentError("rps must be finite and nonnegative"))
    isfinite(capacity) && capacity >= 0 || throw(ArgumentError("burst must be finite and nonnegative"))
    cap >= 0 || throw(ArgumentError("max_keys must be nonnegative"))
    cap > 0 && !isempty(buckets) && throw(ArgumentError("a bounded limiter requires an empty table"))
    return RateLimiter(rate, capacity, cap, _BucketLink(("", "")), buckets, lock, -Inf)
end
RateLimiter(; rps::Real=5.0, burst::Real=20.0, max_keys::Integer=0) =
    RateLimiter(rps, burst, Dict{Tuple{String, String}, TokenBucket}(), ReentrantLock(); max_keys)

"""
    Servo.allow!(limiter, (name, client), cost=1.0) -> Bool

Spend `cost` tokens (default `1.0`) from the bucket for the `(name, client)`
string pair if available. A cost must be finite and nonnegative. Zero always
succeeds without touching a bucket. A cost above the burst always fails.
"""
function allow!(rl::RateLimiter, key::Tuple{String, String}, cost::Real=1.0)
    c = Float64(cost)
    isfinite(c) && c >= 0 || throw(ArgumentError("cost must be finite and nonnegative"))
    lock(rl.lock) do
        # Sample after acquiring the lock so timestamps follow request order.
        return _allow!(rl, key, Float64(time_ns()) * 1.0e-9, c)
    end
end

function _bounded_bucket!(rl::RateLimiter, key, now)
    order = rl.order
    bucket = get(rl.buckets, key, nothing)
    if bucket === nothing
        # Fully refilled keys form a prefix of the access order. Each link
        # removed here was inserted once, including when many expire at once.
        while order.next !== order
            oldest = order.next
            if length(rl.buckets) < rl.max_keys
                rl.rps > 0 && now - rl.buckets[oldest.key].last >= rl.burst / rl.rps || break
            end
            _unlink!(oldest)
            delete!(rl.buckets, oldest.key)
        end
        link = _BucketLink(key)
        bucket = TokenBucket(rl.burst, now, link)
        rl.buckets[key] = bucket
    else
        link = bucket.link::_BucketLink
        _unlink!(link)
    end
    link.prev = order.prev
    link.next = order
    order.prev.next = link
    order.prev = link
    return bucket
end

function _sweep_idle_buckets!(rl::RateLimiter, now::Float64, interval::Float64)
    filter!(kv -> now - kv.second.last < interval, rl.buckets)
    rl.last_cleanup = now
    return nothing
end

# Caller holds rl.lock; now is monotonic seconds.
function _allow!(rl::RateLimiter, key::Tuple{String, String}, now::Float64, cost::Float64=1.0)
    iszero(cost) && return true
    rl.burst < cost && return false
    if rl.max_keys == 0 && length(rl.buckets) > 8192 && rl.rps > 0.0
        interval = rl.burst / rl.rps
        if now - rl.last_cleanup >= interval
            # ponytail: periodic O(n) cleanup; use an expiry index if bounded
            # single-request cleanup latency becomes necessary.
            _sweep_idle_buckets!(rl, now, interval)
        end
    end
    b = if rl.max_keys > 0
        _bounded_bucket!(rl, key, now)
    else
        get!(() -> TokenBucket(rl.burst, now), rl.buckets, key)
    end
    b.tokens = min(rl.burst, b.tokens + (now - b.last) * rl.rps)
    b.last = now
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
