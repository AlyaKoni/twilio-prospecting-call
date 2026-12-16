# CallStore.ps1
# SQLite persistence for call outcomes and transcripts.
# Requires the PSSQLite module (Install-Module PSSQLite -Scope CurrentUser).
# Part of twilio-prospecting-call (MIT License).

function Initialize-CallStore {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$DatabasePath
    )

    if (-not (Get-Module -ListAvailable -Name PSSQLite)) {
        throw "PSSQLite module is missing. Install it with: Install-Module PSSQLite -Scope CurrentUser"
    }
    Import-Module PSSQLite

    $directory = Split-Path -Parent $DatabasePath
    if (-not [string]::IsNullOrWhiteSpace($directory) -and -not (Test-Path $directory)) {
        $null = New-Item -ItemType Directory -Path $directory -Force
    }

    $schema = @"
CREATE TABLE IF NOT EXISTS calls (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    callSid TEXT,
    toNumber TEXT NOT NULL,
    fromNumber TEXT,
    startedAt TEXT,
    endedAt TEXT,
    durationSec INTEGER DEFAULT 0,
    status TEXT,
    outcome TEXT,
    prospectSpoke INTEGER DEFAULT 0,
    transcript TEXT,
    attributes TEXT,
    notes TEXT
);
CREATE INDEX IF NOT EXISTS idx_calls_toNumber ON calls (toNumber);
CREATE INDEX IF NOT EXISTS idx_calls_startedAt ON calls (startedAt);
"@
    Invoke-SqliteQuery -DataSource $DatabasePath -Query $schema
}

function Add-CallRecord {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$DatabasePath,
        [Parameter(Mandatory = $true)][hashtable]$Record
    )

    $query = @"
INSERT INTO calls (callSid, toNumber, fromNumber, startedAt, endedAt, durationSec, status, outcome, prospectSpoke, transcript, attributes, notes)
VALUES (@callSid, @toNumber, @fromNumber, @startedAt, @endedAt, @durationSec, @status, @outcome, @prospectSpoke, @transcript, @attributes, @notes);
SELECT last_insert_rowid() AS id;
"@
    $parameters = @{
        callSid       = [string]$Record.callSid
        toNumber      = [string]$Record.toNumber
        fromNumber    = [string]$Record.fromNumber
        startedAt     = [string]$Record.startedAt
        endedAt       = [string]$Record.endedAt
        durationSec   = [int]$Record.durationSec
        status        = [string]$Record.status
        outcome       = [string]$Record.outcome
        prospectSpoke = if ([bool]$Record.prospectSpoke) { 1 } else { 0 }
        transcript    = [string]$Record.transcript
        attributes    = [string]$Record.attributes
        notes         = [string]$Record.notes
    }
    $result = Invoke-SqliteQuery -DataSource $DatabasePath -Query $query -SqlParameters $parameters
    return [int]$result.id
}

# --- Do-not-call list (prospect respect) --------------------------------------
# Numbers that hung up right after the greeting (early hang-up) are blocked
# for a configurable cooldown. Stored in the same SQLite database.

function Initialize-DncStore {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$DatabasePath
    )

    if (-not (Get-Module -ListAvailable -Name PSSQLite)) {
        throw "PSSQLite module is missing. Install it with: Install-Module PSSQLite -Scope CurrentUser"
    }
    Import-Module PSSQLite

    $schema = @"
CREATE TABLE IF NOT EXISTS do_not_call (
    number TEXT PRIMARY KEY,
    reason TEXT,
    callSid TEXT,
    blockedAt TEXT,
    blockedUntil TEXT
);
"@
    Invoke-SqliteQuery -DataSource $DatabasePath -Query $schema
}

function Add-DncEntry {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$DatabasePath,
        [Parameter(Mandatory = $true)][string]$Number,
        [Parameter(Mandatory = $true)][string]$Reason,
        [Parameter(Mandatory = $false)][int]$CooldownDays = 30,
        [Parameter(Mandatory = $false)][string]$CallSid = ""
    )

    $blockedAt = Get-Date
    $blockedUntil = $blockedAt.AddDays($CooldownDays)
    $query = @"
INSERT OR REPLACE INTO do_not_call (number, reason, callSid, blockedAt, blockedUntil)
VALUES (@number, @reason, @callSid, @blockedAt, @blockedUntil);
"@
    $parameters = @{
        number       = $Number
        reason       = $Reason
        callSid      = $CallSid
        blockedAt    = $blockedAt.ToString("o")
        blockedUntil = $blockedUntil.ToString("o")
    }
    Invoke-SqliteQuery -DataSource $DatabasePath -Query $query -SqlParameters $parameters
    return $blockedUntil.ToString("o")
}

function Get-DncBlock {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$DatabasePath,
        [Parameter(Mandatory = $true)][string]$Number
    )

    $query = "SELECT number, reason, callSid, blockedAt, blockedUntil FROM do_not_call WHERE number = @number"
    $entry = Invoke-SqliteQuery -DataSource $DatabasePath -Query $query -SqlParameters @{ number = $Number } | Select-Object -First 1
    if ($null -eq $entry) { return $null }
    $until = [datetimeoffset]::MinValue
    $untilText = [string]$entry.blockedUntil
    if ([string]::IsNullOrWhiteSpace($untilText) -or -not [datetimeoffset]::TryParse($untilText, [ref]$until)) { return $null }
    if ($until.LocalDateTime -le (Get-Date)) { return $null }  # cooldown expired
    return $entry
}

function Get-DncList {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$DatabasePath
    )

    $rows = @(Invoke-SqliteQuery -DataSource $DatabasePath -Query "SELECT number, reason, callSid, blockedAt, blockedUntil FROM do_not_call")
    $now = Get-Date
    $active = New-Object System.Collections.Generic.List[object]
    foreach ($dncRow in $rows) {
        $until = [datetimeoffset]::MinValue
        $untilText = [string]$dncRow.blockedUntil
        if (-not [string]::IsNullOrWhiteSpace($untilText) -and [datetimeoffset]::TryParse($untilText, [ref]$until)) {
            if ($until.LocalDateTime -gt $now) { $active.Add($dncRow) }
        }
    }
    return $active.ToArray()
}

# --- Outcome classification ----------------------------------------------------

function Resolve-CallOutcome {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$FinalStatus,
        [Parameter(Mandatory = $true)][int]$DurationSec,
        [Parameter(Mandatory = $true)][bool]$ProspectSpoke,
        [Parameter(Mandatory = $false)][int]$EarlyHangupMaxSec = 12
    )

    switch ($FinalStatus) {
        "failed"    { return "failed" }
        "busy"      { return "busy" }
        "no-answer" { return "no-answer" }
        "canceled"  { return "canceled" }
    }
    # Early hang-up: the call ended within the threshold and the prospect
    # never spoke (e.g. hung up right after the AI greeting).
    if ($DurationSec -le $EarlyHangupMaxSec -and -not $ProspectSpoke) {
        return "early-hangup"
    }
    return "connected"
}
