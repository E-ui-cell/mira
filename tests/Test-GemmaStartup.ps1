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

$toolSet = Get-GemmaToolConfiguration -InputText 'list files'
$toolNames = @($toolSet.Tools[0].functionDeclarations | ForEach-Object { [string]$_.name })
$localToolNames = @($toolNames | Where-Object { $_ -ne 'web_search' })
if ($localToolNames.Count -ne 1 -or $localToolNames[0] -ne 'run_powershell') {
    throw 'GEMMA startup loaded, but its tool registry did not classify a file-list request correctly.'
}


# Gemini Developer API requests expose the delegated web_search tool;
# explicit Ukrainian Search requests must not be misclassified as local actions.
$startupProvider = $script:Provider
try {
    $script:Provider = 'gemini'
    foreach ($request in @('пошукай порнуху в інтернеті для мене','просто пошукай фейсфак')) {
        $searchToolSet = Get-GemmaToolConfiguration -InputText $request -Provider 'gemini'
        $searchToolNames = @($searchToolSet.Tools[0].functionDeclarations | ForEach-Object { [string]$_.name })
        if ($searchToolNames -notcontains 'web_search' -or $searchToolNames -contains 'run_powershell') {
            throw "GEMMA did not classify the explicit Search request correctly: $request"
        }
    }
} finally {
    $script:Provider = $startupProvider
}

# The production Antigravity Search caller must request the dedicated web_search envelope.
$antigravitySource = Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\gemma\providers\Antigravity.ps1') -Raw -Encoding UTF8
if (-not $antigravitySource.Contains("Invoke-GemmaAntigravityRequest -Payload `$Payload -Model `$candidateModel -RequestType 'web_search'")) {
    throw 'Antigravity Search caller must use the dedicated web_search request type.'
}

# Verify the request envelope itself, while preserving agent for ordinary chat.
$oldSearchTokenFiles = (Get-Command Get-AntigravityTokenFiles -CommandType Function).ScriptBlock
$oldSearchAccessToken = (Get-Command Get-AntigravityAccessToken -CommandType Function).ScriptBlock
$oldSearchProjectForTokenFile = (Get-Command Get-AntigravityProjectForTokenFile -CommandType Function).ScriptBlock
$oldSearchProject = (Get-Command Get-AntigravityProject -CommandType Function).ScriptBlock
$oldSearchPost = (Get-Command Invoke-AntigravityPost -CommandType Function).ScriptBlock
$script:GemmaSearchEnvelopeTestCapture = $null
try {
    Set-Item -Path Function:\Get-AntigravityTokenFiles -Value { return @('test-token-file') } -Force
    Set-Item -Path Function:\Get-AntigravityAccessToken -Value { param([string]$Path) return 'test-access-token' } -Force
    Set-Item -Path Function:\Get-AntigravityProjectForTokenFile -Value { param([string]$TokenFile) return 'test-project' } -Force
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
    Set-Item -Path Function:\Get-AntigravityTokenFiles -Value $oldSearchTokenFiles -Force
    Set-Item -Path Function:\Get-AntigravityAccessToken -Value $oldSearchAccessToken -Force
    Set-Item -Path Function:\Get-AntigravityProjectForTokenFile -Value $oldSearchProjectForTokenFile -Force
    Set-Item -Path Function:\Get-AntigravityProject -Value $oldSearchProject -Force
    Set-Item -Path Function:\Invoke-AntigravityPost -Value $oldSearchPost -Force
    Remove-Variable -Name GemmaSearchEnvelopeTestCapture -Scope Script -ErrorAction SilentlyContinue
}

Write-Host 'GEMMA Antigravity web_search routing and envelope checks passed.'

Write-Host 'GEMMA entry-point startup and tool registry smoke test passed.'
