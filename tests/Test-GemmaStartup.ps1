#requires -Version 5.1
$ErrorActionPreference = 'Stop'

$entryPoint = Join-Path $PSScriptRoot '..\gemma\gemma.ps1'
$resolvedEntryPoint = (Resolve-Path -LiteralPath $entryPoint -ErrorAction Stop).Path

# Load the real entry point in one-shot quit mode without making an API request.
. $resolvedEntryPoint -Prompt '.q'

$toolFunction = Get-Command -Name 'Get-GemmaToolConfiguration' -CommandType Function -ErrorAction SilentlyContinue
if ($null -eq $toolFunction) {
    throw 'GEMMA startup did not leave Get-GemmaToolConfiguration available to the chat loop.'
}

# web_search is intentionally always declared. Local file requests must also
# receive run_powershell; the presence of web_search must not suppress it.
$toolSet = Get-GemmaToolConfiguration -InputText 'list files'
$toolNames = @($toolSet.Tools[0].functionDeclarations | ForEach-Object { [string]$_.name })
if ($toolNames -notcontains 'run_powershell' -or $toolNames -notcontains 'web_search') {
    throw ('GEMMA tool registry returned an unexpected declaration set for "list files": {0}' -f ($toolNames -join ', '))
}

# Search intent is model-driven, not gated by the removed keyword preflight.
$searchRequest = Get-Command -Name 'Invoke-GemmaAntigravitySearchRequest' -CommandType Function -ErrorAction SilentlyContinue
if ($null -eq $searchRequest -or $searchRequest.ScriptBlock.ToString() -notmatch "RequestType\s+'web_search'") {
    throw 'Antigravity Search must use the dedicated web_search request type.'
}

# Verify the Antigravity request envelope while preserving agent as the default.
$oldSearchTokenFiles = (Get-Command Get-AntigravityTokenFiles -CommandType Function).ScriptBlock
$oldSearchAccessToken = (Get-Command Get-AntigravityAccessToken -CommandType Function).ScriptBlock
$oldSearchProjectForFile = (Get-Command Get-AntigravityProjectForTokenFile -CommandType Function).ScriptBlock
$oldSearchPost = (Get-Command Invoke-AntigravityPost -CommandType Function).ScriptBlock
$script:GemmaSearchEnvelopeTestCapture = $null
try {
    Set-Item -Path Function:\Get-AntigravityTokenFiles -Value { return @('test-token.json') } -Force
    Set-Item -Path Function:\Get-AntigravityAccessToken -Value { param([string]$Path) return 'test-access-token' } -Force
    Set-Item -Path Function:\Get-AntigravityProjectForTokenFile -Value { param([string]$TokenFile,[switch]$OpenValidation) return 'test-project' } -Force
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
    Set-Item -Path Function:\Get-AntigravityTokenFiles -Value $oldSearchTokenFiles -Force
    Set-Item -Path Function:\Get-AntigravityAccessToken -Value $oldSearchAccessToken -Force
    Set-Item -Path Function:\Get-AntigravityProjectForTokenFile -Value $oldSearchProjectForFile -Force
    Set-Item -Path Function:\Invoke-AntigravityPost -Value $oldSearchPost -Force
    Remove-Variable -Name GemmaSearchEnvelopeTestCapture -Scope Script -ErrorAction SilentlyContinue
}

Write-Host 'GEMMA Antigravity web_search routing and envelope checks passed.'
Write-Host 'GEMMA entry-point startup and tool registry smoke test passed.'
