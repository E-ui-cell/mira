#requires -Version 5.1
$ErrorActionPreference = 'Stop'

$entryPoint = Join-Path $PSScriptRoot '..\gemma\gemma.ps1'
$resolvedEntryPoint = (Resolve-Path -LiteralPath $entryPoint -ErrorAction Stop).Path

# Dot-source the real entry point in one-shot quit mode. This loads the same
# files and scopes as an interactive launch without making an API request.
. $resolvedEntryPoint -Prompt '.q'

$toolFunction = Get-Command -Name 'Get-GemmaToolConfiguration' -CommandType Function -ErrorAction SilentlyContinue
if ($null -eq $toolFunction) {
    throw 'GEMMA startup did not leave Get-GemmaToolConfiguration available to the chat loop.'
}

# Task 7 (job list): the full toolset is always declared in normal mode; the model
# selects tools from descriptions instead of brittle keyword gating.
$toolSet = Get-GemmaToolConfiguration -InputText 'list files'
$toolNames = @($toolSet.Tools[0].functionDeclarations | ForEach-Object { [string]$_.name })
if ($toolNames.Count -ne 8) {
    throw "GEMMA startup loaded, but the tool registry declared $($toolNames.Count) tools; expected the full set of 8."
}
foreach ($expectedTool in @('screenshot','get_current_datetime','run_powershell','run_cmd','windows_action','quick_web','get_skill','web_search')) {
    if ($toolNames -notcontains $expectedTool) {
        throw "GEMMA tool registry is missing the '$expectedTool' tool."
    }
}
# Command-generation mode must still expose no tools.
$oldCommandMode = $script:CommandMode
try {
    $script:CommandMode = $true
    $cmdToolSet = Get-GemmaToolConfiguration -InputText 'list files'
    if ($null -ne $cmdToolSet.Tools) {
        throw 'Command mode must not expose tool declarations.'
    }
} finally {
    $script:CommandMode = $oldCommandMode
}


# The production Search caller must request the dedicated web_search envelope.
# (The former second $searchPayload caller was removed by the grounding rewrite;)
$antigravitySource = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\gemma\providers\Antigravity.ps1') -Raw -Encoding UTF8
if (-not $antigravitySource.Contains("Invoke-GemmaAntigravityRequest -Payload `$Payload -Model `$candidateModel -RequestType 'web_search'")) {
    throw 'The Antigravity Search caller must use the dedicated web_search request type.'
}

# Verify the request envelope itself, while preserving agent for ordinary chat.
$oldSearchAccessToken = (Get-Command Get-AntigravityAccessToken -CommandType Function).ScriptBlock
$oldSearchProject = (Get-Command Get-AntigravityProject -CommandType Function).ScriptBlock
$oldSearchPost = (Get-Command Invoke-AntigravityPost -CommandType Function).ScriptBlock
$script:GemmaSearchEnvelopeTestCapture = $null
try {
    Set-Item -Path Function:\Get-AntigravityAccessToken -Value { return 'test-access-token' } -Force
    Set-Item -Path Function:\Get-AntigravityProject -Value { return 'test-project' } -Force
    Set-Item -Path Function:\Invoke-AntigravityPost -Value {
        param([string]$Method,[hashtable]$Body,[string]$AccessToken)
        $script:GemmaSearchEnvelopeTestCapture = $Body
        return @{ response = @{ candidates = @() } }
    } -Force

    $envelopePayload = [ordered]@{
        systemInstruction = @{ role = 'user'; parts = @(@{ text = 'test search' }) }
        contents = @(@{ role = 'user'; parts = @(@{ text = 'search test' }) })
        tools = @(@{ googleSearch = @{} })
    }
    [void](Invoke-GemmaAntigravityRequest -Payload $envelopePayload -Model 'gemini-3.1-flash-lite' -RequestType 'web_search')
    if ($script:GemmaSearchEnvelopeTestCapture.requestType -ne 'web_search' -or
        $script:GemmaSearchEnvelopeTestCapture.request.tools[0].Contains('googleSearch') -ne $true) {
        throw 'Antigravity Search did not build a web_search envelope with googleSearch.'
    }

    [void](Invoke-GemmaAntigravityRequest -Payload $envelopePayload -Model 'gemini-3.1-flash-lite')
    if ($script:GemmaSearchEnvelopeTestCapture.requestType -ne 'agent') {
        throw 'The default Antigravity request type changed from agent for ordinary chat.'
    }
} finally {
    Set-Item -Path Function:\Get-AntigravityAccessToken -Value $oldSearchAccessToken -Force
    Set-Item -Path Function:\Get-AntigravityProject -Value $oldSearchProject -Force
    Set-Item -Path Function:\Invoke-AntigravityPost -Value $oldSearchPost -Force
    Remove-Variable -Name GemmaSearchEnvelopeTestCapture -Scope Script -ErrorAction SilentlyContinue
}

Write-Host 'GEMMA Antigravity web_search routing and envelope checks passed.'

Write-Host 'GEMMA entry-point startup and tool registry smoke test passed.'
