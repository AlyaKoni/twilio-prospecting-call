# RealtimeBridge.ps1
# Bridges a Twilio Media Streams WebSocket with an OpenAI Realtime session.
# Audio is G.711 mu-law 8 kHz on both sides (audio/pcmu), so no transcoding is
# needed. Handles greeting gating, barge-in with debounce, playback tracking
# via Twilio marks, silence timeout, max-runtime farewell, and graceful drain.
# Part of twilio-prospecting-call (MIT License).

function Send-WebSocketText {
    [CmdletBinding()]
    param(
        [System.Net.WebSockets.WebSocket]$WebSocket,
        [string]$Text,
        [System.Threading.CancellationToken]$CancellationToken
    )

    if ($null -eq $WebSocket -or $WebSocket.State -ne [System.Net.WebSockets.WebSocketState]::Open) {
        return $false
    }
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
    $segment = [System.ArraySegment[byte]]::new($bytes)
    $WebSocket.SendAsync($segment, [System.Net.WebSockets.WebSocketMessageType]::Text, $true, $CancellationToken).GetAwaiter().GetResult()
    return $true
}

function New-TurnDetectionConfig {
    [CmdletBinding()]
    param($Config)

    $bargeDetectionEnabled = $false
    if ($null -ne $Config -and $Config.ContainsKey("BargeDetection")) {
        $bargeDetectionEnabled = [bool]$Config.BargeDetection
    }

    $turnDetectionType = "semantic_vad"
    if ($null -ne $Config -and $Config.ContainsKey("TurnDetectionType") -and -not [string]::IsNullOrWhiteSpace([string]$Config.TurnDetectionType)) {
        $turnDetectionType = [string]$Config.TurnDetectionType
    }

    if ($turnDetectionType -eq "semantic_vad") {
        return @{
            type = "semantic_vad"
            interrupt_response = $bargeDetectionEnabled
            create_response = $true
        }
    }

    $threshold = 0.7
    $silenceDurationMs = 800
    $prefixPaddingMs = 300
    if ($null -ne $Config -and $Config.ContainsKey("ServerVadThreshold")) { $threshold = [double]$Config.ServerVadThreshold }
    if ($null -ne $Config -and $Config.ContainsKey("ServerVadSilenceDurationMs")) { $silenceDurationMs = [int]$Config.ServerVadSilenceDurationMs }
    if ($null -ne $Config -and $Config.ContainsKey("ServerVadPrefixPaddingMs")) { $prefixPaddingMs = [int]$Config.ServerVadPrefixPaddingMs }

    return @{
        type = "server_vad"
        interrupt_response = $bargeDetectionEnabled
        create_response = $true
        threshold = $threshold
        silence_duration_ms = $silenceDurationMs
        prefix_padding_ms = $prefixPaddingMs
    }
}

function Send-RealtimeSessionUpdate {
    [CmdletBinding()]
    param(
        [System.Net.WebSockets.WebSocket]$WebSocket,
        $Config,
        [System.Threading.CancellationToken]$CancellationToken
    )

    $realtimeTools = @(
        @{
            type        = "function"
            name        = "end_call"
            description = "Ends the call technically. Only call this tool after the complete farewell text has been spoken. After calling it, say nothing more."
            parameters  = @{
                type       = "object"
                properties = @{}
                required   = @()
            }
        }
    )
    $attributeTool = New-ConversationAttributeTool -AttributeDefinitions $Config.AttributeDefinitions
    if ($null -ne $attributeTool) { $realtimeTools += ,$attributeTool }

    $sessionEvent = @{
        type    = "session.update"
        session = @{
            type              = "realtime"
            model             = [string]$Config.Model
            instructions      = [string]$Config.Instructions
            output_modalities = @("audio")
            tool_choice       = "auto"
            tools             = $realtimeTools
            audio             = @{
                input = @{
                    format = @{ type = "audio/pcmu" }
                    transcription = @{
                        model = "gpt-live-transcribe"
                        language = [string]$Config.Language
                    }
                    turn_detection = New-TurnDetectionConfig -Config $Config
                }
                output = @{
                    format = @{ type = "audio/pcmu" }
                    voice = [string]$Config.Voice
                }
            }
        }
    }
    return Send-WebSocketText -WebSocket $WebSocket -Text ($sessionEvent | ConvertTo-Json -Depth 20 -Compress) -CancellationToken $CancellationToken
}

function Get-PcmuAudioDurationMs {
    [CmdletBinding()]
    param([string]$Base64Audio)

    if ([string]::IsNullOrWhiteSpace($Base64Audio)) { return 0 }
    try {
        $audioBytes = [Convert]::FromBase64String($Base64Audio)
        return [int][math]::Max(1, [math]::Round(($audioBytes.Length * 1000.0) / 8000.0))
    }
    catch { return 0 }
}

function Send-ClearAudio {
    [CmdletBinding()]
    param(
        [System.Net.WebSockets.WebSocket]$WebSocket,
        [string]$StreamSid,
        [System.Threading.CancellationToken]$CancellationToken
    )

    if ([string]::IsNullOrWhiteSpace($StreamSid)) { return $false }
    $clearEvent = @{ event = "clear"; streamSid = $StreamSid }
    return Send-WebSocketText -WebSocket $WebSocket -Text ($clearEvent | ConvertTo-Json -Depth 10 -Compress) -CancellationToken $CancellationToken
}

function Send-AudioMark {
    [CmdletBinding()]
    param(
        [System.Net.WebSockets.WebSocket]$WebSocket,
        [string]$StreamSid,
        [string]$MarkName,
        [System.Threading.CancellationToken]$CancellationToken
    )

    if ([string]::IsNullOrWhiteSpace($StreamSid) -or [string]::IsNullOrWhiteSpace($MarkName)) { return $false }
    $markEvent = @{ event = "mark"; streamSid = $StreamSid; mark = @{ name = $MarkName } }
    return Send-WebSocketText -WebSocket $WebSocket -Text ($markEvent | ConvertTo-Json -Depth 10 -Compress) -CancellationToken $CancellationToken
}

function Send-ConversationItemTruncate {
    [CmdletBinding()]
    param(
        [System.Net.WebSockets.WebSocket]$WebSocket,
        [string]$ItemId,
        [int]$ContentIndex,
        [int]$AudioEndMs,
        [System.Threading.CancellationToken]$CancellationToken
    )

    if ([string]::IsNullOrWhiteSpace($ItemId)) {
        return [pscustomobject]@{ sent = $false; eventId = $null }
    }
    if ($AudioEndMs -lt 0) { $AudioEndMs = 0 }
    $eventId = "truncate_$([guid]::NewGuid().ToString("N"))"
    $truncateEvent = @{
        type = "conversation.item.truncate"
        event_id = $eventId
        item_id = $ItemId
        content_index = $ContentIndex
        audio_end_ms = $AudioEndMs
    }
    $sent = Send-WebSocketText -WebSocket $WebSocket -Text ($truncateEvent | ConvertTo-Json -Depth 10 -Compress) -CancellationToken $CancellationToken
    return [pscustomobject]@{ sent = $sent; eventId = $eventId }
}

function Add-GatedAudioChunk {
    # Rolling buffer for inbound audio that arrives while input is gated
    # (greeting playback or assistant playback without barge detection).
    [CmdletBinding()]
    param(
        [System.Collections.Generic.Queue[object]]$Queue,
        [AllowEmptyString()][string]$Payload,
        [int]$BufferMs
    )

    if ([string]::IsNullOrWhiteSpace($Payload) -or $BufferMs -le 0) { return }
    $Queue.Enqueue(@{ At = [datetime]::Now; Payload = $Payload })
    while ($Queue.Count -gt 0) {
        $oldest = $Queue.Peek()
        if ((([datetime]::Now - [datetime]$oldest.At).TotalMilliseconds) -gt $BufferMs) { $null = $Queue.Dequeue() }
        else { break }
    }
}

function Send-GatedAudioFlush {
    # Flushes buffered inbound audio to OpenAI in order. Returns forwarded ms.
    [CmdletBinding()]
    param(
        [System.Collections.Generic.Queue[object]]$Queue,
        [System.Net.WebSockets.WebSocket]$WebSocket,
        [int]$BufferMs,
        [System.Threading.CancellationToken]$CancellationToken
    )

    $flushedBytes = 0
    while ($Queue.Count -gt 0) {
        $chunk = $Queue.Dequeue()
        $payload = [string]$chunk.Payload
        if (($BufferMs -gt 0) -and ((([datetime]::Now - [datetime]$chunk.At).TotalMilliseconds) -gt $BufferMs)) { continue }
        if ([string]::IsNullOrWhiteSpace($payload)) { continue }
        $appendEvent = @{ type = "input_audio_buffer.append"; audio = $payload }
        $null = Send-WebSocketText -WebSocket $WebSocket -Text ($appendEvent | ConvertTo-Json -Depth 10 -Compress) -CancellationToken $CancellationToken
        try { $flushedBytes += [Convert]::FromBase64String($payload).Length }
        catch { $flushedBytes += 160 }
    }
    return [int][math]::Floor($flushedBytes / 8)
}

function Invoke-RealtimeBridge {
    # Main bridge loop. Runs inside the listener runspace when Twilio opens the
    # /conversation WebSocket. On completion, transcript and extracted
    # attributes are written to SyncState and the completion signal is set.
    [CmdletBinding()]
    param(
        [System.Net.HttpListenerContext]$Context,
        $SyncState,
        [System.Threading.CancellationTokenSource]$Cts
    )

    $twilioWs = $null
    $openAiWs = $null
    $streamSid = $null
    $config = $SyncState.ConversationConfig
    $bridgeError = ""

    try {
        $webSocketContext = $Context.AcceptWebSocketAsync([NullString]::Value).GetAwaiter().GetResult()
        $twilioWs = $webSocketContext.WebSocket

        # Reuse a pre-warmed OpenAI connection when available (saves
        # DNS+TCP+TLS+WS-Upgrade at answer time).
        $preWarmed = $null
        if ($SyncState.ContainsKey("PreWarmedOpenAiWs")) {
            $preWarmed = $SyncState.PreWarmedOpenAiWs
            $SyncState.PreWarmedOpenAiWs = $null
        }
        if ($null -ne $preWarmed -and $null -ne $preWarmed.WebSocket) {
            try {
                if ($null -ne $preWarmed.ConnectTask -and -not $preWarmed.ConnectTask.IsCompleted) {
                    $null = $preWarmed.ConnectTask.Wait(5000)
                }
                if ($preWarmed.WebSocket.State -eq [System.Net.WebSockets.WebSocketState]::Open) {
                    $openAiWs = $preWarmed.WebSocket
                    Write-Host "OpenAI Realtime pre-warmed connection adopted." -ForegroundColor Cyan
                }
                else {
                    try { $preWarmed.WebSocket.Dispose() } catch { Write-Verbose "Best-effort step failed (ignored)." }
                }
            }
            catch {
                try { if ($null -ne $preWarmed.WebSocket) { $preWarmed.WebSocket.Dispose() } } catch { Write-Verbose "Best-effort step failed (ignored)." }
            }
        }

        if ($null -eq $openAiWs) {
            $openAiWs = [System.Net.WebSockets.ClientWebSocket]::new()
            $openAiWs.Options.SetRequestHeader("Authorization", "Bearer $($SyncState.OpenAiApiKey)")
            $openAiWs.Options.KeepAliveInterval = [TimeSpan]::FromSeconds(20)
            $modelEscaped = [uri]::EscapeDataString([string]$config.Model)
            $openAiUri = [uri]"wss://api.openai.com/v1/realtime?model=$modelEscaped"
            $openAiWs.ConnectAsync($openAiUri, $Cts.Token).GetAwaiter().GetResult()
        }

        $null = Send-RealtimeSessionUpdate -WebSocket $openAiWs -Config $config -CancellationToken $Cts.Token

        $twilioBuffer = [byte[]]::new(131072)
        $openAiBuffer = [byte[]]::new(131072)
        $twilioSegment = [System.ArraySegment[byte]]::new($twilioBuffer)
        $openAiSegment = [System.ArraySegment[byte]]::new($openAiBuffer)
        $twilioMessage = [System.IO.MemoryStream]::new()
        $openAiMessage = [System.IO.MemoryStream]::new()
        $twilioReceiveTask = $twilioWs.ReceiveAsync($twilioSegment, $Cts.Token)
        $openAiReceiveTask = $openAiWs.ReceiveAsync($openAiSegment, $Cts.Token)

        $startedAt = Get-Date
        $timeout = [TimeSpan]::FromSeconds([int]$config.TimeoutSec)
        $bridgeStopRequested = $false
        $greetingSent = [string]::IsNullOrWhiteSpace([string]$config.Greeting)
        $greetingActive = $false
        $greetingPlaybackDone = $false
        $lastAssistantResponseId = $null
        $lastAssistantItemId = $null
        $lastAssistantContentIndex = 0
        $lastTruncatedAssistantItemId = $null
        $assistantAudioSentMs = 0
        $assistantAudioPlayedMs = 0
        $assistantAudioSequence = 0
        $lastAudioMarkSentMs = 0
        $lastFinalMarkedResponseId = $null
        $pendingAudioMarks = [hashtable]::Synchronized(@{})
        $ignoreAudioMarks = $false
        $dropInterruptedAudio = $false
        $interruptedResponseId = $null
        $interruptedAssistantItemId = $null
        $pendingTruncateEventIds = [hashtable]::Synchronized(@{})
        $pendingCancelEventIds = [hashtable]::Synchronized(@{})
        $drainMode = $false
        $drainStartedAt = $null
        $drainResponseDone = $false
        $lastResponseDoneId = $null
        $audioMarkIntervalMs = 250

        $maxRuntimeSec = 0
        if ($config.ContainsKey("MaxRuntimeSec")) { $maxRuntimeSec = [int]$config.MaxRuntimeSec }
        $runtimeWarningAtSec = 0
        if ($config.ContainsKey("RuntimeWarningAtSec")) { $runtimeWarningAtSec = [int]$config.RuntimeWarningAtSec }
        $runtimeWarned = $false
        $finalFarewellRequested = $false
        $finalFarewellAt = $null

        $bargeInDebounceMs = 350
        if ($config.ContainsKey("BargeInDebounceMs")) { $bargeInDebounceMs = [int]$config.BargeInDebounceMs }
        $bargeDetectionEnabled = $false
        if ($config.ContainsKey("BargeDetection")) { $bargeDetectionEnabled = [bool]$config.BargeDetection }
        $bargeInPending = $false
        $bargeInConfirmed = $false
        $bargeInStartedAt = $null
        $bargeInAudioStartMs = -1

        $gatedAudioBufferMs = 2000
        if ($config.ContainsKey("GatedAudioBufferMs")) { $gatedAudioBufferMs = [int]$config.GatedAudioBufferMs }
        $gatedAudioChunks = [System.Collections.Generic.Queue[object]]::new()

        $silenceTimeoutSec = 0
        if ($config.ContainsKey("SilenceTimeoutSec")) { $silenceTimeoutSec = [int]$config.SilenceTimeoutSec }
        $lastInboundActivityAt = [datetime]$startedAt
        $silenceTimeoutTriggered = $false

        while ((-not $bridgeStopRequested) -and (-not $Cts.IsCancellationRequested) -and $twilioWs.State -eq [System.Net.WebSockets.WebSocketState]::Open -and $openAiWs.State -eq [System.Net.WebSockets.WebSocketState]::Open) {
            if (((Get-Date) - $startedAt) -gt $timeout) {
                Write-Host "Bridge timeout after $([int]$config.TimeoutSec)s." -ForegroundColor Yellow
                break
            }

            # Greeting gate: hold inbound audio until the greeting has been
            # fully played back (tracked via Twilio marks), then flush the
            # rolling buffer so early answers are not cut off.
            if ($greetingActive -and $greetingPlaybackDone -and $assistantAudioSentMs -le $assistantAudioPlayedMs -and $pendingAudioMarks.Count -eq 0) {
                $greetingActive = $false
                $null = Send-GatedAudioFlush -Queue $gatedAudioChunks -WebSocket $openAiWs -BufferMs $gatedAudioBufferMs -CancellationToken $Cts.Token
                Write-Host "Greeting fully played. Inbound audio is now forwarded." -ForegroundColor Cyan
            }

            # End detected (end_call tool or silence timeout): drain playback.
            if ((-not $bridgeStopRequested) -and (-not $drainMode) -and $config.ContainsKey("CallEndDetected") -and [bool]$config.CallEndDetected) {
                $drainMode = $true
                $drainStartedAt = Get-Date
                if (-not [string]::IsNullOrWhiteSpace($lastAssistantResponseId) -and $lastResponseDoneId -eq $lastAssistantResponseId) {
                    $drainResponseDone = $true
                }
                $clearInputEvent = @{ type = "input_audio_buffer.clear" }
                $null = Send-WebSocketText -WebSocket $openAiWs -Text ($clearInputEvent | ConvertTo-Json -Depth 10 -Compress) -CancellationToken $Cts.Token
                Write-Host "Call end detected. Draining playback." -ForegroundColor Cyan
            }

            # Confirmed barge-in: cancel the active response, clear Twilio's
            # playback queue and truncate the assistant item at the played
            # position so the model's history matches what was heard.
            if ($bargeDetectionEnabled -and $bargeInPending -and (-not $greetingActive) -and (-not $drainMode) -and ($bargeInConfirmed -or ($null -ne $bargeInStartedAt -and ((Get-Date) - $bargeInStartedAt).TotalMilliseconds -ge $bargeInDebounceMs))) {
                $bargeInPending = $false
                $bargeInConfirmed = $false
                $assistantAudioInFlight = -not [string]::IsNullOrWhiteSpace($lastAssistantItemId) -and $assistantAudioSentMs -gt $assistantAudioPlayedMs
                $responseStillActive = (-not [string]::IsNullOrWhiteSpace($lastAssistantResponseId)) -and ([string]$lastResponseDoneId -ne [string]$lastAssistantResponseId)
                if ($assistantAudioInFlight -or $responseStillActive) {
                    $truncateAudioEndMs = [int][math]::Min($assistantAudioPlayedMs, $assistantAudioSentMs)
                    $cancelEventId = "bargeincancel_$([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())"
                    $pendingCancelEventIds[$cancelEventId] = $true
                    $cancelEvent = @{ type = "response.cancel"; event_id = $cancelEventId }
                    $null = Send-WebSocketText -WebSocket $openAiWs -Text ($cancelEvent | ConvertTo-Json -Depth 10 -Compress) -CancellationToken $Cts.Token
                    $dropInterruptedAudio = $true
                    $ignoreAudioMarks = $true
                    $interruptedResponseId = $lastAssistantResponseId
                    $interruptedAssistantItemId = $lastAssistantItemId
                    $pendingAudioMarks.Clear()
                    $null = Send-ClearAudio -WebSocket $twilioWs -StreamSid $streamSid -CancellationToken $Cts.Token
                    if ($assistantAudioInFlight -and $lastTruncatedAssistantItemId -ne $lastAssistantItemId) {
                        $truncateResult = Send-ConversationItemTruncate -WebSocket $openAiWs -ItemId $lastAssistantItemId -ContentIndex $lastAssistantContentIndex -AudioEndMs $truncateAudioEndMs -CancellationToken $Cts.Token
                        if ($truncateResult.sent) {
                            $pendingTruncateEventIds[$truncateResult.eventId] = $true
                            $lastTruncatedAssistantItemId = $lastAssistantItemId
                        }
                    }
                    $assistantAudioSentMs = $truncateAudioEndMs
                    $assistantAudioPlayedMs = $truncateAudioEndMs
                    Write-Host "Barge-in confirmed. Assistant audio stopped at ${truncateAudioEndMs}ms." -ForegroundColor Yellow
                }
            }

            # Silence timeout: only counts while nothing is playing back.
            if (($silenceTimeoutSec -gt 0) -and (-not $silenceTimeoutTriggered) -and (-not $greetingActive) -and (-not $drainMode)) {
                $assistantPlaybackIdle = ($assistantAudioSentMs -le $assistantAudioPlayedMs) -and ($pendingAudioMarks.Count -eq 0)
                if ($assistantPlaybackIdle) {
                    $silenceElapsedSec = [int]((Get-Date) - $lastInboundActivityAt).TotalSeconds
                    if ($silenceElapsedSec -ge $silenceTimeoutSec) {
                        $silenceTimeoutTriggered = $true
                        $config["CallEndDetected"] = $true
                        Add-ConversationTranscriptLine -Config $config -Role "system" -Text "Silence timeout: no speech input for $($silenceElapsedSec)s. Ending call." -Key "system:silence_timeout"
                        Write-Host "Silence timeout ($($silenceElapsedSec)s). Ending call." -ForegroundColor Yellow
                    }
                }
                else {
                    $lastInboundActivityAt = Get-Date
                }
            }

            # Max runtime: warn, then force a farewell.
            if ((-not $greetingActive) -and (-not $drainMode)) {
                $elapsedSec = [int]((Get-Date) - $startedAt).TotalSeconds
                if (($runtimeWarningAtSec -gt 0) -and (-not $runtimeWarned) -and ($elapsedSec -ge $runtimeWarningAtSec) -and (-not $finalFarewellRequested)) {
                    $runtimeWarned = $true
                    $remainingToHardEndSec = 30
                    if (($maxRuntimeSec -gt 0) -and (($maxRuntimeSec - $runtimeWarningAtSec) -gt 0)) {
                        $remainingToHardEndSec = $maxRuntimeSec - $runtimeWarningAtSec
                    }
                    $warnEvent = @{
                        type = "response.create"
                        response = @{
                            output_modalities = @("audio")
                            instructions = "System note: the maximum call duration will be reached shortly. Briefly and naturally inform the prospect that this call will end automatically in $remainingToHardEndSec seconds. Do not start new topics."
                        }
                    }
                    $null = Send-WebSocketText -WebSocket $openAiWs -Text ($warnEvent | ConvertTo-Json -Depth 20 -Compress) -CancellationToken $Cts.Token
                }
                if (($maxRuntimeSec -gt 0) -and (-not $finalFarewellRequested) -and ($elapsedSec -ge $maxRuntimeSec)) {
                    $finalFarewellRequested = $true
                    $finalFarewellAt = Get-Date
                    $finalEvent = @{
                        type = "response.create"
                        response = @{
                            output_modalities = @("audio")
                            instructions = "System note: the maximum call duration is reached. Say the farewell text from your instructions immediately (the variant matching the conversation). Once the farewell is spoken, call the end_call tool. Say nothing afterwards."
                        }
                    }
                    $null = Send-WebSocketText -WebSocket $openAiWs -Text ($finalEvent | ConvertTo-Json -Depth 20 -Compress) -CancellationToken $Cts.Token
                }
                if ($finalFarewellRequested -and ($null -ne $finalFarewellAt) -and (((Get-Date) - $finalFarewellAt).TotalSeconds -gt 45)) {
                    Write-Host "No completion within 45s after forced farewell. Stopping bridge." -ForegroundColor Yellow
                    break
                }
            }

            if ($drainMode) {
                $drainTimeoutSec = 8
                if ($config.ContainsKey("CallEndDrainTimeoutSec")) { $drainTimeoutSec = [int]$config.CallEndDrainTimeoutSec }
                if ($drainTimeoutSec -lt 1) { $drainTimeoutSec = 1 }
                $drainElapsed = ((Get-Date) - $drainStartedAt).TotalSeconds
                if (($drainResponseDone -and $assistantAudioSentMs -le $assistantAudioPlayedMs -and $pendingAudioMarks.Count -eq 0) -or ($drainElapsed -ge $drainTimeoutSec)) {
                    $bridgeStopRequested = $true
                    break
                }
            }

            $tasks = @($twilioReceiveTask, $openAiReceiveTask)
            $completedIndex = [System.Threading.Tasks.Task]::WaitAny([System.Threading.Tasks.Task[]]$tasks, 250)
            if ($completedIndex -lt 0) { continue }
            $completedTask = $tasks[$completedIndex]

            if ([object]::ReferenceEquals($completedTask, $twilioReceiveTask)) {
                $receiveResult = $twilioReceiveTask.GetAwaiter().GetResult()
                if ($receiveResult.MessageType -eq [System.Net.WebSockets.WebSocketMessageType]::Close) { break }
                $twilioMessage.Write($twilioBuffer, 0, $receiveResult.Count)
                if ($receiveResult.EndOfMessage) {
                    $messageText = [System.Text.Encoding]::UTF8.GetString($twilioMessage.ToArray())
                    $twilioMessage.SetLength(0)
                    try {
                        $twilioEvent = ConvertFrom-Json -InputObject $messageText -ErrorAction Stop
                        switch ([string]$twilioEvent.event) {
                            "start" {
                                $streamSid = [string]$twilioEvent.start.streamSid
                                Write-Host "Media stream started (StreamSid: $streamSid)." -ForegroundColor Green
                                if (-not $greetingSent) {
                                    $greetingEvent = @{
                                        type = "response.create"
                                        response = @{
                                            output_modalities = @("audio")
                                            instructions = "Say exactly the following text. Add nothing, repeat nothing, and stay silent immediately afterwards: $([string]$config.Greeting)"
                                        }
                                    }
                                    $null = Send-WebSocketText -WebSocket $openAiWs -Text ($greetingEvent | ConvertTo-Json -Depth 20 -Compress) -CancellationToken $Cts.Token
                                    $greetingSent = $true
                                    $greetingActive = $true
                                }
                            }
                            "media" {
                                $payload = [string]$twilioEvent.media.payload
                                $assistantAudioStillPlaying = ((-not [string]::IsNullOrWhiteSpace($lastAssistantItemId)) -and ($assistantAudioSentMs -gt $assistantAudioPlayedMs)) -or ($pendingAudioMarks.Count -gt 0)
                                if ((-not $bargeDetectionEnabled) -and $assistantAudioStillPlaying) {
                                    # Without barge detection, drop inbound audio during
                                    # assistant playback but keep a rolling buffer so an
                                    # answer starting right at playback end is not lost.
                                    Add-GatedAudioChunk -Queue $gatedAudioChunks -Payload $payload -BufferMs $gatedAudioBufferMs
                                }
                                elseif ((-not $greetingActive) -and (-not $drainMode) -and (-not [string]::IsNullOrWhiteSpace($payload))) {
                                    $null = Send-GatedAudioFlush -Queue $gatedAudioChunks -WebSocket $openAiWs -BufferMs $gatedAudioBufferMs -CancellationToken $Cts.Token
                                    $appendEvent = @{ type = "input_audio_buffer.append"; audio = $payload }
                                    $null = Send-WebSocketText -WebSocket $openAiWs -Text ($appendEvent | ConvertTo-Json -Depth 10 -Compress) -CancellationToken $Cts.Token
                                }
                                elseif ($greetingActive -and (-not [string]::IsNullOrWhiteSpace($payload))) {
                                    Add-GatedAudioChunk -Queue $gatedAudioChunks -Payload $payload -BufferMs $gatedAudioBufferMs
                                }
                            }
                            "mark" {
                                $markName = [string]$twilioEvent.mark.name
                                if (-not [string]::IsNullOrWhiteSpace($markName) -and $pendingAudioMarks.ContainsKey($markName)) {
                                    $markInfo = $pendingAudioMarks[$markName]
                                    if ((-not $ignoreAudioMarks) -and [string]$markInfo.itemId -eq [string]$lastAssistantItemId -and [int]$markInfo.audioEndMs -gt $assistantAudioPlayedMs) {
                                        $assistantAudioPlayedMs = [int]$markInfo.audioEndMs
                                    }
                                    if ([bool]$markInfo.final) { $greetingPlaybackDone = $true }
                                    $pendingAudioMarks.Remove($markName)
                                }
                            }
                            "stop" {
                                Write-Host "Media stream stopped." -ForegroundColor Cyan
                                $bridgeStopRequested = $true
                            }
                        }
                    }
                    catch {
                        Write-Host "Twilio event could not be processed: $($_.Exception.Message)" -ForegroundColor Yellow
                    }
                }
                if (-not $bridgeStopRequested) {
                    $twilioReceiveTask = $twilioWs.ReceiveAsync($twilioSegment, $Cts.Token)
                }
            }
            elseif ([object]::ReferenceEquals($completedTask, $openAiReceiveTask)) {
                $receiveResult = $openAiReceiveTask.GetAwaiter().GetResult()
                if ($receiveResult.MessageType -eq [System.Net.WebSockets.WebSocketMessageType]::Close) { break }
                $openAiMessage.Write($openAiBuffer, 0, $receiveResult.Count)
                if ($receiveResult.EndOfMessage) {
                    $messageText = [System.Text.Encoding]::UTF8.GetString($openAiMessage.ToArray())
                    $openAiMessage.SetLength(0)
                    try {
                        $openAiEvent = ConvertFrom-Json -InputObject $messageText -ErrorAction Stop
                        switch ([string]$openAiEvent.type) {
                            "response.created" {
                                if ($drainMode) {
                                    $cancelEvent = @{ type = "response.cancel" }
                                    $null = Send-WebSocketText -WebSocket $openAiWs -Text ($cancelEvent | ConvertTo-Json -Depth 10 -Compress) -CancellationToken $Cts.Token
                                }
                            }
                            "response.cancelled" {
                                if ($greetingActive) { $greetingActive = $false }
                                if ($drainMode) { $drainResponseDone = $true }
                            }
                            "response.output_audio.delta" {
                                $audioDelta = [string](Get-ObjectPropertyValue -InputObject $openAiEvent -Name "delta" -Default "")
                                $responseId = [string](Get-ObjectPropertyValue -InputObject $openAiEvent -Name "response_id" -Default "")
                                $itemId = [string](Get-ObjectPropertyValue -InputObject $openAiEvent -Name "item_id" -Default "")
                                $contentIndexValue = Get-ObjectPropertyValue -InputObject $openAiEvent -Name "content_index" -Default 0
                                $shouldForwardAudio = $true

                                if ($dropInterruptedAudio) {
                                    $matchesInterruptedAudio = $false
                                    if (-not [string]::IsNullOrWhiteSpace($interruptedResponseId)) {
                                        $matchesInterruptedAudio = [string]::IsNullOrWhiteSpace($responseId) -or $responseId -eq $interruptedResponseId
                                    }
                                    elseif (-not [string]::IsNullOrWhiteSpace($interruptedAssistantItemId)) {
                                        $matchesInterruptedAudio = [string]::IsNullOrWhiteSpace($itemId) -or $itemId -eq $interruptedAssistantItemId
                                    }
                                    if ($matchesInterruptedAudio) { $shouldForwardAudio = $false }
                                }
                                if ($shouldForwardAudio -and $dropInterruptedAudio) {
                                    $isNewResponse = -not [string]::IsNullOrWhiteSpace($responseId) -and -not [string]::IsNullOrWhiteSpace($interruptedResponseId) -and $responseId -ne $interruptedResponseId
                                    $isNewItem = -not [string]::IsNullOrWhiteSpace($itemId) -and -not [string]::IsNullOrWhiteSpace($interruptedAssistantItemId) -and $itemId -ne $interruptedAssistantItemId
                                    if ($isNewResponse -or $isNewItem) {
                                        $dropInterruptedAudio = $false
                                        $ignoreAudioMarks = $false
                                        $interruptedResponseId = $null
                                        $interruptedAssistantItemId = $null
                                    }
                                }
                                if ($shouldForwardAudio -and -not [string]::IsNullOrWhiteSpace($itemId) -and $itemId -ne $lastAssistantItemId) {
                                    $lastAssistantItemId = $itemId
                                    $lastAssistantContentIndex = [int]$contentIndexValue
                                    $assistantAudioSentMs = 0
                                    $assistantAudioPlayedMs = 0
                                    $lastAudioMarkSentMs = 0
                                    $pendingAudioMarks.Clear()
                                    $ignoreAudioMarks = $false
                                }
                                if ($shouldForwardAudio -and -not [string]::IsNullOrWhiteSpace($responseId)) { $lastAssistantResponseId = $responseId }
                                if ($shouldForwardAudio -and -not [string]::IsNullOrWhiteSpace($itemId)) { $lastAssistantItemId = $itemId }

                                if ($shouldForwardAudio -and -not [string]::IsNullOrWhiteSpace($streamSid) -and -not [string]::IsNullOrWhiteSpace($audioDelta)) {
                                    $audioDurationMs = Get-PcmuAudioDurationMs -Base64Audio $audioDelta
                                    $assistantAudioSentMs += $audioDurationMs
                                    $mediaEvent = @{ event = "media"; streamSid = $streamSid; media = @{ payload = $audioDelta } }
                                    $mediaSent = Send-WebSocketText -WebSocket $twilioWs -Text ($mediaEvent | ConvertTo-Json -Depth 10 -Compress) -CancellationToken $Cts.Token
                                    if ($mediaSent -and (($assistantAudioSentMs - $lastAudioMarkSentMs) -ge $audioMarkIntervalMs)) {
                                        $assistantAudioSequence++
                                        $markName = "oai_$assistantAudioSequence"
                                        $pendingAudioMarks[$markName] = [pscustomobject]@{
                                            itemId = $lastAssistantItemId
                                            responseId = $lastAssistantResponseId
                                            audioEndMs = $assistantAudioSentMs
                                            final = $false
                                        }
                                        $markSent = Send-AudioMark -WebSocket $twilioWs -StreamSid $streamSid -MarkName $markName -CancellationToken $Cts.Token
                                        if ($markSent) { $lastAudioMarkSentMs = $assistantAudioSentMs }
                                        else { $pendingAudioMarks.Remove($markName) }
                                    }
                                }
                            }
                            "input_audio_buffer.speech_started" {
                                if ($drainMode) { break }
                                $lastInboundActivityAt = Get-Date
                                if (-not $bargeDetectionEnabled) { break }
                                $assistantAudioInFlight = -not [string]::IsNullOrWhiteSpace($lastAssistantItemId) -and $assistantAudioSentMs -gt $assistantAudioPlayedMs
                                if ($assistantAudioInFlight -and (-not $bargeInPending) -and (-not $greetingActive)) {
                                    $bargeInPending = $true
                                    $bargeInConfirmed = $false
                                    $bargeInStartedAt = Get-Date
                                    $bargeInAudioStartMs = [int](Get-ObjectPropertyValue -InputObject $openAiEvent -Name "audio_start_ms" -Default -1)
                                }
                            }
                            "input_audio_buffer.speech_stopped" {
                                if ($bargeInPending) {
                                    $speechDurationMs = [int]((Get-Date) - $bargeInStartedAt).TotalMilliseconds
                                    $speechEndAudioMs = [int](Get-ObjectPropertyValue -InputObject $openAiEvent -Name "audio_end_ms" -Default -1)
                                    if ($bargeInAudioStartMs -ge 0 -and $speechEndAudioMs -gt $bargeInAudioStartMs) {
                                        $speechDurationMs = $speechEndAudioMs - $bargeInAudioStartMs
                                    }
                                    if ($speechDurationMs -lt $bargeInDebounceMs) {
                                        # Short backchannel ("hm-hm"): keep playing.
                                        $bargeInPending = $false
                                        $bargeInConfirmed = $false
                                    }
                                    else {
                                        $bargeInConfirmed = $true
                                    }
                                }
                            }
                            "conversation.item.input_audio_transcription.completed" {
                                $transcriptValue = [string](Get-ObjectPropertyValue -InputObject $openAiEvent -Name "transcript" -Default "")
                                $keyValue = [string](Get-ObjectPropertyValue -InputObject $openAiEvent -Name "item_id" -Default "")
                                if ([string]::IsNullOrWhiteSpace($keyValue)) { $keyValue = [string](Get-ObjectPropertyValue -InputObject $openAiEvent -Name "event_id" -Default "") }
                                if (-not [string]::IsNullOrWhiteSpace($transcriptValue)) {
                                    Add-ConversationTranscriptLine -Config $config -Role "user" -Text $transcriptValue -Key "user:$keyValue"
                                    $lastInboundActivityAt = Get-Date
                                }
                            }
                            "response.output_audio_transcript.done" {
                                $transcriptValue = [string](Get-ObjectPropertyValue -InputObject $openAiEvent -Name "transcript" -Default "")
                                $keyValue = [string](Get-ObjectPropertyValue -InputObject $openAiEvent -Name "item_id" -Default "")
                                if (-not [string]::IsNullOrWhiteSpace($transcriptValue) -and $keyValue -ne $lastTruncatedAssistantItemId) {
                                    Add-ConversationTranscriptLine -Config $config -Role "assistant" -Text $transcriptValue -Key "assistant:$keyValue"
                                }
                            }
                            "response.audio_transcript.done" {
                                $transcriptValue = [string](Get-ObjectPropertyValue -InputObject $openAiEvent -Name "transcript" -Default "")
                                $keyValue = [string](Get-ObjectPropertyValue -InputObject $openAiEvent -Name "item_id" -Default "")
                                if (-not [string]::IsNullOrWhiteSpace($transcriptValue) -and $keyValue -ne $lastTruncatedAssistantItemId) {
                                    Add-ConversationTranscriptLine -Config $config -Role "assistant" -Text $transcriptValue -Key "assistant:$keyValue"
                                }
                            }
                            "response.done" {
                                if ($drainMode) { $drainResponseDone = $true }
                                $doneResponseId = ""
                                if ($openAiEvent.response) {
                                    $doneResponseId = [string](Get-ObjectPropertyValue -InputObject $openAiEvent.response -Name "id" -Default "")
                                }
                                if (-not [string]::IsNullOrWhiteSpace($doneResponseId)) { $lastResponseDoneId = $doneResponseId }

                                # Final mark tracks the true end of playback for this response.
                                $responseWasInterrupted = $dropInterruptedAudio -and -not [string]::IsNullOrWhiteSpace($interruptedResponseId) -and $doneResponseId -eq $interruptedResponseId
                                $finalMarkRequired = (-not $ignoreAudioMarks) -and
                                    (-not $responseWasInterrupted) -and
                                    (-not [string]::IsNullOrWhiteSpace($doneResponseId)) -and
                                    $doneResponseId -eq $lastAssistantResponseId -and
                                    $doneResponseId -ne $lastFinalMarkedResponseId -and
                                    $assistantAudioSentMs -gt 0 -and
                                    (-not [string]::IsNullOrWhiteSpace($streamSid))
                                if ($finalMarkRequired) {
                                    $assistantAudioSequence++
                                    $finalMarkName = "oai_$($assistantAudioSequence)_final"
                                    $pendingAudioMarks[$finalMarkName] = [pscustomobject]@{
                                        itemId = $lastAssistantItemId
                                        responseId = $lastAssistantResponseId
                                        audioEndMs = $assistantAudioSentMs
                                        final = $true
                                    }
                                    $finalMarkSent = Send-AudioMark -WebSocket $twilioWs -StreamSid $streamSid -MarkName $finalMarkName -CancellationToken $Cts.Token
                                    if ($finalMarkSent) {
                                        $lastAudioMarkSentMs = $assistantAudioSentMs
                                        $lastFinalMarkedResponseId = $doneResponseId
                                    }
                                    else { $pendingAudioMarks.Remove($finalMarkName) }
                                }
                                if ($dropInterruptedAudio -and -not [string]::IsNullOrWhiteSpace($interruptedResponseId) -and $doneResponseId -eq $interruptedResponseId) {
                                    $dropInterruptedAudio = $false
                                    $interruptedResponseId = $null
                                    $interruptedAssistantItemId = $null
                                }

                                if ($openAiEvent.response -and $openAiEvent.response.output) {
                                    foreach ($outputItem in @($openAiEvent.response.output)) {
                                        if ([string]$outputItem.type -eq "function_call" -and [string]$outputItem.name -eq "end_call") {
                                            $doneEndCallId = [string](Get-ObjectPropertyValue -InputObject $outputItem -Name "call_id" -Default "")
                                            if (Invoke-ConversationEndCallFunctionCall -Config $config -CallId $doneEndCallId -WebSocket $openAiWs -ResponseId $doneResponseId -CancellationToken $Cts.Token) {
                                                $drainResponseDone = $true
                                            }
                                        }
                                        if ([string]$outputItem.type -eq "function_call" -and [string]$outputItem.name -eq "save_conversation_attribute") {
                                            $doneFunctionCallId = [string](Get-ObjectPropertyValue -InputObject $outputItem -Name "call_id" -Default "")
                                            $doneFunctionArguments = [string](Get-ObjectPropertyValue -InputObject $outputItem -Name "arguments" -Default "")
                                            Invoke-ConversationAttributeFunctionCall -Config $config -CallId $doneFunctionCallId -ArgumentsJson $doneFunctionArguments -WebSocket $openAiWs -ResponseId $doneResponseId -CancellationToken $Cts.Token
                                        }
                                    }
                                }
                            }
                            "conversation.item.function_call_arguments.done" {
                                $functionCallName = [string](Get-ObjectPropertyValue -InputObject $openAiEvent -Name "name" -Default "")
                                $functionCallId = [string](Get-ObjectPropertyValue -InputObject $openAiEvent -Name "call_id" -Default "")
                                $functionCallArguments = [string](Get-ObjectPropertyValue -InputObject $openAiEvent -Name "arguments" -Default "")
                                $functionCallResponseId = [string](Get-ObjectPropertyValue -InputObject $openAiEvent -Name "response_id" -Default "")
                                if ([string]::IsNullOrWhiteSpace($functionCallResponseId)) { $functionCallResponseId = [string]$lastAssistantResponseId }
                                if ($functionCallName -eq "end_call") {
                                    $null = Invoke-ConversationEndCallFunctionCall -Config $config -CallId $functionCallId -WebSocket $openAiWs -ResponseId $functionCallResponseId -CancellationToken $Cts.Token
                                }
                                elseif ($functionCallName -eq "save_conversation_attribute") {
                                    Invoke-ConversationAttributeFunctionCall -Config $config -CallId $functionCallId -ArgumentsJson $functionCallArguments -WebSocket $openAiWs -ResponseId $functionCallResponseId -CancellationToken $Cts.Token
                                }
                            }
                            "error" {
                                if ($greetingActive) { $greetingActive = $false }
                                $errorObject = Get-ObjectPropertyValue -InputObject $openAiEvent -Name "error" -Default $null
                                $errorText = [string](Get-ObjectPropertyValue -InputObject $errorObject -Name "message" -Default "")
                                $errorEventId = [string](Get-ObjectPropertyValue -InputObject $errorObject -Name "event_id" -Default "")
                                if ([string]::IsNullOrWhiteSpace($errorText)) { $errorText = $messageText }
                                $handledOpenAiError = $false

                                if (-not [string]::IsNullOrWhiteSpace($errorEventId) -and $pendingTruncateEventIds.ContainsKey($errorEventId)) {
                                    $pendingTruncateEventIds.Remove($errorEventId)
                                    $handledOpenAiError = $true
                                }
                                if ((-not $handledOpenAiError) -and (-not [string]::IsNullOrWhiteSpace($errorEventId)) -and $pendingCancelEventIds.ContainsKey($errorEventId)) {
                                    $pendingCancelEventIds.Remove($errorEventId)
                                    $handledOpenAiError = $true
                                }
                                if ((-not $handledOpenAiError) -and ($errorText -match "active response|response in progress|already (in progress|active)|cannot create response|response already")) {
                                    $handledOpenAiError = $true
                                }
                                if ((-not $handledOpenAiError) -and ([string]$config.TurnDetectionType -eq "semantic_vad") -and (-not [bool]$config.TurnDetectionFallbackUsed) -and ($errorText -match "semantic_vad|turn_detection|turn detection|VAD")) {
                                    $config.TurnDetectionType = "server_vad"
                                    $config.TurnDetectionFallbackUsed = $true
                                    $null = Send-RealtimeSessionUpdate -WebSocket $openAiWs -Config $config -CancellationToken $Cts.Token
                                    Write-Host "semantic_vad rejected. Falling back to server_vad." -ForegroundColor Yellow
                                    $handledOpenAiError = $true
                                }
                                if (-not $handledOpenAiError) {
                                    Add-ConversationTranscriptLine -Config $config -Role "system" -Text "OpenAI Realtime error: $errorText"
                                    Write-Host "OpenAI error: $errorText" -ForegroundColor Red
                                    $bridgeError = $errorText
                                    $bridgeStopRequested = $true
                                }
                            }
                        }
                    }
                    catch {
                        Write-Host "OpenAI event could not be processed: $($_.Exception.Message)" -ForegroundColor Yellow
                    }
                }
                if (-not $bridgeStopRequested) {
                    $openAiReceiveTask = $openAiWs.ReceiveAsync($openAiSegment, $Cts.Token)
                }
            }
        }
    }
    catch {
        $bridgeError = $_.Exception.Message
        Write-Host "Bridge error: $bridgeError" -ForegroundColor Red
        if ($null -ne $config) {
            Add-ConversationTranscriptLine -Config $config -Role "system" -Text "Bridge error: $bridgeError"
        }
    }
    finally {
        $transcriptText = Get-ConversationTranscriptText -Config $config
        $extracted = @{}
        if ($null -ne $config -and $config.ContainsKey("ExtractedAttributes") -and $null -ne $config.ExtractedAttributes) {
            foreach ($key in $config.ExtractedAttributes.Keys) {
                $extracted[$key] = $config.ExtractedAttributes[$key].value
            }
        }
        $SyncState.LastResult = @{
            Transcript        = $transcriptText
            ExtractedAttributes = $extracted
            BridgeError       = $bridgeError
            StreamSid         = [string]$streamSid
        }
        $SyncState.Signal.Set() | Out-Null

        try {
            if ($null -ne $openAiWs -and $openAiWs.State -eq [System.Net.WebSockets.WebSocketState]::Open) {
                $openAiWs.CloseAsync([System.Net.WebSockets.WebSocketCloseStatus]::NormalClosure, "Conversation finished", [System.Threading.CancellationToken]::None).GetAwaiter().GetResult()
            }
        } catch { Write-Verbose "Best-effort step failed (ignored)." }
        try {
            if ($null -ne $twilioWs -and $twilioWs.State -eq [System.Net.WebSockets.WebSocketState]::Open) {
                $twilioWs.CloseAsync([System.Net.WebSockets.WebSocketCloseStatus]::NormalClosure, "Conversation finished", [System.Threading.CancellationToken]::None).GetAwaiter().GetResult()
            }
        } catch { Write-Verbose "Best-effort step failed (ignored)." }
        try { if ($null -ne $openAiWs) { $openAiWs.Dispose() } } catch { Write-Verbose "Best-effort step failed (ignored)." }
        try { if ($null -ne $twilioWs) { $twilioWs.Dispose() } } catch { Write-Verbose "Best-effort step failed (ignored)." }
    }
}
