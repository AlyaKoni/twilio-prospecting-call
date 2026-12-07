# twilio-prospecting-call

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
```

Each call returns an object with `callSid`, `outcome` (`connected`, `no-answer`, `busy`, `failed`, `canceled`), `durationSec`, extracted `attributes` and `transcript`, and persists a record in `data/calls.db`.

## Compliance notes

Automated outbound calling is regulated. This project is built consent-first:

- Only call numbers you are legally allowed to call (opt-in / existing business relationship where required).
- The agent discloses that it is an AI at the start of every call.
- Call recording is **off** by default. If you enable recording, inform the prospect and follow local law.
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
