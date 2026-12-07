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

## Planned (developed step by step within the submission period)

- Prospect-respect feature: early hang-up detection (call ends shortly after
  the greeting without prospect speech) with a do-not-call list and cooldown,
  so rejected prospects are never called again during the cooldown.
- Reporting: calls per day, durations, outcome counts and estimated cost.
- Test campaign with documented results (also source material for the demo video).
- Judge demo mode: outbound trigger to a judge-provided number.
- Stability and cost tuning based on test campaign findings.
- Architecture diagram and demo video (< 3 min, real end-to-end call).
