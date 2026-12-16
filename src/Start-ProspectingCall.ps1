# Start-ProspectingCall.ps1
# Entry point: places one outbound prospecting call, bridges Twilio Media
# Streams to OpenAI Realtime, supervises the call, classifies the outcome and
# persists structured results to SQLite.
#
# Usage:
#   pwsh -File src/Start-ProspectingCall.ps1 -To "+15551234567"
#   pwsh -File src/Start-ProspectingCall.ps1 -To "+15551234567" -DryRun:$true
#
# Configuration: environment variables or .env file (see .env.example).
# Part of twilio-prospecting-call (MIT License).

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$To,
    [Parameter(Mandatory = $false)][string]$InstructionsFile = "",
    [Parameter(Mandatory = $false)][string]$EnvFile = "",
    [Parameter(Mandatory = $false)][string]$DatabasePath = "",
    [Parameter(Mandatory = $false)][bool]$DryRun = $false,
    [Parameter(Mandatory = $false)][bool]$Record = $false
)

$ErrorActionPreference = "Stop"
$repoRoot = Split-Path -Parent $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($InstructionsFile)) { $InstructionsFile = Join-Path $repoRoot "instructions/prospecting.md" }
if ([string]::IsNullOrWhiteSpace($EnvFile)) { $EnvFile = Join-Path $repoRoot ".env" }
if ([string]::IsNullOrWhiteSpace($DatabasePath)) { $DatabasePath = Join-Path $repoRoot "data/calls.db" }

. (Join-Path $PSScriptRoot "lib/TwilioClient.ps1")
. (Join-Path $PSScriptRoot "lib/ConversationTools.ps1")
. (Join-Path $PSScriptRoot "lib/RealtimeBridge.ps1")
. (Join-Path $PSScriptRoot "lib/CallStore.ps1")

# --- Configuration -----------------------------------------------------------

if (Test-Path $EnvFile) {
    foreach ($line in (Get-Content $EnvFile)) {
        $trimmed = $line.Trim()
        if ($trimmed.StartsWith("#") -or -not $trimmed.Contains("=")) { continue }
        $parts = $trimmed.Split("=", 2)
        $key = $parts[0].Trim()
        $value = $parts[1].Trim().Trim('"')
        if ([string]::IsNullOrWhiteSpace([System.Environment]::GetEnvironmentVariable($key))) {
            [System.Environment]::SetEnvironmentVariable($key, $value)
        }
    }
}

function Get-ConfigValue {
    param([string]$Name, [string]$Default = "")
    $value = [System.Environment]::GetEnvironmentVariable($Name)
    if ([string]::IsNullOrWhiteSpace($value)) { return $Default }
    return $value
}

$accountSid = Get-ConfigValue "TWILIO_ACCOUNT_SID"
$authToken = Get-ConfigValue "TWILIO_AUTH_TOKEN"
$fromNumber = Get-ConfigValue "TWILIO_FROM_NUMBER"
$openAiApiKey = Get-ConfigValue "OPENAI_API_KEY"
$publicBaseUrl = (Get-ConfigValue "PUBLIC_BASE_URL").TrimEnd("/")
$twilioApiBaseUrl = (Get-ConfigValue "TWILIO_API_BASE_URL" "https://api.twilio.com").TrimEnd("/")
$listenPort = [int](Get-ConfigValue "LISTEN_PORT" "3716")
$model = Get-ConfigValue "REALTIME_MODEL" "gpt-realtime"
$voice = Get-ConfigValue "REALTIME_VOICE" "alloy"
$language = Get-ConfigValue "CALL_LANGUAGE" "en"
$maxRuntimeSec = [int](Get-ConfigValue "MAX_RUNTIME_SEC" "240")
$runtimeWarningSec = [int](Get-ConfigValue "RUNTIME_WARNING_SEC" "210")
$silenceTimeoutSec = [int](Get-ConfigValue "SILENCE_TIMEOUT_SEC" "20")
$callTimeoutSec = [int](Get-ConfigValue "CALL_TIMEOUT_SEC" "600")
$bargeDetection = (Get-ConfigValue "BARGE_DETECTION" "true") -eq "true"
$dncCooldownDays = [int](Get-ConfigValue "DNC_COOLDOWN_DAYS" "30")
$earlyHangupMaxSec = [int](Get-ConfigValue "EARLY_HANGUP_MAX_SEC" "12")

$missing = @()
if ([string]::IsNullOrWhiteSpace($accountSid)) { $missing += "TWILIO_ACCOUNT_SID" }
if ([string]::IsNullOrWhiteSpace($authToken)) { $missing += "TWILIO_AUTH_TOKEN" }
if ([string]::IsNullOrWhiteSpace($fromNumber)) { $missing += "TWILIO_FROM_NUMBER" }
if ([string]::IsNullOrWhiteSpace($openAiApiKey)) { $missing += "OPENAI_API_KEY" }
if ([string]::IsNullOrWhiteSpace($publicBaseUrl)) { $missing += "PUBLIC_BASE_URL" }
if ($missing.Count -gt 0) {
    throw "Missing configuration: $($missing -join ', '). Set environment variables or create .env (see .env.example)."
}
if (-not $To.StartsWith("+")) {
    throw "Target number must be in E.164 format (e.g. +15551234567). Got: $To"
}

# --- Store --------------------------------------------------------------------

Initialize-CallStore -DatabasePath $DatabasePath
Initialize-DncStore -DatabasePath $DatabasePath

# --- Do-not-call check (prospect respect) -------------------------------------
# Numbers with a recent early hang-up are not called again during the cooldown.
$dncBlock = Get-DncBlock -DatabasePath $DatabasePath -Number $To
if ($null -ne $dncBlock) {
    Write-Host "Number $To is on the do-not-call list until $($dncBlock.blockedUntil) (reason: $($dncBlock.reason)). No call placed." -ForegroundColor Yellow
    [pscustomobject]@{
        callSid = ""; to = $To; outcome = "do-not-call"; status = "blocked"
        durationSec = 0
        attributes = @{}
        transcript = ""
        dncReason = [string]$dncBlock.reason
        dncBlockedUntil = [string]$dncBlock.blockedUntil
    }
    return
}

# --- Instructions and conversation config ------------------------------------

if (-not (Test-Path $InstructionsFile)) {
    throw "Instructions file not found: $InstructionsFile"
}
$instructionsText = Get-Content $InstructionsFile -Raw
$attributeResult = Get-ConversationAttributeDefinitions -Instructions $instructionsText

$conversationConfig = @{
    Model               = $model
    Voice               = $voice
    Language            = $language
    Instructions        = $instructionsText
    AttributeDefinitions = $attributeResult.Attributes
    Greeting            = Get-ConfigValue "GREETING" ""
    TimeoutSec          = $callTimeoutSec
    MaxRuntimeSec       = $maxRuntimeSec
    RuntimeWarningAtSec = $runtimeWarningSec
    SilenceTimeoutSec   = $silenceTimeoutSec
    BargeDetection      = $bargeDetection
    BargeInDebounceMs   = 350
    GatedAudioBufferMs  = 2000
    TurnDetectionType   = "semantic_vad"
    TurnDetectionFallbackUsed = $false
    CallEndDrainTimeoutSec = 8
    TranscriptLines     = [System.Collections.Generic.List[object]]::new()
    TranscriptKeys      = @{}
    ExtractedAttributes = [hashtable]::Synchronized(@{})
    HandledFunctionCallIds = [hashtable]::Synchronized(@{})
    HandledEndCallIds   = [hashtable]::Synchronized(@{})
    TriggeredResponseIds = [hashtable]::Synchronized(@{})
}

if ($DryRun) {
    Write-Host "DryRun: configuration valid, instructions parsed." -ForegroundColor Green
    [pscustomobject]@{
        callSid = ""; to = $To; outcome = "dry-run"; status = "validated"
        durationSec = 0
        attributes = @{}
        attributeDefinitions = @($attributeResult.Attributes | ForEach-Object { $_.name })
        transcript = ""
    }
    return
}

# --- Shared state and listener runspace --------------------------------------

$syncState = [hashtable]::Synchronized(@{
    OpenAiApiKey       = $openAiApiKey
    ConversationConfig = $conversationConfig
    CallSid            = ""
    LastResult         = $null
    BridgeError        = ""
    Signal             = [System.Threading.ManualResetEventSlim]::new($false)
})
$cts = [System.Threading.CancellationTokenSource]::new()
$syncState["Cts"] = $cts

$twimlUrl = "$publicBaseUrl/twiml"
$streamWsUrl = ConvertTo-WebSocketUrl -HttpsBaseUrl $publicBaseUrl -Path "/conversation"
$twimlResponse = "<?xml version=`"1.0`" encoding=`"UTF-8`"?><Response><Connect><Stream url=`"$streamWsUrl`"/></Connect></Response>"

$listenerScript = {
    param($LibDirectory, $ListenPort, $SyncState, $TwimlResponse, $PublicBaseUrl, $AuthToken)

    . (Join-Path $LibDirectory "TwilioClient.ps1")
    . (Join-Path $LibDirectory "ConversationTools.ps1")
    . (Join-Path $LibDirectory "RealtimeBridge.ps1")

    $listener = [System.Net.HttpListener]::new()
    $listener.Prefixes.Add("http://*:$ListenPort/")
    $listener.Start()
    [Console]::WriteLine("Listener started on port $ListenPort.")

    try {
        while ($listener.IsListening -and -not $SyncState.Cts.IsCancellationRequested) {
            $contextTask = $listener.GetContextAsync()
            while (-not $contextTask.Wait(500)) {
                if ($SyncState.Cts.IsCancellationRequested) { break }
            }
            if ($SyncState.Cts.IsCancellationRequested) { break }
            $context = $contextTask.Result
            $path = $context.Request.Url.AbsolutePath

            if ($path -eq "/health") {
                $buffer = [System.Text.Encoding]::UTF8.GetBytes("ok")
                $context.Response.StatusCode = 200
                $context.Response.OutputStream.Write($buffer, 0, $buffer.Length)
                $context.Response.Close()
                continue
            }

            if ($path -eq "/twiml") {
                $body = ""
                if ($context.Request.HasEntityBody) {
                    $reader = [System.IO.StreamReader]::new($context.Request.InputStream)
                    $body = $reader.ReadToEnd()
                    $reader.Dispose()
                }
                $formFields = @{}
                foreach ($pair in ($body -split "&")) {
                    if ([string]::IsNullOrWhiteSpace($pair)) { continue }
                    $kv = $pair.Split("=", 2)
                    $formFields[[uri]::UnescapeDataString($kv[0])] = [uri]::UnescapeDataString($kv[1])
                }
                $signature = [string]$context.Request.Headers["X-Twilio-Signature"]
                $signatureValid = Test-TwilioRequestSignature -Url "$PublicBaseUrl/twiml" -FormFields $formFields -Signature $signature -AuthToken $AuthToken
                if (-not $signatureValid) {
                    [Console]::WriteLine("Rejected /twiml request: invalid Twilio signature.")
                    $context.Response.StatusCode = 403
                    $context.Response.Close()
                    continue
                }
                if ($formFields.ContainsKey("CallSid")) {
                    $SyncState.CallSid = [string]$formFields["CallSid"]
                }
                $buffer = [System.Text.Encoding]::UTF8.GetBytes($TwimlResponse)
                $context.Response.ContentType = "text/xml"
                $context.Response.StatusCode = 200
                $context.Response.OutputStream.Write($buffer, 0, $buffer.Length)
                $context.Response.Close()
                [Console]::WriteLine("Served TwiML (Connect/Stream) to Twilio.")
                continue
            }

            if ($path -eq "/conversation") {
                if (-not $context.Request.IsWebSocketRequest) {
                    $context.Response.StatusCode = 400
                    $context.Response.Close()
                    continue
                }
                [Console]::WriteLine("Conversation WebSocket connected. Starting bridge.")
                Invoke-RealtimeBridge -Context $context -SyncState $SyncState -Cts $SyncState.Cts
                continue
            }

            $context.Response.StatusCode = 404
            $context.Response.Close()
        }
    }
    catch {
        [Console]::WriteLine("Listener error: $($_.Exception.Message)")
    }
    finally {
        try { $listener.Stop() } catch { Write-Verbose "Best-effort step failed (ignored)." }
        try { $listener.Close() } catch { Write-Verbose "Best-effort step failed (ignored)." }
    }
}

$libDirectory = Join-Path $PSScriptRoot "lib"
$listenerPs = [powershell]::Create()
$null = $listenerPs.AddScript($listenerScript.ToString()).
    AddArgument($libDirectory).
    AddArgument($listenPort).
    AddArgument($syncState).
    AddArgument($twimlResponse).
    AddArgument($publicBaseUrl).
    AddArgument($authToken)
$null = $listenerPs.BeginInvoke()

# Give the listener a moment to bind before dialing.
Start-Sleep -Milliseconds 800
if ($listenerPs.HadErrors) {
    throw "Listener failed to start: $($listenerPs.Streams.Error.ReadAll() | ForEach-Object { $_.Exception.Message } | Select-Object -First 1)"
}

# --- Pre-warm OpenAI Realtime connection -------------------------------------

$preWarmedWs = [System.Net.WebSockets.ClientWebSocket]::new()
$preWarmedWs.Options.SetRequestHeader("Authorization", "Bearer $openAiApiKey")
$preWarmedWs.Options.KeepAliveInterval = [TimeSpan]::FromSeconds(20)
$preWarmUri = [uri]"wss://api.openai.com/v1/realtime?model=$([uri]::EscapeDataString($model))"
$preWarmTask = $preWarmedWs.ConnectAsync($preWarmUri, $cts.Token)
$syncState["PreWarmedOpenAiWs"] = @{ WebSocket = $preWarmedWs; ConnectTask = $preWarmTask }

# --- Place the call -----------------------------------------------------------

$startedAt = Get-Date
Write-Host "Placing prospecting call to $To ..." -ForegroundColor Cyan
$call = Start-TwilioCall -To $To -From $fromNumber -TwimlUrl $twimlUrl -AccountSid $accountSid -AuthToken $authToken -ApiBaseUrl $twilioApiBaseUrl -Record $Record
$callSid = [string]$call.sid
$syncState.CallSid = $callSid
Write-Host "Call started. CallSid: $callSid" -ForegroundColor Green

# --- Supervisor loop ----------------------------------------------------------

$terminalStatuses = @("completed", "failed", "busy", "no-answer", "canceled")
$finalStatus = "unknown"
$supervisorDeadline = (Get-Date).AddSeconds($callTimeoutSec + 60)
while ((Get-Date) -lt $supervisorDeadline) {
    # Mirror listener/bridge log output to the console.
    # Note: loop variable must NOT be named $record — PowerShell variables are
    # case-insensitive and $Record is the typed [bool] parameter.
    foreach ($infoRecord in $listenerPs.Streams.Information.ReadAll()) {
        Write-Host "[bridge] $infoRecord"
    }

    if ($syncState.Signal.Wait(5000)) { break }

    try {
        $status = Get-TwilioCall -CallSid $callSid -AccountSid $accountSid -AuthToken $authToken -ApiBaseUrl $twilioApiBaseUrl
        $finalStatus = [string]$status.status
        if ($terminalStatuses -contains $finalStatus) {
            # Call ended remotely (e.g. prospect hung up). Give the bridge a
            # short grace period to finish, then stop it.
            $null = $syncState.Signal.Wait(3000)
            break
        }
    }
    catch {
        Write-Host "Status poll failed: $($_.Exception.Message)" -ForegroundColor Yellow
    }
}

$cts.Cancel()
$null = $syncState.Signal.Wait(5000)

# --- Result classification and persistence ------------------------------------

$endedAt = Get-Date
$durationSec = 0
$callError = ""
try {
    $finalCall = Get-TwilioCall -CallSid $callSid -AccountSid $accountSid -AuthToken $authToken -ApiBaseUrl $twilioApiBaseUrl
    $finalStatus = [string]$finalCall.status
    $durationValue = Get-ObjectPropertyValue -InputObject $finalCall -Name "duration" -Default "0"
    $durationSec = [int]$durationValue
    $callError = [string](Get-ObjectPropertyValue -InputObject $finalCall -Name "error_code" -Default "")
}
catch {
    Write-Host "Final status fetch failed: $($_.Exception.Message)" -ForegroundColor Yellow
}

# --- Recording download (when -Record:$true) ----------------------------------

$recordingFile = ""
$recordingSid = ""
if ($Record -and -not [string]::IsNullOrWhiteSpace($callSid)) {
    # Recordings need a few seconds to become available after the call ends.
    $recording = $null
    for ($attempt = 1; $attempt -le 6; $attempt++) {
        try {
            $recordings = Get-TwilioCallRecordings -CallSid $callSid -AccountSid $accountSid -AuthToken $authToken -ApiBaseUrl $twilioApiBaseUrl
            $recording = @($recordings.recordings) | Select-Object -First 1
            if ($null -ne $recording -and [string]$recording.status -eq "completed") { break }
            $recording = $null
        }
        catch {
            Write-Host "Recording query failed (attempt $attempt): $($_.Exception.Message)" -ForegroundColor Yellow
        }
        Start-Sleep -Seconds 5
    }
    if ($null -ne $recording) {
        $recordingSid = [string]$recording.sid
        $recordingDir = Join-Path $repoRoot "data/recordings"
        if (-not (Test-Path $recordingDir)) { $null = New-Item -ItemType Directory -Path $recordingDir -Force }
        $recordingFile = Join-Path $recordingDir "$callSid.wav"
        try {
            Save-TwilioRecording -RecordingSid $recordingSid -AccountSid $accountSid -AuthToken $authToken -ApiBaseUrl $twilioApiBaseUrl -OutFile $recordingFile
            Write-Host "Recording saved: $recordingFile" -ForegroundColor Green
        }
        catch {
            Write-Host "Recording download failed: $($_.Exception.Message)" -ForegroundColor Yellow
            $recordingFile = ""
        }
    }
    else {
        Write-Host "No completed recording found for this call." -ForegroundColor Yellow
    }
}

$bridgeResult = $syncState.LastResult
$transcript = ""
$attributes = @{}
$bridgeError = ""
if ($null -ne $bridgeResult) {
    $transcript = [string]$bridgeResult.Transcript
    $bridgeError = [string]$bridgeResult.BridgeError
    if ($null -ne $bridgeResult.ExtractedAttributes) { $attributes = $bridgeResult.ExtractedAttributes }
}
$prospectSpoke = ($transcript -match "(?m)^user:")

$outcome = Resolve-CallOutcome -FinalStatus $finalStatus -DurationSec $durationSec -ProspectSpoke $prospectSpoke -EarlyHangupMaxSec $earlyHangupMaxSec

# Early hang-up: respect the prospect's decision, block the number for the
# configured cooldown so it is never called again during that period.
$dncBlockedUntil = ""
if ($outcome -eq "early-hangup") {
    $dncReason = "early-hangup: call ended within $($earlyHangupMaxSec)s without prospect speech"
    $dncBlockedUntil = Add-DncEntry -DatabasePath $DatabasePath -Number $To -Reason $dncReason -CooldownDays $dncCooldownDays -CallSid $callSid
    Write-Host "Early hang-up detected. Number added to the do-not-call list for $dncCooldownDays day(s) (until $dncBlockedUntil)." -ForegroundColor Yellow
}

$notes = @()
if (-not [string]::IsNullOrWhiteSpace($callError)) { $notes += "Twilio error_code: $callError" }
if (-not [string]::IsNullOrWhiteSpace($bridgeError)) { $notes += "Bridge error: $bridgeError" }

$recordId = Add-CallRecord -DatabasePath $DatabasePath -Record @{
    callSid       = $callSid
    toNumber      = $To
    fromNumber    = $fromNumber
    startedAt     = $startedAt.ToString("o")
    endedAt       = $endedAt.ToString("o")
    durationSec   = $durationSec
    status        = $finalStatus
    outcome       = $outcome
    prospectSpoke = $prospectSpoke
    transcript    = $transcript
    attributes    = ($attributes | ConvertTo-Json -Depth 5 -Compress)
    notes         = ($notes -join "; ")
}

# --- Cleanup ------------------------------------------------------------------

try {
    if ($preWarmedWs.State -eq [System.Net.WebSockets.WebSocketState]::Open) {
        $preWarmedWs.CloseAsync([System.Net.WebSockets.WebSocketCloseStatus]::NormalClosure, "done", [System.Threading.CancellationToken]::None).GetAwaiter().GetResult()
    }
} catch { Write-Verbose "Best-effort step failed (ignored)." }
try { $preWarmedWs.Dispose() } catch { Write-Verbose "Best-effort step failed (ignored)." }
try { $listenerPs.Stop() } catch { Write-Verbose "Best-effort step failed (ignored)." }
try { $listenerPs.Dispose() } catch { Write-Verbose "Best-effort step failed (ignored)." }
try { $cts.Dispose() } catch { Write-Verbose "Best-effort step failed (ignored)." }
try { $syncState.Signal.Dispose() } catch { Write-Verbose "Best-effort step failed (ignored)." }

Write-Host "Call finished: outcome=$outcome status=$finalStatus duration=$($durationSec)s record=$recordId" -ForegroundColor Green

[pscustomobject]@{
    callSid     = $callSid
    to          = $To
    outcome     = $outcome
    status      = $finalStatus
    durationSec = $durationSec
    attributes  = $attributes
    transcript  = $transcript
    recordId    = $recordId
    recordingSid = $recordingSid
    recordingFile = $recordingFile
    dncBlockedUntil = $dncBlockedUntil
}
