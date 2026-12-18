#requires -Version 5.1
$ErrorActionPreference = 'Stop'

$modulePath = Join-Path $PSScriptRoot '..\gemma\aistudio\AiStudio.psm1'
Import-Module (Resolve-Path -LiteralPath $modulePath).Path -Force

function Assert-AiStudioTest {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

$decoded = ConvertFrom-GemmaAiStudioJson -Text '[,[13,"permission denied"]]'
Assert-AiStudioTest ($decoded.Count -eq 2 -and $null -eq $decoded[0]) 'Leading elided array slot was not normalized.'
Assert-AiStudioTest ($decoded[1][0] -eq 13 -and $decoded[1][1] -eq 'permission denied') 'Nested RPC error array was not preserved.'

$decoded = ConvertFrom-GemmaAiStudioJson -Text '[[1,,3,],["literal , , text"]]'
Assert-AiStudioTest ($decoded[0].Count -eq 3) 'Middle elided slot or trailing comma produced the wrong array length.'
Assert-AiStudioTest ($null -eq $decoded[0][1] -and $decoded[0][2] -eq 3) 'Middle elided slot was not converted to null.'
Assert-AiStudioTest ($decoded[1][0] -eq 'literal , , text') 'Comma normalization modified a string value.'

$decoded = ConvertFrom-GemmaAiStudioJson -Text ")]}'[null,[7,""denied""]]"
Assert-AiStudioTest ($decoded[1][0] -eq 7) 'XSSI-prefixed response was not decoded.'

$session = New-GemmaAiStudioSession -CookieHeader 'SID=sid-value; SAPISID=sapi-value; __Secure-1PAPISID=one-value; __Secure-3PAPISID=three-value' -WebAppKey 'web-app-key' -AuthUser 1
$auth = Get-GemmaAiStudioAuthorizationHeader -Session $session -Timestamp 1700000000
Assert-AiStudioTest ($auth -match '^SAPISIDHASH 1700000000_[0-9a-f]{40}') 'Primary SAPISID signature has an unexpected format.'
Assert-AiStudioTest ($auth -match 'SAPISID1PHASH 1700000000_[0-9a-f]{40}') 'First-party SAPISID signature is missing.'
Assert-AiStudioTest ($auth -match 'SAPISID3PHASH 1700000000_[0-9a-f]{40}') 'Third-party SAPISID signature is missing.'
Assert-AiStudioTest ($session.AuthUser -eq 1 -and $session.Cookies.Count -eq 4) 'Session metadata or cookie parsing failed.'


# Cookies must be attached through CookieContainer and scoped to Google hosts.
$cookieContainer = New-GemmaAiStudioCookieContainer -Session $session
$studioCookieHeader = $cookieContainer.GetCookieHeader([Uri]'https://aistudio.google.com/')
$rpcCookieHeader = $cookieContainer.GetCookieHeader([Uri]'https://alkalimakersuite-pa.clients6.google.com/')
$otherCookieHeader = $cookieContainer.GetCookieHeader([Uri]'https://example.net/')
Assert-AiStudioTest ($studioCookieHeader -match 'SAPISID=sapi-value') 'CookieContainer did not send session cookies to AI Studio.'
Assert-AiStudioTest ($rpcCookieHeader -match 'SAPISID=sapi-value') 'CookieContainer did not send session cookies to MakerSuite RPC.'
Assert-AiStudioTest ([string]::IsNullOrEmpty($otherCookieHeader)) 'Google session cookies leaked to a non-Google host.'

$rpcError = ConvertFrom-GemmaAiStudioRpcError -Data $decoded
Assert-AiStudioTest ($null -ne $rpcError -and $rpcError.Code -eq 7 -and $rpcError.Message -eq 'denied') 'RPC error tuple was not recognized.'



# Account benefit enum and Build app-list request layout are protocol evidence.
$expectedTiers = @('Free','Pro','Ultra','Plus')
for ($tierValue = 0; $tierValue -le 3; $tierValue++) {
    $tierResult = ConvertFrom-GemmaAiStudioBenefitTier -Data ([object[]]@($tierValue))
    Assert-AiStudioTest ($tierResult.Value -eq $tierValue -and $tierResult.Tier -eq $expectedTiers[$tierValue]) 'Benefit tier enum mapping changed.'
}
$emptyTierData = New-Object 'object[]' 0
$emptyTier = ConvertFrom-GemmaAiStudioBenefitTier -Data $emptyTierData
Assert-AiStudioTest ($emptyTier.Value -eq 0 -and $emptyTier.Tier -eq 'Free') 'An omitted benefit tier must decode as Free.'
$nullTier = ConvertFrom-GemmaAiStudioBenefitTier -Data ([object[]]@($null))
Assert-AiStudioTest ($nullTier.Tier -eq 'Free') 'A null benefit tier must decode as Free.'
$unknownTierRejected = $false
try { [void](ConvertFrom-GemmaAiStudioBenefitTier -Data ([object[]]@(4))) } catch { $unknownTierRejected = $true }
Assert-AiStudioTest $unknownTierRejected 'An unknown benefit tier enum was silently accepted.'

$appRequest = New-GemmaAiStudioListAppsRequest -PageSize 250
Assert-AiStudioTest ($appRequest.Count -eq 3 -and $appRequest[0].Count -eq 1 -and
    $appRequest[0][0] -eq 250 -and $appRequest[1].Count -eq 1 -and
    $appRequest[1][0] -is [System.Array] -and $appRequest[1][0].Count -eq 0 -and
    $appRequest[2] -eq 0) 'ListApplets request did not preserve its nested empty-array shape.'
$appRequestJson = ConvertTo-Json -InputObject $appRequest -Depth 10 -Compress
Assert-AiStudioTest ($appRequestJson -eq '[[250],[[]],0]') ('ListApplets request JSON did not match the observed wire layout. Actual: ' + $appRequestJson)

# DPAPI storage must not leave the raw cookie header or web-client key on disk.
$tempSessionPath = Join-Path $env:TEMP ('gemma-aistudio-' + [Guid]::NewGuid().ToString('N') + '.dpapi')
$cookieText = 'SID=sid-value; SAPISID=sapi-value; __Secure-1PAPISID=one-value'
$secureCookieText = ConvertTo-SecureString -String $cookieText -AsPlainText -Force
try {
    $saved = Set-GemmaAiStudioSession -CookieHeader $secureCookieText -WebAppKey 'web-app-key' -AuthUser 1 -Path $tempSessionPath
    Assert-AiStudioTest ($saved.Saved -and (Test-Path -LiteralPath $tempSessionPath)) 'Session was not saved.'
    $ciphertext = Get-Content -LiteralPath $tempSessionPath -Raw
    Assert-AiStudioTest ($ciphertext -notmatch 'sapi-value|web-app-key') 'Session file contains plaintext credentials.'
    $restored = Import-GemmaAiStudioSession -Path $tempSessionPath
    Assert-AiStudioTest ($restored.Cookies['SAPISID'] -eq 'sapi-value') 'DPAPI session restore lost the SAPISID cookie.'
    Assert-AiStudioTest ($restored.WebAppKey -eq 'web-app-key' -and $restored.AuthUser -eq 1) 'DPAPI session restore lost session metadata.'
} finally {
    Remove-GemmaAiStudioSession -Path $tempSessionPath | Out-Null
}

$moduleText = Get-Content -LiteralPath (Resolve-Path -LiteralPath $modulePath).Path -Raw -Encoding UTF8
Assert-AiStudioTest ($moduleText -notmatch 'AIza[0-9A-Za-z_-]{35}') 'A Google API key literal must not be embedded in the module.'
Assert-AiStudioTest ($moduleText -notmatch 'generativelanguage\.googleapis\.com') 'The module must not fall back to the public Gemini API.'

Remove-Module AiStudio -ErrorAction SilentlyContinue
Write-Host 'GEMMA AI Studio protocol module unit checks passed.'
