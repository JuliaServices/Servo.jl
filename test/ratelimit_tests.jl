@testset "Rate-limit refill and cleanup" begin
    at(rl, key, now) = lock(rl.lock) do
        Servo._allow!(rl, key, Float64(now))
    end
    key = ("endpoint", "client")
    for bad in (-1.0, Inf, -Inf, NaN)
        @test_throws ArgumentError Servo.RateLimiter(; rps=bad)
        @test_throws ArgumentError Servo.RateLimiter(; burst=bad)
    end
    for capacity in (0.0, 0.5)
        rl = Servo.RateLimiter(; burst=capacity)
        @test !Servo.allow!(rl, key)
        @test isempty(rl.buckets)
    end

    rl = Servo.RateLimiter(; rps=2.0, burst=2.0)
    @test at(rl, key, 100)
    @test at(rl, key, 100)
    @test !at(rl, key, 100)
    @test !at(rl, key, 100.25)
    @test at(rl, key, 100.5)
    @test at(rl, ("endpoint", "other"), 100.5)
    @test at(rl, key, 1.0e12)
    @test rl.buckets[key].tokens == 1.0

    # Zero-refill buckets cannot expire: forgetting one would restore its burst.
    rl = Servo.RateLimiter(; rps=0.0, burst=2.0)
    for i in 1:8193
        rl.buckets[("endpoint", string(i))] = Servo.TokenBucket(0.0, 100.0)
    end
    @test !at(rl, ("endpoint", "1"), 1.0e12)
    @test length(rl.buckets) == 8193

    # Cleanup may retain expired entries until the next interval, but must not
    # reset active clients' balances when removing their idle neighbors.
    rl = Servo.RateLimiter(; rps=2.0, burst=4.0)
    for i in 1:8193
        rl.buckets[("endpoint", string(i))] = Servo.TokenBucket(4.0, 100.0)
    end
    key = ("endpoint", "1")
    @test at(rl, key, 100)
    @test length(rl.buckets) == 8193
    rl.buckets[("endpoint", "2")].last = 50.0
    for _ in 1:4
        @test at(rl, key, 101.9)
    end
    @test !at(rl, key, 101.9)
    @test length(rl.buckets) == 8193
    @test !at(rl, key, 102)
    @test length(rl.buckets) == 1
    @test rl.buckets[key].tokens ≈ 0.2
    @test at(rl, key, 104)
    @test rl.buckets[key].tokens == 3.0

    # All tasks compete for one initial burst; elapsed test time adds no tokens.
    rl = Servo.RateLimiter(; rps=0.0, burst=64.0)
    start = Base.Event()
    tasks = Task[]
    for _ in 1:256
        push!(tasks, Threads.@spawn begin
            wait(start)
            Servo.allow!(rl, key)
        end)
    end
    notify(start)
    @test count(identity, fetch.(tasks)) == 64
    @test !Servo.allow!(rl, key)

    # Validation and weighted cost support
    @test_throws ArgumentError Servo.RateLimiter(; max_keys=-1)
    rl = Servo.RateLimiter(; rps=1.0, burst=5.0)
    for bad_cost in (-1.0, Inf, -Inf, NaN)
        @test_throws ArgumentError Servo.allow!(rl, key, bad_cost)
    end
    # Request exceeding burst fails without creating a bucket
    @test !Servo.allow!(rl, ("endpoint", "too-expensive"), 6.0)
    @test !haskey(rl.buckets, ("endpoint", "too-expensive"))
    @test lock(rl.lock) do
        Servo._allow!(rl, ("endpoint", "weighted"), 100.0, 2.5)
    end
    @test lock(rl.lock) do
        Servo._allow!(rl, ("endpoint", "weighted"), 100.0, 2.5)
    end
    @test !lock(rl.lock) do
        Servo._allow!(rl, ("endpoint", "weighted"), 100.0, 0.5)
    end

    # Hard key cap bounds memory under high-cardinality floods
    bounded = Servo.RateLimiter(; rps=1.0, burst=2.0, max_keys=3)
    @test lock(bounded.lock) do
        Servo._allow!(bounded, ("ep", "a"), 10.75) &&
        Servo._allow!(bounded, ("ep", "b"), 11.0) &&
        Servo._allow!(bounded, ("ep", "c"), 12.0)
    end
    @test length(bounded.buckets) == 3
    # All keys are still active. The oldest key is evicted at capacity.
    @test lock(bounded.lock) do
        Servo._allow!(bounded, ("ep", "d"), 12.5)
    end
    @test length(bounded.buckets) == 3
    @test !haskey(bounded.buckets, ("ep", "a"))
    @test haskey(bounded.buckets, ("ep", "b"))
    @test haskey(bounded.buckets, ("ep", "c"))
    @test haskey(bounded.buckets, ("ep", "d"))
    # Idle sweep happens before oldest eviction when buckets have refilled
    @test lock(bounded.lock) do
        Servo._allow!(bounded, ("ep", "e"), 20.0)
    end
    @test length(bounded.buckets) == 1
    @test haskey(bounded.buckets, ("ep", "e"))

    # Updates at the same timestamp must still preserve access order.
    limited = Servo.RateLimiter(; rps=0, burst=2, max_keys=2)
    a, b, c = ("ep", "a"), ("ep", "b"), ("ep", "c")
    @test at(limited, a, 0) && at(limited, b, 0) && at(limited, a, 0)
    @test Servo.allow!(limited, c, 0)
    @test !haskey(limited.buckets, c)
    @test at(limited, c, 0)
    @test !haskey(limited.buckets, b)
    @test !at(limited, a, 0)
    @test at(limited, b, 0)
    @test !haskey(limited.buckets, c)

    single = Servo.RateLimiter(; max_keys=1, rps=0, burst=1)
    @test all(k -> Servo.allow!(single, ("ep", string(k))), 1:10_000)
    @test length(single.buckets) == 1
    @test !Servo.allow!(single, ("ep", "10000"))
end

@testset "IPv6 clients share one bucket per /64" begin
    key = Servo.ratelimitkey
    @test key("203.0.113.9") == "203.0.113.9"
    @test key("") == ""
    @test key("2001:db8:1:2:aaaa::1") == key("2001:db8:1:2:bbbb:cccc:dddd:eeee") == "2001:db8:1:2::/64"
    @test key("2001:db8:1:2::1") != key("2001:db8:1:3::1")
    @test key("::ffff:203.0.113.9") == "203.0.113.9"
    @test key("fe80::1%en0") == key("fe80::2")
    @test key("not:an:address") == "not:an:address"
    try
        Servo.PUBLIC_RATE_LIMITER[] = Servo.RateLimiter(; rps=0.0, burst=1.0)
        Servo.checkratelimit!("endpoint", "2001:db8::1")
        @test_throws Servo.HTTPError Servo.checkratelimit!("endpoint", "2001:db8::2")
        Servo.checkratelimit!("endpoint", "2001:db8:0:1::1")
    finally
        Servo.PUBLIC_RATE_LIMITER[] = nothing
    end
end
