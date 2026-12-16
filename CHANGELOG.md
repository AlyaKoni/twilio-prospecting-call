# Changelog

All notable changes during the Twilio Voice AI Hackathon submission period
(Dec 1, 2026 – Jan 25, 2027) are documented here. This project was extracted
and rebuilt as a standalone open-source instance from a production internal
system; the internal system remains separate and unchanged.

## 0.1.0 — 2026-12-07

### Added
- Initial public extraction: standalone outbound prospecting call agent.
  - Twilio REST client with webhook signature verification (`src/lib/TwilioClient.ps1`).
  - Twilio Media Streams ↔ OpenAI Realtime bridge (`src/lib/RealtimeBridge.ps1`):
    PCMU pass-through, greeting gate with rolling audio buffer, barge-in with
    debounce, playback tracking via Twilio marks, silence timeout, max-runtime
    warning + forced farewell, graceful drain, `semantic_vad` with `server_vad`
    fallback, OpenAI connection pre-warming.
  - Structured outcome extraction via Realtime function tools
    (`save_conversation_attribute`, `end_call`) with validation and dedup
    (`src/lib/ConversationTools.ps1`).
  - SQLite persistence for calls and transcripts (`src/lib/CallStore.ps1`).
  - English agent instructions with attribute schema (`instructions/prospecting.md`).
  - Entry point with supervisor loop and outcome classification
    (`src/Start-ProspectingCall.ps1`), configuration via environment variables.

### Changed
- Rebuilt as a lean single-conversation flow: the multi-action scenario engine,
  Gather/TwiML fallbacks and internal workspace integrations of the original
  system are intentionally not part of this public instance.
- All code, comments, documentation and instructions translated to English.

## 0.2.0 — 2026-12-07

### Added
- Call recording support: `-Record:$true` on `Start-ProspectingCall.ps1` enables
  Twilio call recording; after the call the completed recording is queried
  (with retry) and downloaded as WAV to `data/recordings/<CallSid>.wav`.
  Recording metadata (`recordingSid`, `recordingFile`) is part of the result.
- Twilio client: `Get-TwilioCallRecordings`, `Save-TwilioRecording`.

### Fixed
- Supervisor crash on first log-mirror iteration: the loop variable `$record`
  collided case-insensitively with the typed `[bool]$Record` parameter,
  causing an InformationRecord-to-Boolean conversion error. Renamed to
  `$infoRecord`.

## 0.3.0 — 2026-12-15

### Added
- Call and cost reporting (`src/Get-CallReport.ps1`): daily aggregation of calls,
  talk time, outcome counts, interest distribution from extracted attributes,
  short-call metric (connected <=12s without prospect speech), and estimated
  cost (Twilio + OpenAI Realtime) per connected call and per interested
  prospect. Output as object, Markdown (`-AsMarkdown`) or JSON (`-AsJson`).
  Cost rates configurable via parameters or `TWILIO_COST_PER_MIN_USD` /
  `OPENAI_REALTIME_COST_PER_MIN_USD` (documented estimates).
- Smoke tests for the report (aggregation, wrapped interest extraction, cost
  math, Markdown rendering); suite now 24 checks.

## 0.4.0 — 2026-12-16

### Added
- Prospect-respect feature: early hang-up detection and do-not-call cooldown.
  - Calls ending within `EARLY_HANGUP_MAX_SEC` (default 12s) without prospect
    speech are classified as `early-hangup` (`Resolve-CallOutcome` in
    `src/lib/CallStore.ps1`).
  - Do-not-call list in SQLite (`do_not_call` table): `Initialize-DncStore`,
    `Add-DncEntry`, `Get-DncBlock`, `Get-DncList`. Early hang-ups block the
    number for `DNC_COOLDOWN_DAYS` (default 30); the entry script checks the
    list before dialing and returns `outcome=do-not-call` (no call placed)
    while the cooldown is active.
  - Call report: early hang-up column/count and active do-not-call count.
  - Smoke tests for classification, DNC block/expiry/replace and report
    integration; suite now 40 checks.

## Planned (developed step by step within the submission period)

- Prospect-respect feature: early hang-up detection (call ends shortly after
  the greeting without prospect speech) with a do-not-call list and cooldown,
  so rejected prospects are never called again during the cooldown.
  **Done in 0.4.0.**
- Reporting: calls per day, durations, outcome counts and estimated cost.
  **Done in 0.3.0** (`Get-CallReport.ps1`).
- Test campaign with documented results (also source material for the demo video).
- Judge demo mode: outbound trigger to a judge-provided number. **In development:**
  public website form (PitchCall page) → Azure Table queue `homepagepitchcalldemo` →
  worker starts this agent (`Start-ProspectingCall.ps1`). Queueing with busy-line
  handling (shared number, up to 7 minutes wait), country whitelist matching our
  Twilio geo permissions, rate limits and number lookup. See README «Hosted judge demo».
- Stability and cost tuning based on test campaign findings.
- Architecture diagram and demo video (< 3 min, real end-to-end call).
