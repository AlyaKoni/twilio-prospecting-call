# TwilioClient.ps1
# Minimal Twilio REST client for the prospecting call agent.
# Configuration is provided via environment variables (see .env.example).
# Part of twilio-prospecting-call (MIT License).

function Get-TwilioAuthHeader {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$AccountSid,
        [Parameter(Mandatory = $true)][string]$AuthToken
    )

    $credentials = "$($AccountSid):$($AuthToken)"
    $bytes = [System.Text.Encoding]::ASCII.GetBytes($credentials)
    $base64 = [System.Convert]::ToBase64String($bytes)
    return @{ Authorization = "Basic $base64" }
}

function Invoke-TwilioApi {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Uri,
        [Parameter(Mandatory = $true)][string]$AccountSid,
        [Parameter(Mandatory = $true)][string]$AuthToken,
        [Parameter(Mandatory = $false)][string]$Method = "Post",
        [Parameter(Mandatory = $false)][hashtable]$FormFields = @{},
        [Parameter(Mandatory = $false)][int]$TimeoutSec = 60
    )

    $headers = Get-TwilioAuthHeader -AccountSid $AccountSid -AuthToken $AuthToken
    $headers["Content-Type"] = "application/x-www-form-urlencoded"

    $bodyParts = [System.Collections.Generic.List[string]]::new()
    foreach ($key in $FormFields.Keys) {
        $value = $FormFields[$key]
        if ($null -eq $value) { continue }
        $bodyParts.Add(("{0}={1}" -f [uri]::EscapeDataString($key), [uri]::EscapeDataString([string]$value)))
    }
    $body = ($bodyParts -join "&")

    return Invoke-RestMethod -Method $Method -Uri $Uri -Headers $headers -Body $body -TimeoutSec $TimeoutSec
}

function Start-TwilioCall {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$To,
        [Parameter(Mandatory = $true)][string]$From,
        [Parameter(Mandatory = $true)][string]$TwimlUrl,
        [Parameter(Mandatory = $true)][string]$AccountSid,
        [Parameter(Mandatory = $true)][string]$AuthToken,
        [Parameter(Mandatory = $false)][string]$ApiBaseUrl = "https://api.twilio.com",
        [Parameter(Mandatory = $false)][string]$StatusCallbackUrl = "",
        [Parameter(Mandatory = $false)][bool]$Record = $false
    )

    $uri = "$($ApiBaseUrl.TrimEnd('/'))/2010-04-01/Accounts/$AccountSid/Calls.json"
    $formFields = @{
        To   = $To
        From = $From
        Url  = $TwimlUrl
    }
    if (-not [string]::IsNullOrWhiteSpace($StatusCallbackUrl)) {
        $formFields["StatusCallback"] = $StatusCallbackUrl
        $formFields["StatusCallbackEvent"] = "completed"
        $formFields["StatusCallbackMethod"] = "POST"
    }
    if ($Record) {
        $formFields["Record"] = "true"
        if (-not [string]::IsNullOrWhiteSpace($StatusCallbackUrl)) {
            $formFields["RecordingStatusCallback"] = $StatusCallbackUrl
        }
    }

    $resp = Invoke-TwilioApi -Uri $uri -AccountSid $AccountSid -AuthToken $AuthToken -Method Post -FormFields $formFields
    if ([string]::IsNullOrWhiteSpace([string]$resp.sid)) {
        throw "Twilio call could not be started. Response: $($resp | ConvertTo-Json -Depth 5)"
    }
    return $resp
}

function Get-TwilioCall {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$CallSid,
        [Parameter(Mandatory = $true)][string]$AccountSid,
        [Parameter(Mandatory = $true)][string]$AuthToken,
        [Parameter(Mandatory = $false)][string]$ApiBaseUrl = "https://api.twilio.com"
    )

    $uri = "$($ApiBaseUrl.TrimEnd('/'))/2010-04-01/Accounts/$AccountSid/Calls/$CallSid.json"
    return Invoke-TwilioApi -Uri $uri -AccountSid $AccountSid -AuthToken $AuthToken -Method Get
}

function Stop-TwilioCall {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$CallSid,
        [Parameter(Mandatory = $true)][string]$AccountSid,
        [Parameter(Mandatory = $true)][string]$AuthToken,
        [Parameter(Mandatory = $false)][string]$ApiBaseUrl = "https://api.twilio.com"
    )

    $uri = "$($ApiBaseUrl.TrimEnd('/'))/2010-04-01/Accounts/$AccountSid/Calls/$CallSid.json"
    return Invoke-TwilioApi -Uri $uri -AccountSid $AccountSid -AuthToken $AuthToken -Method Post -FormFields @{ Status = "completed" }
}

function Get-TwilioSignedUrlCandidates {
    # Twilio signs the request URL in variants (with/without explicit port;
    # the official SDKs accept both). Return all plausible variants, exact
    # URL first.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Url
    )

    $candidates = [System.Collections.Generic.List[string]]::new()
    $candidates.Add($Url)
    try {
        $uri = [uri]$Url
        $builder = [System.UriBuilder]$uri
        if (-not $uri.IsDefaultPort -and $uri.Port -gt 0) {
            $builder.Port = -1
            $candidates.Add($builder.ToString())
        }
        else {
            if ($uri.Scheme -eq "https") { $builder.Port = 443 }
            else { $builder.Port = 80 }
            $candidates.Add($builder.ToString())
        }
    }
    catch {
        Write-Verbose "URL variant generation failed (ignored): $($_.Exception.Message)"
    }
    return $candidates
}

function Get-TwilioCallRecordings {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$CallSid,
        [Parameter(Mandatory = $true)][string]$AccountSid,
        [Parameter(Mandatory = $true)][string]$AuthToken,
        [Parameter(Mandatory = $false)][string]$ApiBaseUrl = "https://api.twilio.com"
    )

    $uri = "$($ApiBaseUrl.TrimEnd('/'))/2010-04-01/Accounts/$AccountSid/Recordings.json?CallSid=$CallSid"
    return Invoke-TwilioApi -Uri $uri -AccountSid $AccountSid -AuthToken $AuthToken -Method Get
}

function Save-TwilioRecording {
    # Downloads a completed recording as WAV (16-bit PCM, 8 kHz mono by default).
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$RecordingSid,
        [Parameter(Mandatory = $true)][string]$AccountSid,
        [Parameter(Mandatory = $true)][string]$AuthToken,
        [Parameter(Mandatory = $true)][string]$OutFile,
        [Parameter(Mandatory = $false)][string]$ApiBaseUrl = "https://api.twilio.com"
    )

    $uri = "$($ApiBaseUrl.TrimEnd('/'))/2010-04-01/Accounts/$AccountSid/Recordings/$RecordingSid.wav"
    $headers = Get-TwilioAuthHeader -AccountSid $AccountSid -AuthToken $AuthToken
    Invoke-WebRequest -Uri $uri -Headers $headers -OutFile $OutFile -TimeoutSec 120
}

function Test-TwilioRequestSignature {
    # Validates the X-Twilio-Signature header (HMAC-SHA1 over the public URL
    # plus sorted POST parameters). All signed-URL variants are checked
    # (with/without explicit port). When running behind a reverse proxy, pass
    # the public URL exactly as Twilio sees it. See README for the nginx setup.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [Parameter(Mandatory = $true)][hashtable]$FormFields,
        [Parameter(Mandatory = $true)][string]$Signature,
        [Parameter(Mandatory = $true)][string]$AuthToken
    )

    if ([string]::IsNullOrWhiteSpace($Signature) -or [string]::IsNullOrWhiteSpace($AuthToken)) {
        return $false
    }

    $sortedKeys = [string[]]@($FormFields.Keys)
    [Array]::Sort($sortedKeys, [System.StringComparer]::Ordinal)

    try {
        $providedHash = [Convert]::FromBase64String($Signature)
    }
    catch {
        return $false
    }

    foreach ($candidate in @(Get-TwilioSignedUrlCandidates -Url $Url)) {
        $builder = [System.Text.StringBuilder]::new()
        $null = $builder.Append($candidate)
        foreach ($key in $sortedKeys) {
            $null = $builder.Append($key)
            $null = $builder.Append([string]$FormFields[$key])
        }
        $keyBytes = [System.Text.Encoding]::UTF8.GetBytes($AuthToken)
        $dataBytes = [System.Text.Encoding]::UTF8.GetBytes($builder.ToString())
        $hmac = [System.Security.Cryptography.HMACSHA1]::new($keyBytes)
        try {
            $computedHash = $hmac.ComputeHash($dataBytes)
        }
        finally {
            $hmac.Dispose()
        }
        if ([System.Security.Cryptography.CryptographicOperations]::FixedTimeEquals($computedHash, $providedHash)) {
            return $true
        }
    }
    return $false
}

function ConvertTo-WebSocketUrl {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$HttpsBaseUrl,
        [Parameter(Mandatory = $true)][string]$Path
    )

    $base = $HttpsBaseUrl.TrimEnd("/")
    if ($base.StartsWith("https://")) {
        return "wss://$($base.Substring(8))$Path"
    }
    if ($base.StartsWith("http://")) {
        return "ws://$($base.Substring(7))$Path"
    }
    throw "PUBLIC_BASE_URL must start with http:// or https:// (got: $HttpsBaseUrl)"
}
