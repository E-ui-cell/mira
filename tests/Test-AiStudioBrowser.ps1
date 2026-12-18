#requires -Version 5.1
$ErrorActionPreference = 'Stop'

$modulePath = Join-Path $PSScriptRoot '..\gemma\aistudio\AiStudioBrowser.psm1'
Import-Module (Resolve-Path -LiteralPath $modulePath).Path -Force

function Assert-AiStudioBrowserTest {
    param([bool]$Condition,[string]$Message)
    if (-not $Condition) { throw $Message }
}

$url = New-GemmaAiStudioSpeechPageUrl -Model 'gemini-3.8-flash-tts' -AuthUser 1
Assert-AiStudioBrowserTest ($url -eq 'https://aistudio.google.com/u/1/generate-speech?model=gemini-3.8-flash-tts') 'Speech page URL is not built correctly.'

$invalidModelRejected = $false
try { [void](New-GemmaAiStudioSpeechPageUrl -Model 'bad/model') } catch { $invalidModelRejected = $true }
Assert-AiStudioBrowserTest $invalidModelRejected 'Speech URL accepted an invalid model identifier.'

$validWave = New-Object byte[] 44
[Array]::Copy([Text.Encoding]::ASCII.GetBytes('RIFF'),0,$validWave,0,4)
[Array]::Copy([Text.Encoding]::ASCII.GetBytes('WAVE'),0,$validWave,8,4)
Assert-AiStudioBrowserTest (Test-GemmaAiStudioWaveBytes -Bytes $validWave) 'Valid minimal WAV header was rejected.'

$badWave = New-Object byte[] 44
Assert-AiStudioBrowserTest (-not (Test-GemmaAiStudioWaveBytes -Bytes $badWave)) 'Invalid WAV header was accepted.'

$exported = @('Connect-GemmaAiStudio','Get-GemmaAiStudioBrowserStatus','Remove-GemmaAiStudioBrowserSession','Invoke-GemmaAiStudioSpeechPage','Invoke-GemmaAiStudioCommand')
foreach ($name in $exported) {
    Assert-AiStudioBrowserTest ([bool](Get-Command $name -ErrorAction SilentlyContinue)) ("Browser bridge did not export " + $name)
}

$browserText = Get-Content -LiteralPath (Resolve-Path -LiteralPath $modulePath).Path -Raw -Encoding UTF8
Assert-AiStudioBrowserTest ($browserText -match '--remote-debugging-address=127\.0\.0\.1') 'Browser debugging endpoint must bind to loopback.'
Assert-AiStudioBrowserTest ($browserText -match 'Network\.getCookies') 'Browser session capture does not use the local DevTools cookie interface.'
Assert-AiStudioBrowserTest ($browserText -match 'Set-CoreGemmaAiStudioSession') 'Browser login does not persist the session through the DPAPI session module.'
Assert-AiStudioBrowserTest ($browserText -match 'Get-GemmaAiStudioDevToolsOwner') 'The browser bridge does not verify the dedicated Chrome profile owner.'
Assert-AiStudioBrowserTest ($browserText -match 'Network\.clearBrowserCookies') 'Logout does not clear the dedicated Chrome profile cookies.'
Assert-AiStudioBrowserTest ($browserText -match 'speech-block-card \.voice-style-dropdown button') 'The speech style selector does not match the AI Studio Speech page.'
Assert-AiStudioBrowserTest ($browserText -match 'button\.ms-button-borderless\.ms-button-icon\[aria-disabled=') 'TTS does not reset an existing Speech page session before generating.'

$ttsPath = Join-Path $PSScriptRoot '..\gemma\agent\Tts.ps1'
$ttsText = Get-Content -LiteralPath $ttsPath -Raw -Encoding UTF8
Assert-AiStudioBrowserTest ($ttsText -match 'Invoke-GemmaAiStudioSpeechPage') 'Gemma TTS is not routed through the AI Studio browser bridge.'
Assert-AiStudioBrowserTest ($ttsText -notmatch 'generativelanguage\.googleapis\.com|Get-GeminiApiKeys|Invoke-GemmaTtsWithKeyRotation') 'Legacy Gemini Developer API key TTS code remains.'

Remove-Module AiStudioBrowser -ErrorAction SilentlyContinue
Remove-Module AiStudio -ErrorAction SilentlyContinue
Write-Host 'GEMMA AI Studio browser/TTS bridge unit checks passed.'
