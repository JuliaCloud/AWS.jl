"""
    IMDS

Front-end for retrieving AWS instance metadata via the Instance Metadata Service (IMDS). For
details on available metadata see the official AWS documentation on:
["Instance metadata and user data"](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/ec2-instance-metadata.html).

The IMDS module supports instances using either IMDSv1 or IMDSv2 (preferring IMDSv2 for
security reasons).
"""
module IMDS

using ..AWSExceptions: IMDSUnavailable
using ..AWS: _HTTP_V2, _is_connection_failure, _statuserror

using HTTP: HTTP
using HTTP: ConnectError, StatusError
using Mocking
using URIs: URI

# Local-link address (https://en.wikipedia.org/wiki/Link-local_address)
const IPv4_ADDRESS = "169.254.169.254"
const DEFAULT_DURATION = 600  # 5 minutes, in seconds

mutable struct Session
    token::String
    duration::Int16
    expiration::Int64
end

const _SESSION = Ref{Session}()

function __init__()
    _SESSION[] = Session()
    return nothing
end

"""
    Session(; duration=$DEFAULT_DURATION)

An IMDS `Session` which retains the IMDSv2 token over multiple requests. When IMDSv2 is
unavailable the session switches to IMDSv1 mode and avoids future requests for IMDSv2
tokens.

# Keywords
- `duration` (optional): Requested session duration, in seconds, for the IMDSv2 token. Can
  be a minimum of one second and a maximum of six hours (21600).
"""
Session(; duration=DEFAULT_DURATION) = Session("", duration, 0)

token_expired(session::Session; drift=10) = time() - session.expiration - drift > 0

function refresh_token!(session::Session, duration::Integer=session.duration)
    t = floor(Int64, time())
    headers = ["X-aws-ec2-metadata-token-ttl-seconds" => string(duration)]

    # For IMDSv2, you must use `/latest/api/token` when retrieving the token instead of a
    # version specific path.
    # https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/instancedata-data-retrieval.html#imds-considerations
    uri = URI(; scheme="http", host=IPv4_ADDRESS, path="/latest/api/token")
    r = try
        _http_request("PUT", uri, headers; status_exception=false, retry=false)
    catch e
        # The IMDSv2 uses a default Time To Live (TTL) of 1 (also known as the hop limit) at
        # the IP layer to ensure token requests occur on the instance. When this occurs we
        # need to fall back to using IMDSv1. Users may wish to increase the hop limit to
        # allow for IMDSv2 use in container based environments:
        # https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/instancedata-data-retrieval.html#imds-considerations
        if is_ttl_expired_exception(e)
            @warn "IMDSv2 token request rejected due to reaching hop limit. Consider " *
                "increasing the hop limit to avoid delays upon initial use:\n" *
                "https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/" *
                "instancedata-data-retrieval.html#imds-considerations"

            session.token = ""
            session.duration = 0
            session.expiration = typemax(Int64)  # Use IMDSv1 indefinitely
            return session
        else
            rethrow()
        end
    end

    # Store the session token when we receive an HTTP 200. If we receive an HTTP 404 assume
    # that the server is only supports IMDSv1. Otherwise "rethrow" the `StatusError`.
    if r.status == 200
        session.token = String(r.body)
        session.duration = duration
        session.expiration = t + duration
    elseif r.status == 404
        session.token = ""
        session.duration = 0
        session.expiration = typemax(Int64)  # Use IMDSv1 indefinitely
    else
        # Could also populate the `StatusError` via `r.request.method` and
        # `r.request.target` however `r.request` may not be populated under test scenarios.
        throw(_statuserror(r.status, "PUT", uri.path, r))
    end

    return session
end

function request(
    session::Session, method::AbstractString, path::AbstractString; status_exception=true
)
    # Only allow the token to be refreshed once per call to `IMDS.request`.
    allow_refresh = true

    # Attempt to generate token for use with IMDSv2. If we're unable to generate a token
    # we'll fall back on using IMDSv1. We prefer using IMDSv2 as instances can be configured
    # to disable IMDSv1 access: https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/configuring-IMDS-new-instances.html#configure-IMDS-new-instances
    if token_expired(session)
        refresh_token!(session)
        allow_refresh = false
    end
    headers = HTTP.Headers()
    if !isempty(session.token)
        HTTP.setheader(headers, "X-aws-ec2-metadata-token" => session.token)
    end

    # Only using the IPv4 endpoint as the IPv6 endpoint has to be explicitly enabled and
    # does not disable IPv4 support.
    # https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/configuring-IMDS-new-instances.html#configure-IMDS-new-instances-ipv4-ipv6-endpoints
    uri = URI(; scheme="http", host=IPv4_ADDRESS, path)

    # Refresh the token and immediately retry if we encounter "HTTP 401 Unauthorized".
    # This retry loop must live here rather than being delegated to `HTTP.request` via
    # `retry_check`/`retry_delays`: HTTP.jl 2.x accepts those keywords for compatibility
    # but ignores them. We pass `retry=false` so both HTTP.jl majors perform exactly one
    # attempt per call.
    #
    # > When token usage is set to `required` (IMDSv2), requests without a valid token or
    # > with an expired token receive a `401 - Unauthorized` HTTP error code.
    # https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/configuring-instance-metadata-service.html#instance-metadata-v2-how-it-works
    #
    # This also applies when the session is using IMDSv1 (empty token): the fallback to
    # IMDSv1 may have been caused by a transient failure of the token request (e.g. a read
    # timeout in a busy process mistaken for a hop-limit rejection), and on instances
    # where IMDSv2 is required the session would otherwise never recover.
    response = try
        _http_request(method, uri, headers; retry=false, status_exception=true)
    catch e
        retry = allow_refresh && e isa StatusError && e.status == 401
        retry && refresh_token!(session)

        # Only retry with a token. If the token request fell back to IMDSv1 again a
        # retry would just repeat the 401.
        if retry && !isempty(session.token)
            HTTP.setheader(headers, "X-aws-ec2-metadata-token" => session.token)
            _http_request(method, uri, headers; retry=false, status_exception)
        elseif !status_exception && e isa StatusError
            e.response
        else
            rethrow()
        end
    end

    return response
end

# Set a read-phase timeout, in seconds, for IMDS requests. IMDS is link-local and
# answers in milliseconds, but when the IMDSv2 hop limit drops the token response the
# connection stays established with the request acknowledged, and without a read
# timeout the request would wait indefinitely.
#
# HTTP.jl 1.x uses `readtimeout` (must be an `Int`). On 2.x `readtimeout` is deprecated;
# `response_header_timeout` bounds the wait for the response, and raises a read-phase
# `HTTP.TimeoutError` that `is_connection_exception` does not claim.
@static if _HTTP_V2
    _read_timeout_kw(timeout::Integer) = (; response_header_timeout=timeout)
else
    _read_timeout_kw(timeout::Integer) = (; readtimeout=timeout)
end

function _http_request(args...; status_exception=true, kwargs...)
    response = try
        # Override the user's `status_exception` so we can consistently handle status
        # exceptions. Additionally, by forcing `status_exception=true` this allows retries
        # to work.
        #
        # Additionally, we set a low connect timeout to have faster responses when
        # attempting to connect to IMDS outside of EC2, and a read timeout so that a
        # response dropped by the IMDSv2 hop limit raises an exception (classified by
        # `is_ttl_expired_exception`) instead of hanging forever.
        @mock HTTP.request(
            args...;
            connect_timeout=1,
            _read_timeout_kw(2)...,
            kwargs...,
            status_exception=true,
        )
    catch e
        # When running outside of an EC2 instance the link-local address will be unavailable
        # and connections will fail. On EC2 instances where IMDS is disabled a HTTP 403 is
        # returned.
        # https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/instancedata-data-retrieval.html#instance-metadata-returns
        if is_connection_exception(e) || e isa StatusError && e.status == 403
            throw(IMDSUnavailable())

        #! format: off
        # Return the status exception when `status_exception=false`. We must always cause
        # `HTTP.request` to throw status errors for our `IMDSUnavailable` check.
        #! format: on
        elseif !status_exception && e isa StatusError
            e.response
        else
            rethrow()
        end
    end

    return response
end

is_connection_exception(e::ConnectError) = true
@static if _HTTP_V2
    # On HTTP.jl 2.x a connection-phase timeout surfaces as a `TimeoutError` with
    # `operation` of "connect"/"tls_handshake". Read-phase timeouts mean the endpoint
    # was reached and are classified by `is_ttl_expired_exception` below — the two
    # predicates must stay disjoint since `_http_request` converts connection
    # exceptions into `IMDSUnavailable` before `refresh_token!` can inspect them.
    is_connection_exception(e::HTTP.TimeoutError) = _is_connection_failure(e)
end
is_connection_exception(e::Exception) = false

# https://github.com/JuliaCloud/AWS.jl/issues/654
# https://github.com/JuliaCloud/AWS.jl/issues/649
#
# A hop-limit rejection manifests as a read timeout. On HTTP.jl 1.x this surfaces
# as a `RequestError` wrapping the underlying `IOError` (if the OS times out the
# socket), or as an `HTTP.TimeoutError` from the `readtimeout` set by `_http_request`.
# On 2.x (with `retry=false`) the underlying `IOError` propagates directly, or the
# `response_header_timeout` set by `_http_request` raises an `HTTP.TimeoutError`
# whose `operation` is not connection related (connect-phase timeouts are classified
# by `is_connection_exception` above).
const _ETIMEDOUT_IOERROR = Base.IOError("read: connection timed out (ETIMEDOUT)", -110)

@static if _HTTP_V2
    is_ttl_expired_exception(e::Base.IOError) = e == _ETIMEDOUT_IOERROR
    is_ttl_expired_exception(e::HTTP.TimeoutError) = !_is_connection_failure(e)
else
    is_ttl_expired_exception(e::HTTP.RequestError) = e.error == _ETIMEDOUT_IOERROR
    # On 1.x connect timeouts surface as `ConnectError`, so any `TimeoutError` is a
    # read timeout.
    is_ttl_expired_exception(e::HTTP.TimeoutError) = true
end
is_ttl_expired_exception(e::Exception) = false

"""
    get([session::Session], path::AbstractString) -> Union{String, Nothing}

Retrieve the AWS instance metadata from the provided HTTP `path`. If the specific metadata
resource is unavailable or the instance metadata is unavailable (due to the instance metadata
service being disabled or not being run from within an EC2 instance) then `nothing` will be
returned. For details on available metadata see the official AWS documentation on:
["Instance metadata and user data"](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/ec2-instance-metadata.html).

# Arguments
- `session` (optional): The IMDS `Session` used to store the IMDSv2 token.
- `path`: The HTTP path to used to specify the metadata to return.
"""
function get(session::Session, path::AbstractString)
    response = try
        request(session, "GET", path)
    catch e
        if e isa IMDSUnavailable || e isa StatusError && e.status == 404
            nothing
        else
            rethrow()
        end
    end

    return !isnothing(response) ? String(response.body) : nothing
end

get(path::AbstractString) = get(_SESSION[], path)

"""
    region([session::Session]) -> Union{String, Nothing}

Determine the AWS region of the machine executing this code if running inside of an EC2
instance, otherwise `nothing` is returned.

# Arguments
- `session` (optional): The IMDS `Session` used to store the IMDSv2 token.
"""
region(session::Session) = get(session, "/latest/meta-data/placement/region")
region() = region(_SESSION[])

end
