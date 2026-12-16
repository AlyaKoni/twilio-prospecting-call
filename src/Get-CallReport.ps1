# Get-CallReport.ps1
# Reporting: calls per day, talk time, outcome and interest distribution,
# and estimated cost (Twilio + OpenAI Realtime) per call and per outcome.
#
# Usage:
#   pwsh -File src/Get-CallReport.ps1
#   pwsh -File src/Get-CallReport.ps1 -Days 7 -AsMarkdown
#   pwsh -File src/Get-CallReport.ps1 -AsJson   (machine-readable output)
#   pwsh -File src/Get-CallReport.ps1 -TwilioCostPerMinUsd 0.014 -OpenAiCostPerMinUsd 0.30
#
# Cost rates are ESTIMATES (USD per billed minute). Override them via parameters
# or the environment variables TWILIO_COST_PER_MIN_USD and
# OPENAI_REALTIME_COST_PER_MIN_USD to match your account, region and model.
#
# Part of twilio-prospecting-call (MIT License).

[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)][string]$DatabasePath = "",
    [Parameter(Mandatory = $false)][int]$Days = 30,
    [Parameter(Mandatory = $false)][switch]$AsMarkdown,
    [Parameter(Mandatory = $false)][switch]$AsJson,
    [Parameter(Mandatory = $false)][double]$TwilioCostPerMinUsd = -1,
    [Parameter(Mandatory = $false)][double]$OpenAiCostPerMinUsd = -1
)

$ErrorActionPreference = "Stop"
$repoRoot = Split-Path -Parent $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($DatabasePath)) { $DatabasePath = Join-Path $repoRoot "data/calls.db" }

. (Join-Path $PSScriptRoot "lib/CallStore.ps1")

if (-not (Test-Path $DatabasePath)) {
    throw "Database not found: $DatabasePath. Place a call first (Start-ProspectingCall.ps1)."
}
if ($Days -lt 1) { throw "Days must be at least 1." }

# --- Cost rates: parameter > environment > documented default estimate ---
function Resolve-CostRate {
    param([double]$BoundValue, [string]$EnvName, [double]$Fallback)
    if ($BoundValue -ge 0) { return $BoundValue }
    $envText = [Environment]::GetEnvironmentVariable($EnvName)
    $envValue = 0.0
    if (-not [string]::IsNullOrWhiteSpace($envText) -and [double]::TryParse($envText, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$envValue)) {
        if ($envValue -ge 0) { return $envValue }
    }
    return $Fallback
}
$twilioRate = Resolve-CostRate -BoundValue $TwilioCostPerMinUsd -EnvName "TWILIO_COST_PER_MIN_USD" -Fallback 0.014
$openAiRate = Resolve-CostRate -BoundValue $OpenAiCostPerMinUsd -EnvName "OPENAI_REALTIME_COST_PER_MIN_USD" -Fallback 0.30
$combinedRatePerMin = $twilioRate + $openAiRate

# --- StrictMode-safe helpers ---
function Get-PropertyValue {
    param($InputObject, [string]$Name, $Default = $null)
    if ($null -eq $InputObject) { return $Default }
    $prop = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $prop -or $null -eq $prop.Value) { return $Default }
    return $prop.Value
}

function Get-InterestValue {
    param([string]$AttributesJson)
    if ([string]::IsNullOrWhiteSpace($AttributesJson)) { return "unknown" }
    try {
        $attrs = $AttributesJson | ConvertFrom-Json
        $interest = Get-PropertyValue -InputObject $attrs -Name "interest"
        if ($null -eq $interest) { return "unknown" }
        # Attributes may be stored as { value, timestamp } objects or plain values.
        $wrapped = Get-PropertyValue -InputObject $interest -Name "value"
        if ($null -ne $wrapped) { return ([string]$wrapped).ToLowerInvariant() }
        return ([string]$interest).ToLowerInvariant()
    }
    catch { return "unknown" }
}

# --- Load and filter calls ---
$since = (Get-Date).AddDays(-$Days)
$allRows = @(Invoke-SqliteQuery -DataSource $DatabasePath -Query "SELECT id, callSid, toNumber, startedAt, durationSec, status, outcome, prospectSpoke, attributes FROM calls")
$rows = New-Object System.Collections.Generic.List[object]
$skippedNoDate = 0
foreach ($callRow in $allRows) {
    $startedText = [string](Get-PropertyValue -InputObject $callRow -Name "startedAt" -Default "")
    $startedAt = [datetimeoffset]::MinValue
    if ([string]::IsNullOrWhiteSpace($startedText) -or -not [datetimeoffset]::TryParse($startedText, [ref]$startedAt)) {
        $skippedNoDate++
        continue
    }
    if ($startedAt.LocalDateTime -lt $since) { continue }
    $rows.Add([pscustomobject]@{
        day         = $startedAt.LocalDateTime.ToString("yyyy-MM-dd")
        outcome     = ([string](Get-PropertyValue -InputObject $callRow -Name "outcome" -Default "unknown")).ToLowerInvariant()
        durationSec = [int](Get-PropertyValue -InputObject $callRow -Name "durationSec" -Default 0)
        spoke       = [int](Get-PropertyValue -InputObject $callRow -Name "prospectSpoke" -Default 0) -eq 1
        interest    = Get-InterestValue -AttributesJson ([string](Get-PropertyValue -InputObject $callRow -Name "attributes" -Default ""))
    })
}

# --- Aggregate ---
$outcomeNames = @("connected", "no-answer", "busy", "failed", "canceled", "early-hangup")
$dailyMap = [ordered]@{}
$interestCounts = @{}
$totalCalls = 0; $totalConnected = 0; $totalDuration = 0; $shortNoSpeech = 0; $totalEarlyHangup = 0
foreach ($aggRow in $rows) {
    $totalCalls++
    $totalDuration += $aggRow.durationSec
    if ($aggRow.outcome -eq "connected") {
        $totalConnected++
        if ($aggRow.durationSec -le 12 -and -not $aggRow.spoke) { $shortNoSpeech++ }
    }
    if ($aggRow.outcome -eq "early-hangup") { $totalEarlyHangup++ }
    if (-not $interestCounts.ContainsKey($aggRow.interest)) { $interestCounts[$aggRow.interest] = 0 }
    $interestCounts[$aggRow.interest]++
    if (-not $dailyMap.Contains($aggRow.day)) {
        $dailyMap[$aggRow.day] = [ordered]@{ day = $aggRow.day; calls = 0; connected = 0; "early-hangup" = 0; "no-answer" = 0; busy = 0; failed = 0; canceled = 0; other = 0; totalDurationSec = 0; costUsd = 0.0 }
    }
    $dayEntry = $dailyMap[$aggRow.day]
    $dayEntry.calls++
    $dayEntry.totalDurationSec += $aggRow.durationSec
    if ($outcomeNames -contains $aggRow.outcome) { $dayEntry[$aggRow.outcome]++ } else { $dayEntry.other++ }
}
foreach ($dayKey in @($dailyMap.Keys)) {
    $dailyMap[$dayKey].costUsd = [math]::Round($dailyMap[$dayKey].totalDurationSec / 60.0 * $combinedRatePerMin, 2)
}
$daily = @($dailyMap.Values | ForEach-Object { [pscustomobject]$_ })

$totalCost = [math]::Round($totalDuration / 60.0 * $combinedRatePerMin, 2)
$avgConnected = if ($totalConnected -gt 0) { [math]::Round($totalDuration / $totalConnected, 1) } else { 0 }
$connectRate = if ($totalCalls -gt 0) { [math]::Round(100.0 * $totalConnected / $totalCalls, 1) } else { 0 }
$costPerConnected = if ($totalConnected -gt 0) { [math]::Round($totalCost / $totalConnected, 2) } else { 0 }
$interestedCount = 0
if ($interestCounts.ContainsKey("interested")) { $interestedCount = $interestCounts["interested"] }
$costPerInterested = if ($interestedCount -gt 0) { [math]::Round($totalCost / $interestedCount, 2) } else { $null }

$dncActive = @(Get-DncList -DatabasePath $DatabasePath)

$report = [pscustomobject]@{
    Since             = $since.ToString("yyyy-MM-dd")
    Days              = $Days
    Rates             = [pscustomobject]@{ twilioPerMinUsd = $twilioRate; openAiPerMinUsd = $openAiRate; note = "estimated, configurable" }
    Daily             = $daily
    Interest          = [pscustomobject]$interestCounts
    Totals            = [pscustomobject]@{
        calls                = $totalCalls
        connected            = $totalConnected
        earlyHangups         = $totalEarlyHangup
        shortNoSpeech        = $shortNoSpeech
        connectRatePct       = $connectRate
        totalDurationSec     = $totalDuration
        avgDurationSec       = $avgConnected
        costUsd              = $totalCost
        costPerConnectedUsd  = $costPerConnected
        costPerInterestedUsd = $costPerInterested
        skippedNoDate        = $skippedNoDate
    }
    BlockedNumbers    = $dncActive.Count
}

if ($AsJson -and $AsMarkdown) { throw "Use either -AsJson or -AsMarkdown, not both." }

if ($AsJson) {
    $report | ConvertTo-Json -Depth 6 -Compress
    return
}

if (-not $AsMarkdown) {
    $report
    return
}

# --- Markdown rendering (for reports/screenshots) ---
$lines = [System.Collections.Generic.List[string]]::new()
$lines.Add("# PitchCall report (last $($Days) day(s), since $($report.Since))")
$lines.Add("")
$lines.Add("| Day | Calls | Connected | Early hang-up | No answer | Busy | Failed | Canceled | Talk (s) | Est. cost (USD) |")
$lines.Add("|---|---|---|---|---|---|---|---|---|---|")
foreach ($dayRow in $daily) {
    $lines.Add("| $($dayRow.day) | $($dayRow.calls) | $($dayRow.connected) | $($dayRow.'early-hangup') | $($dayRow.'no-answer') | $($dayRow.busy) | $($dayRow.failed) | $($dayRow.canceled) | $($dayRow.totalDurationSec) | $($dayRow.costUsd) |")
}
$lines.Add("")
$totals = $report.Totals
$lines.Add("**Totals:** $($totals.calls) calls, $($totals.connected) connected ($($totals.connectRatePct)%), $($totals.earlyHangups) early hang-up(s), $($totals.totalDurationSec)s talk time, avg $($totals.avgDurationSec)s per connected call.")
$lines.Add("**Estimated cost:** $($totals.costUsd) USD total, $($totals.costPerConnectedUsd) USD per connected call$(if ($null -ne $totals.costPerInterestedUsd) { ", $($totals.costPerInterestedUsd) USD per interested prospect" }).")
$lines.Add("**Short calls without prospect speech (<=12s):** $($totals.shortNoSpeech)")
$lines.Add("**Do-not-call list:** $($report.BlockedNumbers) active number(s) in cooldown.")
$interestParts = @($interestCounts.GetEnumerator() | Sort-Object -Property Value -Descending | ForEach-Object { "$($_.Key): $($_.Value)" })
$lines.Add("**Interest distribution:** $(if ($interestParts.Count -gt 0) { $interestParts -join ', ' } else { 'n/a' })")
$lines.Add("")
$lines.Add("_Cost estimate: $($twilioRate) USD/min Twilio + $($openAiRate) USD/min OpenAI Realtime (configurable via TWILIO_COST_PER_MIN_USD / OPENAI_REALTIME_COST_PER_MIN_USD)._")
if ($skippedNoDate -gt 0) { $lines.Add("_Note: $($skippedNoDate) record(s) without a parseable startedAt were skipped._") }
($lines -join "`n")
