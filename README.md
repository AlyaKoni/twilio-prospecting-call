# twilio-prospecting-call

![PitchCall — AI Prospecting Agent](media/hero.png)

**Autonomous AI prospecting agent: real outbound phone calls with natural real-time voice (Twilio Media Streams + OpenAI Realtime), structured outcomes in SQLite.**

Built for the [Twilio Voice AI Hackathon](https://twilio.devpost.com/) (Track 1: The Voice AI Agent). Extracted and rebuilt as a standalone open-source project from a production internal system during the hackathon submission period — see [CHANGELOG.md](CHANGELOG.md).

## What it does

- Places a real outbound call via Twilio and holds a natural, real-time voice conversation (speech-to-speech, no stitched STT → LLM → TTS pipeline).
- Discloses that it is an AI, qualifies interest, handles objections, and ends calls politely.
- Supports interruptions (barge-in) with debounce, so short backchannels like "hm-hm" don't cut the agent off.
- Extracts structured outcomes (interest, callback preference, next step, summary) via Realtime function tools and stores them in SQLite together with the transcript.

## Architecture

```
                        ┌────────────────────────────────────────────┐
                        │  Start-ProspectingCall.ps1 (supervisor)    │
                        │  config → dial → poll status               │
                        └───────────────┬────────────────────────────┘
                                        │ Twilio REST (Calls.json)
                                        ▼
┌──────────┐   PSTN    ┌────────────────────────┐  HTTPS /twiml   ┌──────────────────┐
│ Prospect │◄─────────►│ Twilio                 │────────────────►│ HTTP listener    │
│ (phone)  │  audio    │ <Connect><Stream>      │  WSS /conversation│ (runspace)      │
└──────────┘           └───────────┬────────────┘◄────────────────►│ RealtimeBridge   │
                                   │ Media Streams (PCMU 8 kHz)    └────────┬─────────┘
                                   │                                       │ WSS
                                   │                              ┌────────▼─────────┐
                                   │                              │ OpenAI Realtime  │
                                   │                              │ (gpt-realtime)   │
                                   │                              └──────────────────┘
                                   ▼
                        SQLite (calls)  ← outcomes, transcript
```

- Twilio fetches TwiML from `/twiml` (signature-verified) and opens a Media Streams WebSocket to `/conversation`.
- The bridge forwards G.711 µ-law audio both ways — Twilio and OpenAI Realtime both use `audio/pcmu`, so no transcoding is needed.
- Playback is tracked with Twilio `mark` events; barge-in cancels the OpenAI response, clears Twilio's queue and truncates the assistant item at the played position.
- The OpenAI WebSocket is **pre-warmed before dialing** so the greeting is ready the instant the call connects.

## Requirements

- PowerShell 7 (`pwsh`) on Linux, macOS or Windows
- A Twilio account with a voice-capable phone number
- An OpenAI API key with Realtime API access
- A public HTTPS endpoint that forwards to this host (reverse proxy such as nginx, or a tunnel for testing)
- `PSSQLite` module: `Install-Module PSSQLite -Scope CurrentUser`

## Setup

1. Copy `.env.example` to `.env` and fill in your values (or export environment variables).
2. `PUBLIC_BASE_URL` is the **public HTTPS endpoint that Twilio will call**. It does not need to point directly at this host — it can be any reverse proxy, load balancer or tunnel that routes to this host. Configure that proxy to forward to `LISTEN_PORT` on this host:
   - `POST /twiml` → `http://<this-host-ip>:3716/twiml`
   - `GET /conversation` (WebSocket upgrade) → `http://<this-host-ip>:3716/conversation`

   Use `127.0.0.1` as the target only when the proxy runs on the same host; otherwise use this host's IP or hostname. The public port and `LISTEN_PORT` **do not need to match** — e.g. the proxy can serve `https://calls.example.com:3715` (public, TLS) and forward to port `3716` internally. Twilio signs requests against the **public** URL exactly as configured in `PUBLIC_BASE_URL` (scheme, host, port, path); signature validation accepts the with/without-port variants.
3. Adjust `instructions/prospecting.md` to your use case. Attribute definitions live in the ```json block inside the instructions file.

## Usage

```powershell
# Validate configuration without dialing
pwsh -File src/Start-ProspectingCall.ps1 -To "+15551234567" -DryRun:$true

# Place a prospecting call
pwsh -File src/Start-ProspectingCall.ps1 -To "+15551234567"

# Place a call and record it (WAV downloaded to data/recordings/ after the call).
# Only record with the prospect's consent and follow local law; the agent
# discloses its AI nature, but recording consent is the operator's duty.
pwsh -File src/Start-ProspectingCall.ps1 -To "+15551234567" -Record:$true
```

Each call returns an object with `callSid`, `outcome` (`connected`, `no-answer`, `busy`, `failed`, `canceled`), `durationSec`, extracted `attributes` and `transcript`, and persists a record in `data/calls.db`.

## Reporting

`src/Get-CallReport.ps1` aggregates the SQLite call store into a daily report: calls per day, talk time, outcome counts, interest distribution (from the extracted attributes), short calls without prospect speech, and **estimated cost** (Twilio + OpenAI Realtime) per call and per interested prospect.

```powershell
# Object output (last 30 days)
pwsh -File src/Get-CallReport.ps1

# Markdown report (e.g. for documentation/screenshots), last 7 days
pwsh -File src/Get-CallReport.ps1 -Days 7 -AsMarkdown

# Machine-readable JSON
pwsh -File src/Get-CallReport.ps1 -AsJson
```

Cost rates are estimates in USD per billed minute and configurable via parameters or environment variables (`TWILIO_COST_PER_MIN_USD`, `OPENAI_REALTIME_COST_PER_MIN_USD`; defaults 0.014 and 0.30). Set them to match your account, region and model.

## Prospect respect: early hang-up detection and do-not-call cooldown

The agent respects a prospect's decision to end the conversation:

- If a call ends within `EARLY_HANGUP_MAX_SEC` seconds (default 12) **without the prospect ever speaking** — e.g. someone hangs up right after the AI greeting — the outcome is classified as `early-hangup`.
- The number is then added to a **do-not-call list** (SQLite table `do_not_call`) with a cooldown of `DNC_COOLDOWN_DAYS` days (default 30).
- Before every dial, the target number is checked against the list. While the cooldown is active, **no call is placed**; the script returns `outcome=do-not-call` with the block reason and expiry. After the cooldown expires, the number can be called again.
- The call report shows early hang-ups per day and the number of active do-not-call entries.

This keeps the agent from pestering people who clearly don't want to talk to an AI — a product feature, not a footnote.

## Hosted judge demo

A public web form lets anyone (including hackathon judges) request a live call from the agent:

1. Open the PitchCall demo page: **https://alyaconsulting.ch/Solutions/PitchCall** — enter a phone number and consent to the automated call.
2. The request is queued in an Azure Table; a worker on our host picks it up and starts `src/Start-ProspectingCall.ps1` with your number — the exact code in this repository.
3. The agent calls you from +41 44 505 62 92 (Switzerland).

Notes:

- **It can take up to 7 minutes for the call to arrive.** The phone line is shared with other live demos; requests are queued and served first-in-first-out, and the worker waits until no other call is active.
- Supported countries (Twilio geo permissions): US/Canada, UK, Germany, France, Switzerland, Australia, Japan, India, Brazil, Israel.
- Abuse protection: per-IP and per-number rate limits, Twilio number lookup, duplicate-request cleanup, daily call cap.
- The hosted demo is live; the quickstart above runs the same agent on your own infrastructure.

## Compliance notes

Automated outbound calling is regulated. This project is built consent-first:

- Only call numbers you are legally allowed to call (opt-in / existing business relationship where required).
- The agent discloses that it is an AI at the start of every call.
- Call recording is **off** by default. Enable it per call with `-Record:$true` only with the prospect's consent; inform the prospect and follow local law.
- You are responsible for telecom and privacy compliance in your jurisdiction (e.g. Swiss UWG / EU GDPR / US TCPA).

## Project structure

```
src/Start-ProspectingCall.ps1   Entry point: dial, supervise, classify, persist
src/lib/TwilioClient.ps1        Twilio REST + signature verification
src/lib/RealtimeBridge.ps1      Media Streams ↔ OpenAI Realtime bridge
src/lib/ConversationTools.ps1   Attribute tools, validation, transcripts
src/lib/CallStore.ps1           SQLite store for calls and transcripts
instructions/prospecting.md     Agent instructions + attribute schema
```

## License

MIT — see [LICENSE](LICENSE).
