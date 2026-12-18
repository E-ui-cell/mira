# GEMMA Google AI Studio bridge

This original PowerShell 5.1 implementation uses the signed-in AI Studio web session. The bridge itself does not read or send a Gemini Developer API key; Google still applies the access and quota available to the signed-in account.

The bridge has two layers:

- `AiStudio.psm1` reads selected dashboard RPCs and stores a session snapshot using Windows DPAPI.
- `AiStudioBrowser.psm1` launches a dedicated Chrome profile, captures the AI Studio cookies through local Chrome DevTools Protocol, and drives the official Speech page.

## First login

Start Gemma and run:

```text
.aistudio login
```

A separate Chrome window opens with a profile used only by Gemma. Sign in to Google, complete any MFA or account verification, and wait for AI Studio to finish loading. Return to the Gemma terminal and press Enter.

Gemma captures the browser's Google cookies locally. The cookie header is not printed and does not need to be copied into PowerShell or pasted into chat. Gemma saves an encrypted DPAPI snapshot for the current Windows account.

The dedicated browser profile is stored at:

```text
%USERPROFILE%\.gemma\aistudio\browser-profile
```

The encrypted session snapshot is stored at:

```text
%USERPROFILE%\.gemma\aistudio\session.dpapi
```

Account index defaults to `0`. Use `.aistudio login 1` only when the dedicated profile has multiple Google accounts and you need the second account. The DPAPI snapshot is tied to the same Windows user and machine. The browser profile is the live authentication source for Speech generation; the DPAPI copy is for the native PowerShell RPC layer. Google can expire or rotate the cookies, in which case run `.aistudio login` again.

Only Chrome is supported in this prototype. Gemma checks that an existing DevTools port is owned by Chrome running with the dedicated profile path. It refuses to attach to an ordinary Chrome debugging session.

Commands:

```text
.aistudio status
.aistudio login [auth-user-index]
.aistudio logout
```

`.aistudio logout` starts the dedicated profile when needed, clears its cookies, and removes the DPAPI snapshot. It does not delete the profile directory.

## TTS

`.speak` now uses the official AI Studio Speech page instead of the Gemini Developer API endpoint. It uses the selected TTS model and voice, applies Gemma's TTS direction/scene text, retrieves the generated WAV, writes it to the audio cache, and plays it.

```text
.speak
.replay
.stop
```

No Developer API key is read by this new TTS path. The first `.speak` requires `.aistudio login`; later calls reuse the dedicated Chrome profile. The cache has a new AI Studio namespace so old WAVs created through the Developer API are not mistaken for web-session-generated audio.

## Why the browser is required

AI Studio's Playground `GenerateContent` request requires fresh BotGuard/WAA proof bound to the exact request. A plain PowerShell HTTP POST with copied cookies is not enough. This prototype lets the official Speech page create its own proof and submit the protected request. Gemma then retrieves the page's audio Blob over its local DevTools connection.

This is API-backed generation through the official web application's WAA lifecycle. It is not a standalone PowerShell BotGuard implementation and it does not send a raw `GenerateContent` POST from PowerShell. The DevTools endpoint is bound to `127.0.0.1` and is checked against the dedicated Chrome profile before Gemma attaches.

The prototype controls the Speech page's transcript, voice, style and Run action. Its selectors are based on a reverse-engineered AI Studio reference implementation; the authenticated Google page's live DOM has not yet been validated in this environment. Those private page details can change without notice, so the first account-backed `.speak` run is the acceptance test.

## Dashboard read functions

Import the read module directly for protocol research:

```powershell
Import-Module .\gemma\aistudio\AiStudio.psm1 -Force
Get-GemmaAiStudioSession
Get-GemmaAiStudioModels
Get-GemmaAiStudioPrompts
Get-GemmaAiStudioPrompt -Id '<prompt-id>'
Get-GemmaAiStudioBenefitTier
Get-GemmaAiStudioPreferences
Get-GemmaAiStudioIncidents
Get-GemmaAiStudioLoggingContext
Get-GemmaAiStudioUserRestrictions
Get-GemmaAiStudioRecentItems
Get-GemmaAiStudioBuildApps
Get-GemmaAiStudioGalleryApps
Get-GemmaAiStudioDashboardSnapshot -IncludeBuild
```

The generic RPC transport is also exposed, but only use method names and request bodies whose schemas have been established:

```powershell
Invoke-GemmaAiStudioRpc -Method 'ListModels' -Body @()
```

## Current limits

Implemented: dedicated Chrome login, local cookie capture, DPAPI session persistence, dashboard read calls, Gemma login/status/logout commands, AI Studio Speech generation, audio retrieval, WAV caching, and offline PS 5.1 tests.

Not implemented: standalone PowerShell WAA proof generation, direct native PowerShell `GenerateContent` POST, general Playground chat, image/video/music generation, Live, Google tools, or Build write operations. Automatic handling of CAPTCHA, MFA interruptions, consent dialogs, and arbitrary AI Studio UI changes is not guaranteed.

CI verifies PowerShell 5.1 parsing and offline helper tests on Windows Server 2022. It does not validate a real Google account, current quota, Chrome on your PC, or live audio output. Windows 7 runtime compatibility has not been validated.