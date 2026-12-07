# ConversationTools.ps1
# Structured outcome extraction for the OpenAI Realtime session:
# attribute definitions (parsed from the instructions file), function tool
# definitions, value validation, and function-call handling.
# Part of twilio-prospecting-call (MIT License).

function Get-ObjectPropertyValue {
    # StrictMode-safe access to optional properties on parsed JSON objects.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $false)]$InputObject,
        [Parameter(Mandatory = $true)][string]$Name,
        [Parameter(Mandatory = $false)]$Default = $null
    )

    if ($null -eq $InputObject) { return $Default }
    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) { return $Default }
    return $property.Value
}

function Get-ConversationAttributeDefinitions {
    # Parses the first ```json block containing an "attributes" array from the
    # instructions markdown. Each attribute: name, type (string|boolean|enum),
    # description, optional enum values, optional requiresAssistantPhrase.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Instructions
    )

    $result = [pscustomobject]@{ Found = $false; Attributes = @() }
    if ([string]::IsNullOrWhiteSpace($Instructions)) { return $result }

    $blockPattern = '(?ms)```json\s*(\{.*?\})\s*```'
    foreach ($match in [regex]::Matches($Instructions, $blockPattern)) {
        $parsed = $null
        try { $parsed = ConvertFrom-Json -InputObject $match.Groups[1].Value -ErrorAction Stop }
        catch { continue }

        $attributes = Get-ObjectPropertyValue -InputObject $parsed -Name "attributes" -Default $null
        if ($null -eq $attributes) { continue }

        $definitions = @()
        foreach ($attribute in @($attributes)) {
            $attributeName = [string](Get-ObjectPropertyValue -InputObject $attribute -Name "name" -Default "")
            if ([string]::IsNullOrWhiteSpace($attributeName)) { continue }

            $definition = @{
                name        = $attributeName
                type        = [string](Get-ObjectPropertyValue -InputObject $attribute -Name "type" -Default "string")
                description = [string](Get-ObjectPropertyValue -InputObject $attribute -Name "description" -Default "")
                enum        = @()
                requiresAssistantPhrase = [string](Get-ObjectPropertyValue -InputObject $attribute -Name "requiresAssistantPhrase" -Default "")
            }
            $enumValues = Get-ObjectPropertyValue -InputObject $attribute -Name "enum" -Default $null
            if ($null -ne $enumValues) {
                $definition.enum = @($enumValues | ForEach-Object { [string]$_ })
            }
            $definitions += ,$definition
        }

        if ($definitions.Count -gt 0) {
            $result.Found = $true
            $result.Attributes = $definitions
            return $result
        }
    }
    return $result
}

function New-ConversationAttributeTool {
    [CmdletBinding()]
    param($AttributeDefinitions)

    $definitions = @($AttributeDefinitions | Where-Object { $null -ne $_ })
    if ($definitions.Count -eq 0) { return $null }

    $names = @($definitions | ForEach-Object { [string]$_.name })
    return @{
        type        = "function"
        name        = "save_conversation_attribute"
        description = "Stores an answer or decision obtained in the conversation as a structured attribute. Call this tool immediately when one of the defined answers or decisions occurs. Call it silently and never mention it in the conversation. Do not say a single word before or during the call: no announcement, no transition, no filler phrase."
        parameters  = @{
            type       = "object"
            properties = @{
                name  = @{
                    type        = "string"
                    enum        = $names
                    description = "Attribute name exactly as defined in the attribute definitions."
                }
                value = @{
                    description = "Attribute value. Boolean attributes as true/false, choice attributes exactly one of the defined values, text attributes as a short string."
                }
            }
            required   = @("name", "value")
        }
    }
}

function Convert-ConversationAttributeValue {
    # Validates and normalizes a value against its definition.
    # Returns $null when the value does not match.
    [CmdletBinding()]
    param($Definition, $Value)

    $type = [string]$Definition.type
    if ($type -eq "boolean") {
        if ($Value -is [bool]) { return $Value }
        $text = ([string]$Value).Trim()
        if ($text -match '^(true|1|yes|y)$') { return $true }
        if ($text -match '^(false|0|no|n)$') { return $false }
        return $null
    }

    $text = ([string]$Value).Trim()
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }

    $enumValues = @($Definition.enum)
    if ($enumValues.Count -gt 0) {
        foreach ($candidate in $enumValues) {
            if ([string]$candidate -eq $text) { return [string]$candidate }
        }
        foreach ($candidate in $enumValues) {
            if ([string]$candidate.ToLowerInvariant() -eq $text.ToLowerInvariant()) { return [string]$candidate }
        }
        return $null
    }
    return $text
}

function Add-ConversationTranscriptLine {
    # Appends a deduplicated transcript line ("role: text") to Config.TranscriptLines.
    [CmdletBinding()]
    param($Config, [string]$Role, [string]$Text, [string]$Key = "")

    if ($null -eq $Config -or [string]::IsNullOrWhiteSpace($Text)) { return }
    if (-not $Config.ContainsKey("TranscriptLines")) {
        $Config.TranscriptLines = [System.Collections.Generic.List[object]]::new()
    }
    if (-not $Config.ContainsKey("TranscriptKeys")) {
        $Config.TranscriptKeys = @{}
    }
    if ([string]::IsNullOrWhiteSpace($Key)) { $Key = "$Role`:$Text" }
    if ($Config.TranscriptKeys.ContainsKey($Key)) { return }
    $Config.TranscriptKeys[$Key] = $true
    $Config.TranscriptLines.Add("$Role`: $Text")
}

function Get-ConversationTranscriptText {
    [CmdletBinding()]
    param($Config)

    if ($null -eq $Config -or -not $Config.ContainsKey("TranscriptLines")) { return "" }
    return (@($Config.TranscriptLines) -join "`n")
}

function Send-FunctionCallOutput {
    # Sends function_call_output back to the Realtime session. With
    # TriggerResponse=$true a single response.create follows (deduplicated per
    # response id) so the model continues speaking; without it the model stays
    # silent. A system hint is added as a conversation item (additive) instead
    # of response.instructions, which would override the session instructions.
    [CmdletBinding()]
    param(
        [System.Net.WebSockets.WebSocket]$WebSocket,
        [string]$CallId,
        [string]$OutputJson,
        [bool]$TriggerResponse = $false,
        [hashtable]$TriggeredResponseIds = $null,
        [string]$ResponseId = "",
        [string]$ResponseInstructions = "",
        [System.Threading.CancellationToken]$CancellationToken
    )

    if ($null -eq $WebSocket -or [string]::IsNullOrWhiteSpace($CallId)) { return $false }

    $outputEvent = @{
        type = "conversation.item.create"
        item = @{
            type    = "function_call_output"
            call_id = $CallId
            output  = $OutputJson
        }
    }
    $sent = Send-WebSocketText -WebSocket $WebSocket -Text ($outputEvent | ConvertTo-Json -Depth 10 -Compress) -CancellationToken $CancellationToken

    if ($sent -and $TriggerResponse) {
        $shouldTrigger = $true
        if (($null -ne $TriggeredResponseIds) -and (-not [string]::IsNullOrWhiteSpace($ResponseId))) {
            if ($TriggeredResponseIds.ContainsKey($ResponseId)) { $shouldTrigger = $false }
            else { $TriggeredResponseIds[$ResponseId] = $true }
        }
        if ($shouldTrigger) {
            if (-not [string]::IsNullOrWhiteSpace($ResponseInstructions)) {
                $hintEvent = @{
                    type = "conversation.item.create"
                    item = @{
                        type    = "message"
                        role    = "system"
                        content = @(@{ type = "input_text"; text = $ResponseInstructions })
                    }
                }
                $null = Send-WebSocketText -WebSocket $WebSocket -Text ($hintEvent | ConvertTo-Json -Depth 20 -Compress) -CancellationToken $CancellationToken
            }
            $continueEvent = @{ type = "response.create" }
            $null = Send-WebSocketText -WebSocket $WebSocket -Text ($continueEvent | ConvertTo-Json -Depth 10 -Compress) -CancellationToken $CancellationToken
        }
    }
    return $sent
}

function Invoke-ConversationAttributeFunctionCall {
    # Handles save_conversation_attribute: parse arguments, validate against
    # the definition, store in Config.ExtractedAttributes, answer the tool call.
    [CmdletBinding()]
    param(
        $Config,
        [string]$CallId,
        [string]$ArgumentsJson,
        [System.Net.WebSockets.WebSocket]$WebSocket = $null,
        [string]$ResponseId = "",
        [System.Threading.CancellationToken]$CancellationToken = [System.Threading.CancellationToken]::None
    )

    if ($null -eq $Config) { return }

    if (-not $Config.ContainsKey("ExtractedAttributes") -or $null -eq $Config.ExtractedAttributes) {
        $Config.ExtractedAttributes = [hashtable]::Synchronized(@{})
    }
    if (-not $Config.ContainsKey("HandledFunctionCallIds") -or $null -eq $Config.HandledFunctionCallIds) {
        $Config.HandledFunctionCallIds = [hashtable]::Synchronized(@{})
    }
    if (-not $Config.ContainsKey("TriggeredResponseIds") -or $null -eq $Config.TriggeredResponseIds) {
        $Config.TriggeredResponseIds = [hashtable]::Synchronized(@{})
    }

    $continuationHint = "System note (for you only, do not read aloud): The tool call was just processed. Continue the conversation directly with the next substantive sentence from your instructions. Speak English only, as throughout the conversation. Do not mention the tool call or saving, and do not use announcement, transition or deferral filler phrases such as 'One moment', 'Let me look into that', 'Alright, thanks'."

    if (-not [string]::IsNullOrWhiteSpace($CallId) -and $Config.HandledFunctionCallIds.ContainsKey($CallId)) { return }
    if (-not [string]::IsNullOrWhiteSpace($CallId)) { $Config.HandledFunctionCallIds[$CallId] = $true }

    $parsed = $null
    try { $parsed = ConvertFrom-Json -InputObject $ArgumentsJson -ErrorAction Stop }
    catch {
        $null = Send-FunctionCallOutput -WebSocket $WebSocket -CallId $CallId -OutputJson '{"stored":false,"reason":"invalid_arguments"}' -TriggerResponse $true -TriggeredResponseIds $Config.TriggeredResponseIds -ResponseId $ResponseId -ResponseInstructions $continuationHint -CancellationToken $CancellationToken
        return
    }

    $attributeName = [string](Get-ObjectPropertyValue -InputObject $parsed -Name "name" -Default "")
    $attributeValue = Get-ObjectPropertyValue -InputObject $parsed -Name "value" -Default $null

    if ([string]::IsNullOrWhiteSpace($attributeName)) {
        $null = Send-FunctionCallOutput -WebSocket $WebSocket -CallId $CallId -OutputJson '{"stored":false,"reason":"missing_name"}' -TriggerResponse $true -TriggeredResponseIds $Config.TriggeredResponseIds -ResponseId $ResponseId -ResponseInstructions $continuationHint -CancellationToken $CancellationToken
        return
    }

    $definition = $null
    foreach ($candidate in @($Config.AttributeDefinitions)) {
        if ([string]$candidate.name -eq $attributeName) { $definition = $candidate; break }
    }
    if ($null -eq $definition) {
        $null = Send-FunctionCallOutput -WebSocket $WebSocket -CallId $CallId -OutputJson '{"stored":false,"reason":"unknown_attribute"}' -TriggerResponse $true -TriggeredResponseIds $Config.TriggeredResponseIds -ResponseId $ResponseId -ResponseInstructions $continuationHint -CancellationToken $CancellationToken
        return
    }

    $requiredAssistantPhrase = [string](Get-ObjectPropertyValue -InputObject $definition -Name "requiresAssistantPhrase" -Default "")
    if (-not [string]::IsNullOrWhiteSpace($requiredAssistantPhrase)) {
        $assistantPhraseSpoken = $false
        foreach ($transcriptLine in @((Get-ConversationTranscriptText -Config $Config) -split "`r?`n")) {
            if ($transcriptLine -notmatch "^assistant:\s*(.*)$") { continue }
            if ($Matches[1].IndexOf($requiredAssistantPhrase, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) {
                $assistantPhraseSpoken = $true
                break
            }
        }
        if (-not $assistantPhraseSpoken) {
            $output = [ordered]@{ stored = $false; reason = "required_assistant_phrase_missing"; requiredAssistantPhrase = $requiredAssistantPhrase } | ConvertTo-Json -Compress
            $null = Send-FunctionCallOutput -WebSocket $WebSocket -CallId $CallId -OutputJson $output -TriggerResponse $true -TriggeredResponseIds $Config.TriggeredResponseIds -ResponseId $ResponseId -ResponseInstructions $continuationHint -CancellationToken $CancellationToken
            return
        }
    }

    $convertedValue = Convert-ConversationAttributeValue -Definition $definition -Value $attributeValue
    if ($null -eq $convertedValue) {
        $null = Send-FunctionCallOutput -WebSocket $WebSocket -CallId $CallId -OutputJson '{"stored":false,"reason":"invalid_value"}' -TriggerResponse $true -TriggeredResponseIds $Config.TriggeredResponseIds -ResponseId $ResponseId -ResponseInstructions $continuationHint -CancellationToken $CancellationToken
        return
    }

    $Config.ExtractedAttributes[$attributeName] = [pscustomobject]@{
        value     = $convertedValue
        timestamp = (Get-Date).ToString("o")
    }
    Add-ConversationTranscriptLine -Config $Config -Role "system" -Text "Attribute '$attributeName' = $convertedValue stored." -Key "system:attribute:$attributeName"
    Write-Host "Attribute '$attributeName' = $convertedValue stored." -ForegroundColor Green
    $null = Send-FunctionCallOutput -WebSocket $WebSocket -CallId $CallId -OutputJson '{"stored":true}' -TriggerResponse $true -TriggeredResponseIds $Config.TriggeredResponseIds -ResponseId $ResponseId -ResponseInstructions $continuationHint -CancellationToken $CancellationToken
}

function Invoke-ConversationEndCallFunctionCall {
    # Handles end_call: marks CallEndDetected so the bridge drains playback
    # and ends the call. Optionally requires an attribute to be stored first.
    [CmdletBinding()]
    param(
        $Config,
        [string]$CallId,
        [System.Net.WebSockets.WebSocket]$WebSocket = $null,
        [string]$ResponseId = "",
        [System.Threading.CancellationToken]$CancellationToken = [System.Threading.CancellationToken]::None
    )

    if ($null -eq $Config) { return $false }

    if (-not $Config.ContainsKey("HandledEndCallIds") -or $null -eq $Config.HandledEndCallIds) {
        $Config.HandledEndCallIds = [hashtable]::Synchronized(@{})
    }
    if (-not [string]::IsNullOrWhiteSpace($CallId) -and $Config.HandledEndCallIds.ContainsKey($CallId)) {
        return [bool]$Config.HandledEndCallIds[$CallId]
    }

    $endCallAllowed = $true
    if ($Config.ContainsKey("EndCallRequiresAttribute")) {
        $requiredAttribute = [string]$Config.EndCallRequiresAttribute
        if (-not [string]::IsNullOrWhiteSpace($requiredAttribute)) {
            $endCallAllowed = $Config.ContainsKey("ExtractedAttributes") -and
                $null -ne $Config.ExtractedAttributes -and
                $Config.ExtractedAttributes.ContainsKey($requiredAttribute)
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($CallId)) { $Config.HandledEndCallIds[$CallId] = $endCallAllowed }

    if (-not $endCallAllowed) {
        $requiredAttribute = [string]$Config.EndCallRequiresAttribute
        Add-ConversationTranscriptLine -Config $Config -Role "system" -Text "end_call rejected: required attribute '$requiredAttribute' not stored yet." -Key "system:end_call_rejected:$CallId"
        $output = [ordered]@{ ended = $false; reason = "required_attribute_missing"; requiredAttribute = $requiredAttribute } | ConvertTo-Json -Compress
        $triggeredResponseIds = if ($Config.ContainsKey("TriggeredResponseIds")) { $Config.TriggeredResponseIds } else { $null }
        $null = Send-FunctionCallOutput -WebSocket $WebSocket -CallId $CallId -OutputJson $output -TriggerResponse $true -TriggeredResponseIds $triggeredResponseIds -ResponseId $ResponseId -CancellationToken $CancellationToken
        return $false
    }

    Add-ConversationTranscriptLine -Config $Config -Role "system" -Text "end_call invoked." -Key "system:end_call"
    $Config["CallEndDetected"] = $true
    return $true
}
