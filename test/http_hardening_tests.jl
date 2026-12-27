@testset "HEAD Content-Length, binary HTTPError, CORS Vary dedup, and HTTPResponse" begin
    r = Servo.Router()
    Servo.register!(r, "GET", "/empty-cl-field", function (req::HTTP.Request)
        HTTP.Response(200, HTTP.EmptyBody(); headers=["Content-Type" => "video/mp4"], content_length=Int64(12345))
    end; auth=Servo.Public())
    Servo.register!(r, "GET", "/empty-cl-header", function (req::HTTP.Request)
        HTTP.Response(200, HTTP.EmptyBody(); headers=["Content-Type" => "application/octet-stream", "Content-Length" => "6789"])
    end; auth=Servo.Public())
    Servo.register!(r, "GET", "/servo-empty-cl", function (req::HTTP.Request)
        Servo.Response(200, UInt8[]; headers=["Content-Length" => "4321"])
    end; auth=Servo.Public())
    Servo.register!(r, "GET", "/binary-error", function (req::HTTP.Request)
        throw(Servo.HTTPError(400; headers=["Content-Type" => "application/octet-stream"], body=UInt8[0xde, 0xad, 0xbe, 0xef]))
    end; auth=Servo.Public())

    handler = Servo.httphandler(r)

    # Empty-body HEAD responses keep their declared Content-Length.
    r1 = handler(HTTP.Request("HEAD", "/empty-cl-field"))
    @test r1 isa Servo.HTTPResponse
    @test r1.status == 200
    @test r1.content_length == 12345
    @test HTTP.header(r1, "Content-Length") == "12345"

    r2 = handler(HTTP.Request("HEAD", "/empty-cl-header"))
    @test r2 isa Servo.HTTPResponse
    @test r2.status == 200
    @test r2.content_length == 6789

    r3 = handler(HTTP.Request("HEAD", "/servo-empty-cl"))
    @test r3 isa Servo.HTTPResponse
    @test r3.status == 200
    @test r3.content_length == 4321

    # On GET with an empty body, content_length stays 0 so HTTP framing matches the body.
    g2 = handler(HTTP.Request("GET", "/empty-cl-header"))
    @test g2.content_length == 0

    missing = Servo.httphandler(r; onerror=(_, _, _) ->
        Servo.Response(404; headers=["Content-Length" => "23"]))
    @test missing(HTTP.Request("HEAD", "/not-found")).content_length == 23
    @test missing(HTTP.Request("GET", "/not-found")).content_length == 0
    @test handler(HTTP.Request("HEAD", "/binary-error")).content_length == 4

    # Binary HTTPError body passes through verbatim.
    err_resp = handler(HTTP.Request("GET", "/binary-error"))
    @test err_resp isa Servo.HTTPResponse
    @test err_resp.status == 400
    @test HTTP.header(err_resp, "Content-Type") == "application/octet-stream"
    @test Vector{UInt8}(err_resp.body) == UInt8[0xde, 0xad, 0xbe, 0xef]

    # Over a real server, HEAD preserves the exact wire Content-Length with no body.
    server = Servo.serve!(r; host="127.0.0.1", port=0)
    try
        base = "http://127.0.0.1:$(Servo.port(server))"
        for (path, expected_cl) in (
            ("/empty-cl-field", "12345"),
            ("/empty-cl-header", "6789"),
            ("/servo-empty-cl", "4321"),
        )
            resp = HTTP.request("HEAD", base * path)
            @test resp.status == 200
            @test isempty(resp.body)
            @test HTTP.header(resp, "Content-Length") == expected_cl
        end
    finally
        close(server)
    end

    # CORSHandler deduplicates Vary: Origin case-insensitively and respects Vary: *.
    origin_hdr = ["Origin" => "https://app.example.com"]
    for (existing_vary, expected_vary) in (
        ("", "Origin"),
        ("Origin", "Origin"),
        ("Accept-Language, ORIGIN", "Accept-Language, ORIGIN"),
        ("origin", "origin"),
        ("Accept-Encoding, Origin", "Accept-Encoding, Origin"),
        ("Accept-Encoding, origin", "Accept-Encoding, origin"),
        ("*", "*"),
        ("Accept-Encoding", "Accept-Encoding, Origin"),
    )
        cors = Servo.cors_middleware(
            req -> HTTP.Response(200, ["Vary" => existing_vary], "ok"),
            ["https://app.example.com"],
        )
        resp = cors(HTTP.Request("GET", "/", origin_hdr))
        @test resp isa Servo.HTTPResponse
        @test HTTP.header(resp, "Vary") == expected_vary
    end

    # Multiple Vary headers where one already has Origin stay deduplicated.
    multi_vary = Servo.cors_middleware(
        req -> HTTP.Response(200, ["Vary" => "Accept-Encoding", "Vary" => "Origin"], "ok"),
        ["https://app.example.com"],
    )
    resp = multi_vary(HTTP.Request("GET", "/", origin_hdr))
    tokens = [strip(tok) for v in HTTP.headers(resp, "Vary") for tok in split(v, ',')]
    @test count(t -> lowercase(t) == "origin", tokens) == 1
    @test "Accept-Encoding" in tokens

    # Non-contiguous Vary fields may include other cache dimensions.
    headers = ["Vary" => "Accept-Encoding", "X-Test" => "1", "Vary" => "Accept-Language"]
    cors = Servo.cors_middleware(req -> HTTP.Response(200, headers, "ok"), ["https://app.example.com"])
    denied = cors(HTTP.Request("GET", "/", ["Origin" => "https://other.example.com"]))
    @test HTTP.header(denied, "Vary") == "Accept-Encoding, Accept-Language, Origin"
    @test !HTTP.hasheader(denied, "Access-Control-Allow-Origin")
end
