module Patches

using AWS
using Dates
using Downloads: Downloads
using HTTP
using Mocking
using OrderedCollections: LittleDict
using ...Main: http_header

version = v"1.1.0"
status = 200
# Header names use canonical casing: HTTP.jl 2.x canonicalizes header names when a
# response is constructed, whereas 1.x preserves them verbatim. Using canonical names
# here makes the round-trip comparison hold on both versions.
headers = Pair[
    "X-Amz-Id-2" => "x-amz-id-2",
    "X-Amz-Request-Id" => "x-amz-request-id",
    "Date" => "Tue, 16 Jun 2020 21:29:18 GMT",
    "X-Amz-Bucket-Region" => "us-east-1",
    "Content-Type" => "application/xml",
    "Transfer-Encoding" => "chunked",
    "Server" => "AmazonS3",
]

body = """
    <?xml version=\"1.0\" encoding=\"UTF-8\"?>\n
    <ListBucketResult xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\">
        <Name>sample-bucket</Name>
        <Prefix></Prefix>
        <Marker></Marker>
        <MaxKeys>1000</MaxKeys>
        <IsTruncated>false</IsTruncated>
        <Contents>
            <Key>test.txt</Key>
            <LastModified>2020-06-16T21:37:34.000Z</LastModified>
            <ETag>&quot;d41d8cd98f00b204e9800998ecf8427e&quot;</ETag>
            <Size>0</Size>
            <Owner>
                <ID>id</ID>
                <DisplayName>matt.brzezinski</DisplayName>
            </Owner>
            <StorageClass>STANDARD</StorageClass>
        </Contents>
    </ListBucketResult>
    """

function _response(;
    version::VersionNumber=version,
    status::Int64=status,
    headers::Array=headers,
    body::String=body,
)
    # Build via the constructor so this works on both HTTP.jl 1.x and 2.x (2.x dropped
    # the `HTTP.Messages` submodule and the settable `version` field).
    response = HTTP.Response(status, headers; body=b"[Message Body was streamed]")

    b = IOBuffer(body)

    return AWS.Response(response, b)
end

function _aws_http_request_patch(response::AWS.Response=_response())
    p = @patch AWS._http_request(::AWS.AbstractBackend, request::Request, ::IO) = response
    return p
end

function _throttling_patch(retries::Ref{Int})
    status = 503
    body = """
        <?xml version=\"1.0\" encoding=\"UTF-8\"?>\n
        <Error>
          <Code>SlowDown</Code>
          <Message>Please reduce your request rate</Message>
          <Resource>/mybucket/myfoto.jpg</Resource>
          <RequestId>4442587FB7D0A2F9</RequestId>
        </Error>
        """

    p = @patch function AWS._http_request(::AWS.AbstractBackend, request::Request, ::IO)
        retries[] += 1
        resp = _response(; status=status, body=body).response
        err = AWS._statuserror(status, request.request_method, request.resource, resp)
        throw(AWS.AWSException(err, body))
    end
    return p
end

function _time_too_skewed_patch(retries)
    status = 403
    body = """
        <?xml version=\"1.0\" encoding=\"UTF-8\"?>\n
        <Error>
          <Code>RequestTimeTooSkewed</Code>
          <Message>The difference between the request time and the current time is too large.</Message>
          <RequestId>4442587FB7D0A2F9</RequestId>
        </Error>
        """

    p = @patch function AWS._http_request(::AWS.AbstractBackend, request::Request, ::IO)
        retries[] += 1
        resp = _response(; status=status, body=body).response
        err = AWS._statuserror(status, request.request_method, request.resource, resp)
        throw(AWS.AWSException(err, body))
    end
    return p
end

# Records the `delays` passed to each `retry` call, along with the calling task, while still
# running the real retry machinery with those delays.
function _retry_delays_patch(log::Vector)
    return @patch function Base.retry(f; delays, kwargs...)
        push!(log, (; task=current_task(), delays=delays))
        return Base.retry(f; delays=delays, kwargs...)
    end
end

function _status_body(status::Integer)
    status == 200 && return body
    code = status == 503 ? "SlowDown" : "AccessDenied"
    return """
        <?xml version="1.0" encoding="UTF-8"?>
        <Error><Code>$code</Code><Message>$code</Message></Error>
        """
end

# Simulates an S3-like endpoint at the HTTP client level of both backends, so the
# backend-specific transport retries run. `next_status(url)` returns the HTTP status for each
# call: 200 succeeds, 503 is a retryable `SlowDown` and 403 is a non-retryable `AccessDenied`.
function _http_status_patches(next_status)
    function _headers(body)
        return [
            "Content-Type" => "application/xml", "Content-Length" => string(sizeof(body))
        ]
    end

    return [
        @patch function HTTP.request(method, uri, args...; response_stream, kwargs...)
            status = next_status(string(uri))
            body = _status_body(status)
            write(response_stream, body)

            response = HTTP.Response(
                status,
                _headers(body);
                body=AWS._streamed_body_placeholder(),
                request=HTTP.Request(method, "/"),
            )
            status >= 300 && throw(AWS.statuserror(status, response))
            return response
        end
        @patch function Downloads.request(url; output=nothing, kwargs...)
            status = next_status(url)
            body = _status_body(status)
            output !== nothing && write(output, body)
            return Downloads.Response(
                "https", url, status, "HTTP/1.1 $status", _headers(body)
            )
        end
    ]
end

_cred_file_patch = @patch function dot_aws_credentials_file()
    return ""
end

_config_file_patch = @patch function dot_aws_config_file()
    return ""
end

_assume_role_patch = function (
    op;
    access_key="access_key",
    secret_key="secret_key",
    session_token="token",
    role_arn="arn:aws:sts:::assumed-role/role-name",
    expiry=duration -> now(UTC) + duration,
    token_code_ref=nothing,
)
    @patch function AWSServices.sts(op, params; aws_config, feature_set)
        duration = Second(parse(Int, get(params, "DurationSeconds", "3600")))
        expiration = expiry(duration)
        if token_code_ref !== nothing
            token_code_ref[] = params["TokenCode"]
        end
        xml = """
            <$(op)Response xmlns="https://sts.amazonaws.com/doc/2011-06-15/">
              <$(op)Result>
                <AssumedRoleUser>
                  <Arn>$(role_arn)/$(params["RoleSessionName"])</Arn>
                </AssumedRoleUser>
                <Credentials>
                  <AccessKeyId>$access_key</AccessKeyId>
                  <SecretAccessKey>$secret_key</SecretAccessKey>
                  <SessionToken>$session_token</SessionToken>
                  <Expiration>$expiration</Expiration>
                </Credentials>
              </$(op)Result>
            </$(op)Response>
            """

        r = _response(; body=xml)
        return feature_set.use_response_type ? r : parse(r)::AbstractDict
    end
end

_getpass_patch = function (; secret="the_secret")
    @patch function Base.getpass(prompt)
        return Base.SecretBuffer(secret)
    end
end

# This patch causes `HTTP.request` to return all of its keyword arguments
# except `require_ssl_verification` and `response_stream`. This is used to
# test which other options are being passed to `HTTP.Request` inside of
# `_http_request`.
_http_options_patches = [
    @patch function HTTP.request(args...; kwargs...)
        options = Dict(kwargs)
        delete!(options, :redirect)
        delete!(options, :retry)
        delete!(options, :response_stream)
        return options
    end
    @patch AWS.Response(options, args...) = options
]

get_profile_settings_empty_patch = @patch function aws_get_profile_settings(profile, ini)
    return nothing
end

get_profile_settings_patch = @patch function aws_get_profile_settings(profile, ini)
    return Dict("foo" => "bar")
end

# Simulate the HTTP.request behaviour with a HTTP 400 response
function gen_http_options_400_patches(message)
    body = "{\"__type\":\"AccessDeniedException\",\"Message\":\"$message\"}"
    headers = [
        "Content-Type" => "application/x-amz-json-1.1",
        "Content-Length" => string(sizeof(body)),
    ]

    return [
        @patch function HTTP.request(
            args...; status_exception=true, response_stream=nothing, kwargs...
        )
            request = HTTP.Request("GET", "/")

            if response_stream !== nothing
                write(response_stream, body)
                close(response_stream)  # Simulating current HTTP.jl 0.9.14 behaviour
                body = AWS._streamed_body_placeholder()  # the body has been streamed
            end

            response = HTTP.Response(400, headers; body=body, request=request)
            exception = AWS.statuserror(400, response)
            return !status_exception ? response : throw(exception)
        end
        @patch function Downloads.request(args...; output=nothing, kwargs...)
            if output !== nothing
                write(output, body)
            end

            return Downloads.Response(
                "https",
                "https://region.amazonaws.com/",
                400,
                "HTTP/1.1 400 Bad Request",
                headers,
            )
        end
    ]
end

# Pass the session name through which will be stored in the HTTP header:
# "x-amz-sso_bearer_token"
_sso_access_token_patch = @patch function AWS._sso_cache_access_token(session_name)
    return session_name
end

function sso_service_patches(access_key_id, secret_access_key)
    p = @patch function AWSServices.sso(method, uri, args; kwargs...)
        # Use the session token to identify through the type of SSO used.
        return Dict(
            "roleCredentials" => Dict(
                "accessKeyId" => access_key_id,
                "secretAccessKey" => secret_access_key,
                "sessionToken" =>
                    http_header(args["headers"], "x-amz-sso_bearer_token"),
                "expiration" =>
                    floor(Int, Dates.datetime2unix(Dates.now(UTC) + Dates.Hour(1))) * 1000,  # ms
            ),
        )
    end

    return [p, _sso_access_token_patch]
end

function _imds_region_patch(region)
    return @patch IMDS.region() = region
end

end
