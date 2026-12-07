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
