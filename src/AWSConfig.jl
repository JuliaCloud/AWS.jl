abstract type AbstractAWSConfig end

# https://docs.aws.amazon.com/sdkref/latest/guide/feature-retry-behavior.html
const AWS_MAX_RETRY_ATTEMPTS = 3

"""
    max_attempts(::AbstractAWSConfig) -> Int

The number of AWS request retry attempts to make.
Each backend may perform an additional layer backend-specific retries.

`AbstractAWSConfig` subtypes should allow users to override the default.
The default is 3, per the recommendations at
https://docs.aws.amazon.com/sdkref/latest/guide/feature-retry-behavior.html
"""
max_attempts(::AbstractAWSConfig) = AWS_MAX_RETRY_ATTEMPTS

# https://docs.aws.amazon.com/sdkref/latest/guide/feature-retry-behavior.html
const AWS_MAX_BACKOFF = 20.0

"""
    max_backoff(::AbstractAWSConfig) -> Float64

The maximum delay, in seconds, between retry attempts. It caps the exponential back-off of
both the request retries and the retries made by the built-in backends while submitting a
request. It does not change the number of attempts made (see [`max_attempts`](@ref)).

`AbstractAWSConfig` subtypes may override this to change the default of 20 seconds, per the
recommendations at https://docs.aws.amazon.com/sdkref/latest/guide/feature-retry-behavior.html
"""
max_backoff(::AbstractAWSConfig) = AWS_MAX_BACKOFF

"""
    AWSConfig(; profile=nothing, creds, region=nothing, output="json", max_attempts=3, max_backoff=20.0)

The standard `AbstractAWSConfig` implementation: the credentials and region used for
requests, along with how failed requests are retried.

# Keywords
- `profile`: The AWS profile used to load the credentials and region.
- `creds`: The `AWSCredentials` to sign requests with, or `nothing` to send unsigned
  requests. By default credentials are loaded for `profile`.
- `region`: The AWS region. By default the region is loaded for `profile`.
- `output`: The response output format.
- `max_attempts::Int=3`: The number of attempts made for a request which fails with a
  retryable AWS error, such as throttling. See [`max_attempts`](@ref).
- `max_backoff::Real=20.0`: The maximum delay, in seconds, between retry attempts. Must not
  be negative. See [`max_backoff`](@ref).

# Retries

Requests are retried by two layers, each waiting a randomised, exponentially increasing
delay between attempts capped at `max_backoff`:

- AWS errors which are retryable, such as throttling or expired credentials, are retried
  up to `max_attempts` times.
- Within each of those attempts, the built-in `HTTPBackend` and `DownloadsBackend` make up
  to 4 attempts for connection failures and HTTP 5xx responses.

`max_backoff=0` removes the delays from both layers while keeping every attempt and the
classification of retryable errors. This is useful for testing retry behaviour against a
local fake endpoint, but is generally inappropriate for requests to AWS, where the delays
give throttling and transient failures time to subside.

Removing the delays is different from disabling retries: `max_attempts=1` stops the first
layer retrying, and does not affect the backend retries.

```julia
# Retry immediately when testing against a local endpoint
aws = AWSConfig(; creds=nothing, region="us-east-1", max_backoff=0)
```
"""
mutable struct AWSConfig <: AbstractAWSConfig
    credentials::Union{AWSCredentials,Nothing}
    region::String
    output::String
    max_attempts::Int
    max_backoff::Float64

    function AWSConfig(creds, region, output, max_attempts, max_backoff)
        if !(max_backoff >= 0)
            throw(ArgumentError("`max_backoff` must not be negative, got: $max_backoff"))
        end
        return new(creds, region, output, max_attempts, max_backoff)
    end
end

# provide defaults for the new fields since people were using the default constructor
AWSConfig(creds, region, output) = AWSConfig(creds, region, output, AWS_MAX_RETRY_ATTEMPTS)
function AWSConfig(creds, region, output, max_attempts)
    return AWSConfig(creds, region, output, max_attempts, AWS_MAX_BACKOFF)
end

credentials(aws::AWSConfig) = aws.credentials
region(aws::AWSConfig) = aws.region
max_attempts(aws::AWSConfig) = aws.max_attempts
max_backoff(aws::AWSConfig) = aws.max_backoff

function AWSConfig(;
    profile=nothing,
    creds=AWSCredentials(; profile=profile),
    region=nothing,
    output="json",
    max_attempts=AWS_MAX_RETRY_ATTEMPTS,
    max_backoff=AWS_MAX_BACKOFF,
)
    region = @something region aws_get_region(; profile=profile)
    return AWSConfig(creds, region, output, max_attempts, max_backoff)
end

"""
    aws_user_arn(aws::AWSConfig) -> String

Retrieve the `User ARN` from the `AWSConfig`, if not present query STS to update the
`user_arn`.

# Arguments
- `aws::AWSConfig`: AWSConfig used to retrieve the user arn
"""
function aws_user_arn(aws::AWSConfig)
    creds = aws.credentials

    if isempty(creds.user_arn)
        _update_creds!(aws)
    end

    return creds.user_arn
end

"""
    aws_account_number(aws::AWSConfig) -> String

Retrieve the `AWS account number` from the `AWSConfig`, if not present query STS to update
the `AWS account number`.

# Arguments
- `aws::AWSConfig`: AWSConfig used to retrieve the AWS account number
"""
function aws_account_number(aws::AWSConfig)
    creds = aws.credentials

    if isempty(creds.account_number)
        _update_creds!(aws)
    end

    return creds.account_number
end

function _update_creds!(aws_config::AWSConfig)
    response = AWSServices.sts(
        "GetCallerIdentity";
        aws_config=aws_config,
        feature_set=FeatureSet(; use_response_type=true),
    )
    dict = parse(response)["GetCallerIdentityResult"]
    creds = aws_config.credentials

    creds.user_arn = dict["Arn"]
    creds.account_number = dict["Account"]

    return creds
end

const _DEFAULT_AWS_CONFIG = Ref{AbstractAWSConfig}()
const _DEFAULT_AWS_CONFIG_LOCK = ReentrantLock()
const _SCOPED_AWS_CONFIG = ScopedValue{AbstractAWSConfig}()

"""
    default_aws_config(config::AbstractAWSConfig) -> Nothing

Sets the default AWS configuration to use when calling
[`current_aws_config()`](@ref current_aws_config) outside of the scope of any
[`with_aws_config`](@ref) calls.
"""
function default_aws_config(config::AbstractAWSConfig)
    @lock _DEFAULT_AWS_CONFIG_LOCK begin
        _DEFAULT_AWS_CONFIG[] = config
    end
    return nothing
end

"""
    default_aws_config() -> AbstractAWSConfig

Gets the default AWS configuration to use when calling
[`current_aws_config()`](@ref current_aws_config) outside of the scope of any
[`with_aws_config`](@ref) calls. If no configuration has been set with
`default_aws_config(::AbstractAWSConfig)` then the AWS configuration will be loaded using
`AWSConfig()`.

Users will typically want to use [`current_aws_config()](@ref current_aws_config) instead.
"""
function default_aws_config()
    # Load an initial default AWS configuration only if a user hasn't already loaded one.
    # We'll make use of a lock to avoid race conditions but only lock when necessary to
    # avoid unnecessary overhead.
    if !isassigned(_DEFAULT_AWS_CONFIG)
        @lock _DEFAULT_AWS_CONFIG_LOCK begin
            if !isassigned(_DEFAULT_AWS_CONFIG)
                _DEFAULT_AWS_CONFIG[] = @mock AWSConfig()
            end
        end
    end

    return _DEFAULT_AWS_CONFIG[]
end

"""
    current_aws_config() -> AbstractAWSConfig

Retrieve the current AWS configuration set within the current scope. If no configuration has
been set using [`with_aws_config`](@ref) then the default AWS configuration will be used.
"""
function current_aws_config()
    #! format: off
    return @something(
        ScopedValues.get(_SCOPED_AWS_CONFIG),
        @mock(default_aws_config()),
    )
    #! format: on
end

"""
    with_aws_config(f, config::AbstractAWSConfig) -> Any

Executes the function `f` where the result of `current_aws_config()` returns `config`.
Nesting of `with_aws_config` calls is supported.

The user provided function `f` takes no parameters. The `with_aws_config` function returns
the result return from `f`.
"""
function with_aws_config(f, config::AbstractAWSConfig)
    return @with _SCOPED_AWS_CONFIG => config begin
        f()
    end
end
