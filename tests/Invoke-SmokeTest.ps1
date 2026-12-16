# Invoke-SmokeTest.ps1
# Offline smoke tests: no network, no real calls. Validates attribute parsing,
# value validation, the SQLite store and Twilio signature verification.
#
# Usage: pwsh -File tests/Invoke-SmokeTest.ps1
# Part of twilio-prospecting-call (MIT License).

[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"
$repoRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $repoRoot "src/lib/ConversationTools.ps1")
. (Join-Path $repoRoot "src/lib/CallStore.ps1")

$failures = [System.Collections.Generic.List[string]]::new()
function Assert-True {
    param([bool]$Condition, [string]$Name)
    if ($Condition) { Write-Host "PASS: $Name" -ForegroundColor Green }
    else { Write-Host "FAIL: $Name" -ForegroundColor Red; $failures.Add($Name) }
}

# 1. Attribute definitions from instructions
$instructions = Get-Content (Join-Path $repoRoot "instructions/prospecting.md") -Raw
$parsed = Get-ConversationAttributeDefinitions -Instructions $instructions
Assert-True ($parsed.Found) "instructions contain attribute definitions"
Assert-True (@($parsed.Attributes).Count -eq 4) "four attributes parsed"
$interest = @($parsed.Attributes) | Where-Object { $_.name -eq "interest" } | Select-Object -First 1
Assert-True ($null -ne $interest -and @($interest.enum).Count -eq 5) "interest enum parsed"

# 2. Attribute tool definition
$tool = New-ConversationAttributeTool -AttributeDefinitions $parsed.Attributes
Assert-True ($null -ne $tool -and $tool.name -eq "save_conversation_attribute") "attribute tool built"

# 3. Value validation
$boolDef = @{ type = "boolean"; enum = @() }
Assert-True ((Convert-ConversationAttributeValue -Definition $boolDef -Value "yes") -eq $true) "boolean yes -> true"
Assert-True ((Convert-ConversationAttributeValue -Definition $boolDef -Value "no") -eq $false) "boolean no -> false"
Assert-True ($null -eq (Convert-ConversationAttributeValue -Definition $boolDef -Value "maybe")) "boolean maybe -> null"
Assert-True ((Convert-ConversationAttributeValue -Definition $interest -Value "INTERESTED") -eq "interested") "enum case-insensitive match"
Assert-True ($null -eq (Convert-ConversationAttributeValue -Definition $interest -Value "bogus")) "enum invalid -> null"

# 4. SQLite store
$dbPath = Join-Path ([System.IO.Path]::GetTempPath()) "pitchcall-smoke-$([guid]::NewGuid().ToString("N")).db"
try {
    Initialize-CallStore -DatabasePath $dbPath
    $recordId = Add-CallRecord -DatabasePath $dbPath -Record @{
        callSid = "CA_smoke"; toNumber = "+15551234567"; fromNumber = "+15550000000"
        startedAt = (Get-Date).ToString("o"); endedAt = (Get-Date).ToString("o")
        durationSec = 42; status = "completed"; outcome = "connected"
        prospectSpoke = $true; transcript = "user: Hello"; attributes = "{}"
        notes = ""
    }
    Assert-True ($recordId -gt 0) "call record inserted"
}
finally {
    Remove-Item $dbPath -ErrorAction SilentlyContinue
}

# 5. Twilio signature verification (known-answer test)
. (Join-Path $repoRoot "src/lib/TwilioClient.ps1")
$sigUrl = "https://example.com/twiml"
$sigFields = @{ CallSid = "CA123"; From = "+15550000000" }
$token = "testtoken"
$builder = [System.Text.StringBuilder]::new()
$null = $builder.Append($sigUrl)
foreach ($key in @($sigFields.Keys | Sort-Object)) { $null = $builder.Append($key); $null = $builder.Append($sigFields[$key]) }
$hmac = [System.Security.Cryptography.HMACSHA1]::new([System.Text.Encoding]::UTF8.GetBytes($token))
$expectedSig = [System.Convert]::ToBase64String($hmac.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($builder.ToString())))
$hmac.Dispose()
Assert-True (Test-TwilioRequestSignature -Url $sigUrl -FormFields $sigFields -Signature $expectedSig -AuthToken $token) "valid signature accepted"
Assert-True (-not (Test-TwilioRequestSignature -Url $sigUrl -FormFields $sigFields -Signature "bad" -AuthToken $token)) "invalid signature rejected"

# 6. Signed-URL variants (Twilio may sign with/without explicit port)
function Get-KnownAnswerSignature {
    param([string]$ForUrl, [hashtable]$Fields, [string]$Token)
    $sb = [System.Text.StringBuilder]::new()
    $null = $sb.Append($ForUrl)
    $keys = [string[]]@($Fields.Keys)
    [Array]::Sort($keys, [System.StringComparer]::Ordinal)
    foreach ($k in $keys) { $null = $sb.Append($k); $null = $sb.Append($Fields[$k]) }
    $h = [System.Security.Cryptography.HMACSHA1]::new([System.Text.Encoding]::UTF8.GetBytes($Token))
    try { return [System.Convert]::ToBase64String($h.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($sb.ToString()))) }
    finally { $h.Dispose() }
}
$portUrl = "https://example.com:3715/twiml"
$noPortSig = Get-KnownAnswerSignature -ForUrl "https://example.com/twiml" -Fields $sigFields -Token $token
Assert-True (Test-TwilioRequestSignature -Url $portUrl -FormFields $sigFields -Signature $noPortSig -AuthToken $token) "signature without port accepted for non-default-port URL"
$defaultPortSig = Get-KnownAnswerSignature -ForUrl "https://example.com:443/twiml" -Fields $sigFields -Token $token
Assert-True (Test-TwilioRequestSignature -Url $sigUrl -FormFields $sigFields -Signature $defaultPortSig -AuthToken $token) "signature with explicit default port accepted"

# 7. Call report (aggregation, interest extraction, cost estimation, markdown)
$reportScript = Join-Path $repoRoot "src/Get-CallReport.ps1"
$dbReport = Join-Path ([System.IO.Path]::GetTempPath()) "pitchcall-report-$([guid]::NewGuid().ToString("N")).db"
try {
    Initialize-CallStore -DatabasePath $dbReport
    $nowIso = (Get-Date).ToString("o")
    $null = Add-CallRecord -DatabasePath $dbReport -Record @{
        callSid = "CA_r1"; toNumber = "+15551234567"; fromNumber = "+15550000000"
        startedAt = $nowIso; endedAt = $nowIso; durationSec = 42; status = "completed"
        outcome = "connected"; prospectSpoke = $true; transcript = "user: Yes"
        attributes = '{"interest":{"value":"interested","timestamp":"2026-12-15T00:00:00Z"}}'; notes = ""
    }
    $null = Add-CallRecord -DatabasePath $dbReport -Record @{
        callSid = "CA_r2"; toNumber = "+15551234568"; fromNumber = "+15550000000"
        startedAt = $nowIso; endedAt = $nowIso; durationSec = 8; status = "completed"
        outcome = "connected"; prospectSpoke = $false; transcript = ""; attributes = "{}"; notes = ""
    }
    $null = Add-CallRecord -DatabasePath $dbReport -Record @{
        callSid = "CA_r3"; toNumber = "+15551234569"; fromNumber = "+15550000000"
        startedAt = $nowIso; endedAt = $nowIso; durationSec = 0; status = "no-answer"
        outcome = "no-answer"; prospectSpoke = $false; transcript = ""; attributes = ""; notes = ""
    }
    $null = Add-CallRecord -DatabasePath $dbReport -Record @{
        callSid = "CA_r4"; toNumber = "+15551234570"; fromNumber = "+15550000000"
        startedAt = $nowIso; endedAt = $nowIso; durationSec = 8; status = "completed"
        outcome = "early-hangup"; prospectSpoke = $false; transcript = ""; attributes = "{}"; notes = ""
    }
    Initialize-DncStore -DatabasePath $dbReport
    $null = Add-DncEntry -DatabasePath $dbReport -Number "+15551234570" -Reason "early-hangup test" -CooldownDays 30 -CallSid "CA_r4"
    $reportJson = (& pwsh -NoLogo -NoProfile -File $reportScript -DatabasePath $dbReport -Days 30 -AsJson -TwilioCostPerMinUsd 0.01 -OpenAiCostPerMinUsd 0.29) -join ""
    $reportObj = $reportJson | ConvertFrom-Json
    Assert-True ($reportObj.Totals.calls -eq 4) "report totals calls = 4"
    Assert-True ($reportObj.Totals.connected -eq 2) "report connected = 2"
    Assert-True ($reportObj.Totals.earlyHangups -eq 1) "report early hang-ups = 1"
    Assert-True ($reportObj.Totals.shortNoSpeech -eq 1) "report short-no-speech = 1"
    Assert-True ($reportObj.Totals.totalDurationSec -eq 58) "report talk time = 58s"
    Assert-True ($reportObj.Totals.costUsd -eq 0.29) "report estimated cost = 0.29 USD (58s at 0.30/min)"
    Assert-True ($reportObj.Totals.costPerInterestedUsd -eq 0.29) "report cost per interested = 0.29 USD"
    Assert-True ($reportObj.Interest.interested -eq 1) "report interest extraction (wrapped value)"
    Assert-True ($reportObj.BlockedNumbers -eq 1) "report do-not-call count = 1"
    Assert-True (@($reportObj.Daily).Count -eq 1) "report daily grouping"
    $reportMd = & pwsh -NoLogo -NoProfile -File $reportScript -DatabasePath $dbReport -Days 30 -AsMarkdown -TwilioCostPerMinUsd 0.01 -OpenAiCostPerMinUsd 0.29
    Assert-True (([string]$reportMd) -match "\| Day \| Calls \|") "report markdown table rendered"
    Assert-True (([string]$reportMd) -match "4 calls, 2 connected") "report markdown totals rendered"
    Assert-True (([string]$reportMd) -match "Do-not-call list:\*\* 1") "report markdown DNC line rendered"
}
finally {
    Remove-Item $dbReport -ErrorAction SilentlyContinue
}

# 8. Outcome classification (early hang-up detection)
Assert-True ((Resolve-CallOutcome -FinalStatus "completed" -DurationSec 8 -ProspectSpoke $false) -eq "early-hangup") "early hang-up classified (8s, no speech)"
Assert-True ((Resolve-CallOutcome -FinalStatus "completed" -DurationSec 8 -ProspectSpoke $true) -eq "connected") "short call with speech stays connected"
Assert-True ((Resolve-CallOutcome -FinalStatus "completed" -DurationSec 60 -ProspectSpoke $false) -eq "connected") "long silent call stays connected"
Assert-True ((Resolve-CallOutcome -FinalStatus "completed" -DurationSec 12 -ProspectSpoke $false) -eq "early-hangup") "threshold is inclusive (12s)"
Assert-True ((Resolve-CallOutcome -FinalStatus "failed" -DurationSec 5 -ProspectSpoke $false) -eq "failed") "failed status wins over early hang-up"
Assert-True ((Resolve-CallOutcome -FinalStatus "no-answer" -DurationSec 0 -ProspectSpoke $false) -eq "no-answer") "no-answer preserved"

# 9. Do-not-call store (block, expiry, replace, active list)
$dbDnc = Join-Path ([System.IO.Path]::GetTempPath()) "pitchcall-dnc-$([guid]::NewGuid().ToString("N")).db"
try {
    Initialize-CallStore -DatabasePath $dbDnc
    Initialize-DncStore -DatabasePath $dbDnc
    $dncUntil = Add-DncEntry -DatabasePath $dbDnc -Number "+15551234567" -Reason "early-hangup test" -CooldownDays 30 -CallSid "CA_dnc"
    Assert-True (-not [string]::IsNullOrWhiteSpace($dncUntil)) "DNC entry returns blockedUntil"
    $block = Get-DncBlock -DatabasePath $dbDnc -Number "+15551234567"
    Assert-True ($null -ne $block -and $block.reason -eq "early-hangup test") "DNC block active with reason"
    Assert-True (@(Get-DncList -DatabasePath $dbDnc).Count -eq 1) "DNC active list = 1"
    $null = Add-DncEntry -DatabasePath $dbDnc -Number "+15559999999" -Reason "expired test" -CooldownDays 0
    Assert-True ($null -eq (Get-DncBlock -DatabasePath $dbDnc -Number "+15559999999")) "expired cooldown not blocking"
    Assert-True (@(Get-DncList -DatabasePath $dbDnc).Count -eq 1) "expired entry excluded from active list"
    $null = Add-DncEntry -DatabasePath $dbDnc -Number "+15551234567" -Reason "updated reason" -CooldownDays 30
    $block2 = Get-DncBlock -DatabasePath $dbDnc -Number "+15551234567"
    Assert-True ($block2.reason -eq "updated reason") "DNC entry replaced on re-block"
    Assert-True ($null -eq (Get-DncBlock -DatabasePath $dbDnc -Number "+15550000000")) "unknown number not blocked"
}
finally {
    Remove-Item $dbDnc -ErrorAction SilentlyContinue
}

if ($failures.Count -gt 0) {
    Write-Host "$($failures.Count) smoke test(s) FAILED." -ForegroundColor Red
    exit 1
}
Write-Host "All smoke tests passed." -ForegroundColor Green
