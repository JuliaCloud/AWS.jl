struct Route
    method::String
    path::String
    handler
end

function register!(router::HTTP.Router, route::Route)
    return HTTP.register!(router, route.method, route.path, route.handler)
end

function Router(routes)
    router = HTTP.Router()
    for route in routes
        register!(router, route)
    end
    return router
end

function token_handler(token)
    handler = function (req::HTTP.Request)
        ttl_secs = HTTP.header(req, "X-aws-ec2-metadata-token-ttl-seconds", nothing)
        if !isnothing(ttl_secs)
            HTTP.Response(200, token)
        else
            HTTP.Response(400)  # Behavior when required header is missing
        end
    end
    return handler
end

function token_route(token)
    return Route("PUT", "/latest/api/token", token_handler(token))
end

function secure_route(route::Route, token)
    wrapper = function (req::HTTP.Request)
        if HTTP.header(req, "X-aws-ec2-metadata-token", nothing) == token
            route.handler(req)
        else
            HTTP.Response(401)  # Behavior when IMDSv2 is required
        end
    end

    return Route(route.method, route.path, wrapper)
end

function response_route(method, path, response::HTTP.Response)
    handler = function (req::HTTP.Request)
        return HTTP.Response(response.status, response.headers; body=response.body, request=req)
    end
    return Route(method, path, handler)
end

# A read timeout (e.g. an IMDSv2 hop-limit rejection) surfaces differently across
# HTTP.jl versions: 1.x wraps the underlying `IOError` in a `RequestError`, whereas
# 2.x (with `retry=false`) lets the `IOError` propagate directly. Reference the
# constant the implementation compares against so the two cannot drift apart.
const _ETIMEDOUT = IMDS._ETIMEDOUT_IOERROR
@static if !AWS._HTTP_V2  # HTTP.jl 1.x
    function _ttl_expired_exception()
        return HTTP.RequestError(
            HTTP.Request("PUT", "/latest/api/token", [], HTTP.nobody), _ETIMEDOUT
        )
    end
else  # HTTP.jl 2.x
    _ttl_expired_exception() = _ETIMEDOUT
end

# Use Mocking to re-route requests to 169.254.169.254 without having to actually start an
# HTTP.jl server. Should result in faster running tests.
function _imds_patch(
    router::HTTP.Router=HTTP.Router();
    listening=true,
    enabled=true,
    num_requests::Threads.Atomic{Int}=Threads.Atomic{Int}(),
)
    num_requests[] = 0

    patch = @patch function HTTP.request(
        method, url, headers=[], body=HTTP.nobody; status_exception=true, kwargs...
    )
        uri = HTTP.URI(url)
        if uri.host != "169.254.169.254"
            error("Internal error: Unexpected HTTP call to non-IMDS service: $url")
        end

        req = HTTP.Request(method, uri.path, headers, body)
        num_requests[] += 1

        resp = if listening && enabled
            router(req)
        elseif listening && !enabled
            HTTP.Response(403)
        else
            throw(HTTP.ConnectError(string(uri), _ETIMEDOUT))
        end

        # Replicate how `HTTP.request` reports non-2xx statuses. IMDS always calls with
        # `retry=false` and performs its own single 401-refresh retry, so the mock
        # performs exactly one attempt per call — just like the real client.
        if status_exception && resp.status >= 300
            throw(AWS._statuserror(resp.status, req.method, req.target, resp))
        end
        return resp
    end
end

@testset "IMDS" begin
    @testset "is_connection_exception / is_ttl_expired_exception" begin
        url = "http://169.254.169.254/latest/api/token"
        e = HTTP.ConnectError(url, _ETIMEDOUT)
        @test IMDS.is_connection_exception(e)
        @test !IMDS.is_ttl_expired_exception(e)

        e = _ttl_expired_exception()
        @test !IMDS.is_connection_exception(e)
        @test IMDS.is_ttl_expired_exception(e)

        e = ErrorException("non-connection error")
        @test !IMDS.is_connection_exception(e)
        @test !IMDS.is_ttl_expired_exception(e)

        # On HTTP.jl 2.x timeouts carry the phase in `operation`: connect-phase timeouts
        # mean the endpoint is unreachable, while read-phase timeouts indicate a
        # hop-limit (TTL) rejection. The two classifications must stay disjoint.
        @static if AWS._HTTP_V2
            e = HTTP.TimeoutError("connect", 0, 0)
            @test IMDS.is_connection_exception(e)
            @test !IMDS.is_ttl_expired_exception(e)

            e = HTTP.TimeoutError("response_header", 0, 0)
            @test !IMDS.is_connection_exception(e)
            @test IMDS.is_ttl_expired_exception(e)
        else
            # The `readtimeout` set by `IMDS._http_request` raises a bare `TimeoutError`
            e = HTTP.TimeoutError(1)
            @test !IMDS.is_connection_exception(e)
            @test IMDS.is_ttl_expired_exception(e)
        end
    end

    @testset "refresh_token!" begin
        # Running outside of an EC2 instance
        apply(_imds_patch(; listening=false)) do
            session = IMDS.Session()
            @test isempty(session.token)
            @test session.duration == IMDS.DEFAULT_DURATION
            @test IMDS.token_expired(session)

            @test_throws IMDSUnavailable IMDS.refresh_token!(session)
        end

        # Running on an EC2 instance where IMDS is disabled
        apply(_imds_patch(; enabled=false)) do
            session = IMDS.Session()
            @test_throws IMDSUnavailable IMDS.refresh_token!(session)
        end

        # IMDS is non-functional
        router = Router([response_route("PUT", "/latest/api/token", HTTP.Response(500))])
        apply(_imds_patch(router)) do
            session = IMDS.Session()
            @test_throws HTTP.StatusError IMDS.refresh_token!(session)
        end

        # IMDSv1 is available
        router = Router([response_route("PUT", "/latest/api/token", HTTP.Response(404))])
        apply(_imds_patch(router)) do
            session = IMDS.Session()
            @test IMDS.refresh_token!(session) === session
            @test isempty(session.token)
            @test session.duration == 0
            @test session.expiration == typemax(Int64)
        end

        # IMDSv2 is available
        token = "foo"
        router = Router([token_route(token)])
        apply(_imds_patch(router)) do
            session = IMDS.Session(; duration=60)
            t = floor(Int64, time())
            @test IMDS.refresh_token!(session) === session
            @test session.token == token
            @test session.duration == 60
            @test 0 <= session.expiration - (t + session.duration) <= 5
        end

        # Ensure that the session token is reset on a refresh. This is a theoretical corner
        # case that has not been observed in the wild.
        @testset "invalidate session token" begin
            # IMDSv2 hop limit is too low such that the TTL has expired
            connection_timeout = function (req::HTTP.Request)
                throw(_ttl_expired_exception())
            end
            router = Router([Route("PUT", "/latest/api/token", connection_timeout)])
            apply(_imds_patch(router)) do
                # Set some initial values so we can tell what gets modified
                session = IMDS.Session("bar", -1, -1)
                msg_regex = r"IMDSv2 token request rejected due to reaching hop limit"
                @test_logs (:warn, msg_regex) begin
                    @test IMDS.refresh_token!(session) === session
                end
                @test isempty(session.token)
                @test session.duration == 0
                @test session.expiration == typemax(Int64)
            end

            # IMDSv1 is available
            router = Router([
                response_route("PUT", "/latest/api/token", HTTP.Response(404))
            ])
            apply(_imds_patch(router)) do
                # Set some initial values so we can tell what gets modified
                session = IMDS.Session("bar", -1, -1)
                @test IMDS.refresh_token!(session) === session
                @test isempty(session.token)
                @test session.duration == 0
                @test session.expiration == typemax(Int64)
            end
        end
    end

    # When the IMDS hop limit is too low for a container the connection is established and
    # the token request is acknowledged, but the response never arrives. Ensure the read
    # timeout set by `IMDS._http_request` triggers the IMDSv1 fallback instead of hanging.
    @testset "refresh_token! with dropped response" begin
        # The server never accepts the connection. The kernel still completes the TCP
        # handshake (via the listen backlog) and acknowledges the request, so the client
        # waits for a response which never arrives.
        server = listen(IPv4("127.0.0.1"), 0)
        port = getsockname(server)[2]

        patch = @patch function HTTP.request(method, url, args...; kwargs...)
            uri = HTTP.URI(url)
            @assert uri.host == IMDS.IPv4_ADDRESS
            local_uri = HTTP.URI(uri; host="127.0.0.1", port=port)
            return HTTP.request(method, local_uri, args...; kwargs...)
        end

        try
            apply(patch) do
                session = IMDS.Session()
                msg_regex = r"IMDSv2 token request rejected due to reaching hop limit"
                task = @async @test_logs (:warn, msg_regex) IMDS.refresh_token!(session)
                # Without a read timeout the request never returns. The guard is generous
                # as this is the first real `HTTP.request` in the test suite, and compiling
                # it can take tens of seconds (e.g. with `--code-coverage` on CI).
                status = timedwait(() -> istaskdone(task), 120)
                @test status === :ok
                if status === :ok
                    @test fetch(task) === session
                    @test isempty(session.token)
                    @test session.expiration == typemax(Int64)
                end
            end
        finally
            close(server)
        end
    end

    @testset "request" begin
        instance_id = "123"
        path = "/latest/meta-data/instance-id"
        num_requests = Threads.Atomic{Int}()

        # Running outside of an EC2 instance
        apply(_imds_patch(; listening=false, num_requests)) do
            session = IMDS.Session()
            @test_throws IMDSUnavailable IMDS.request(session, "GET", path)
            @test num_requests[] == 1
        end

        # Running on an EC2 instance where IMDS is disabled
        apply(_imds_patch(; enabled=false, num_requests)) do
            session = IMDS.Session()
            @test_throws IMDSUnavailable IMDS.request(session, "GET", path)
            @test num_requests[] == 1
        end

        # Requested metadata is missing
        router = Router([response_route("GET", path, HTTP.Response(500))])
        apply(_imds_patch(router; num_requests)) do
            session = IMDS.Session()
            @test_throws HTTP.StatusError IMDS.request(session, "GET", path)
            @test num_requests[] == 2
        end

        # Requested metadata available via IMDSv1
        router = Router([response_route("GET", path, HTTP.Response(instance_id))])
        apply(_imds_patch(router; num_requests)) do
            session = IMDS.Session()
            r = IMDS.request(session, "GET", path)
            @test num_requests[] == 2
            @test r isa HTTP.Response
            @test r.status == 200
            @test String(r.body) == instance_id
            @test isempty(session.token)
        end

        # Requested metadata available via IMDSv2
        token = "token"
        router = Router([
            token_route(token),
            secure_route(response_route("GET", path, HTTP.Response(instance_id)), token),
        ])
        apply(_imds_patch(router; num_requests)) do
            session = IMDS.Session()
            r = IMDS.request(session, "GET", path)
            @test num_requests[] == 2
            @test r isa HTTP.Response
            @test r.status == 200
            @test String(r.body) == instance_id
            @test session.token == token
        end

        # Invalid token used with IMDSv2
        router = Router([
            token_route("good"),
            secure_route(response_route("GET", path, HTTP.Response(instance_id)), "bad"),
        ])
        apply(_imds_patch(router; num_requests)) do
            session = IMDS.Session()
            r = IMDS.request(session, "GET", path; status_exception=false)
            @test num_requests[] == 2
            @test r isa HTTP.Response
            @test r.status == 401
        end

        # The session uses IMDSv1 indefinitely but IMDSv2 is required. This happens when a
        # transient failure of the token request (e.g. a read timeout in a busy process) was
        # mistaken for a hop-limit rejection, or when the instance switched from IMDSv2
        # being optional to required. The 401 triggers a new token request.
        token = "token"
        router = Router([
            token_route(token),
            secure_route(response_route("GET", path, HTTP.Response(instance_id)), token),
        ])
        apply(_imds_patch(router; num_requests)) do
            # Emulate a pre-existing session where IMDSv2 was not available.
            session = IMDS.Session("", 60, typemax(Int64))

            # Request attempts to use IMDSv1, gets a 401, then retries with a new token
            r = IMDS.request(session, "GET", path; status_exception=false)
            @test num_requests[] == 3
            @test r isa HTTP.Response
            @test r.status == 200
            @test String(r.body) == instance_id
            @test session.token == token
        end

        # As above, but the new token request is rejected by the hop limit as well. The
        # request is not retried without a token.
        connection_timeout = function (req::HTTP.Request)
            throw(_ttl_expired_exception())
        end
        router = Router([
            Route("PUT", "/latest/api/token", connection_timeout),
            secure_route(response_route("GET", path, HTTP.Response(instance_id)), token),
        ])
        apply(_imds_patch(router; num_requests)) do
            session = IMDS.Session("", 60, typemax(Int64))
            msg_regex = r"IMDSv2 token request rejected due to reaching hop limit"
            r = @test_logs (:warn, msg_regex) begin
                IMDS.request(session, "GET", path; status_exception=false)
            end
            @test num_requests[] == 2
            @test r isa HTTP.Response
            @test r.status == 401
            @test isempty(session.token)

            session = IMDS.Session("", 60, typemax(Int64))
            @test_logs (:warn, msg_regex) begin
                @test_throws HTTP.StatusError IMDS.request(session, "GET", path)
            end
        end

        # When running in a container running on an EC2 instance and the hop limit is 1 the
        # IMDSv2 token retrieval will fail so we should fall back to using IMDSv1.
        # https://github.com/JuliaCloud/AWS.jl/issues/654
        # https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/instancedata-data-retrieval.html#imds-considerations
        connection_timeout = function (req::HTTP.Request)
            throw(_ttl_expired_exception())
        end
        router = Router([
            Route("PUT", "/latest/api/token", connection_timeout),
            response_route("GET", path, HTTP.Response(instance_id)),
        ])
        apply(_imds_patch(router; num_requests)) do
            session = IMDS.Session()
            msg_regex = r"IMDSv2 token request rejected due to reaching hop limit"
            r = @test_logs (:warn, msg_regex) begin
                IMDS.request(session, "GET", path; status_exception=false)
            end
            @test num_requests[] == 2
            @test r isa HTTP.Response
            @test r.status == 200
            @test String(r.body) == instance_id
            @test isempty(session.token)
        end

        # IMDSv2 token is has expired but the local `expiration` states the token is still
        # valid. Could happen on an EC2 instance where the clock drift exceeds the value
        # used in `token_expired`.
        router = Router([
            token_route("new"),
            secure_route(response_route("GET", path, HTTP.Response(instance_id)), "new"),
        ])
        apply(_imds_patch(router; num_requests)) do
            # Simulate a token which doesn't appear to be expired but is
            t = floor(Int64, time())
            duration = IMDS.DEFAULT_DURATION
            session = IMDS.Session("old", duration, t + duration)

            r = IMDS.request(session, "GET", path; status_exception=false)
            @test num_requests[] == 3
            @test r isa HTTP.Response
            @test r.status == 200
            @test String(r.body) == instance_id
            @test session.token == "new"
        end

        # Validate that we only refresh the token once during a call to `IMDS.request`
        dynamic_token_route = function ()
            num_calls = Threads.Atomic{Int}(0)
            handler = function (req::HTTP.Request)
                num_calls[] += 1
                token = if num_calls[] == 1
                    "old"
                elseif num_calls[] == 2
                    "new"
                else
                    "too many calls"
                end
                return token_handler(token)(req)
            end
            return Route("PUT", "/latest/api/token", handler)
        end
        router = Router([
            dynamic_token_route(),
            secure_route(response_route("GET", path, HTTP.Response(instance_id)), "valid"),
        ])
        apply(_imds_patch(router; num_requests)) do
            t = floor(Int64, time())
            duration = IMDS.DEFAULT_DURATION
            session = IMDS.Session()

            # Fetch a token and attempt to fetch the metadata. The fetched token is invalid
            # so the request fails with "401 Unauthorized" but we do not refresh the token
            # as we've already refreshed the token during this call.
            r = IMDS.request(session, "GET", path; status_exception=false)
            @test num_requests[] == 2
            @test r isa HTTP.Response
            @test r.status == 401
            @test session.token == "old"

            # Use existing token to fetch metadata which fails with "401 Unauthorized".
            # Since we haven't fetched a token during this call we retry the request with
            # a new token once.
            r = IMDS.request(session, "GET", path; status_exception=false)
            @test num_requests[] == 5
            @test r isa HTTP.Response
            @test r.status == 401
            @test session.token == "new"
        end
    end

    @testset "get" begin
        instance_id = "123"
        path = "/latest/meta-data/instance-id"

        # Running outside of an EC2 instancee
        apply(_imds_patch(; listening=false)) do
            session = IMDS.Session()
            @test IMDS.get(session, path) === nothing
        end

        # Requested metadata available via IMDSv1
        router = Router([response_route("GET", path, HTTP.Response(instance_id))])
        apply(_imds_patch(router)) do
            session = IMDS.Session()
            @test IMDS.get(session, path) == instance_id
        end

        # When using GitHub Action CI a non-IMDS service uses the same local-link address
        # and returns HTTP 404.
        # https://github.com/JuliaCloud/AWS.jl/issues/652
        iam_path = "/latest/meta-data/iam/info"
        router = Router([
            response_route("PUT", "/**", HTTP.Response(404)),
            response_route("GET", "/**", HTTP.Response(404)),
        ])
        apply(_imds_patch(router)) do
            session = IMDS.Session()
            response = IMDS.request(session, "GET", iam_path; status_exception=false)
            @test response.status == 404
            @test IMDS.get(session, iam_path) === nothing
        end
    end

    @testset "region" begin
        region = "ap-atlantis-1"  # Made up region
        path = "/latest/meta-data/placement/region"

        # Running outside of an EC2 instance
        apply(_imds_patch(; listening=false)) do
            session = IMDS.Session()
            @test IMDS.region(session) === nothing
        end

        # Running on a webserver which doesn't understand our requests and returns HTTP 404.
        # This exact scenario occurs in GHA CI and can be reproduced locally with the
        # `aws-vault exec --ec2-server` which provides a very limited implementation of
        # IMDSv1.
        router = Router([
            response_route("PUT", "/**", HTTP.Response(404)),
            response_route("GET", "/**", HTTP.Response(404)),
        ])
        apply(_imds_patch(router)) do
            session = IMDS.Session()
            response = IMDS.request(session, "GET", path; status_exception=false)
            @test response.status == 404
            @test IMDS.region(session) === nothing
        end

        # Requested metadata available via IMDSv1
        router = Router([response_route("GET", path, HTTP.Response(region))])
        apply(_imds_patch(router)) do
            session = IMDS.Session()
            @test IMDS.region(session) == region
        end
    end
end
