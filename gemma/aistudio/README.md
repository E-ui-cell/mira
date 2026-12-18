# GEMMA Google AI Studio bridge

This is an original PowerShell 5.1 implementation. It uses the signed-in Google AI Studio web session and does not require a Gemini Developer API key for the Speech page flow.

The bridge has two layers:

- \`AiStudio.psm1\` reads selected AI Studio dashboard RPCs and stores a web session using Windows DPAPI.
- \`AiStudioBrowser.psm1\` opens a dedicated Chrome/Edge profile over a loopback-only Chrome DevTools Protocol connection. It captures the profile's AI Studio cookies and drives the official Speech page.

## Login from Gemma

Start Gemma and run:

\`\`\`text
.aistudio login
\`\`\`

A separate Chrome window opens with a dedicated profile. Sign in to Google and complete any account verification. Return to the Gemma terminal and press Enter when AI Studio is open. Gemma captures the relevant Google cookies from that browser profile and saves a DPAPI-protected session for the current Windows account.

Edge is also available:

\`\`\`text
.aistudio login edge
\`\`\`

The browser profile is separate from the user's normal browser profile. It is stored under:

\`\`\`text
%USERPROFILE%\.gemma\aistudio\browser-profile
\`\`\`

The encrypted cookie snapshot is stored at:

\`\`\`text
%USERPROFILE%\.gemma\aistudio\session.dpapi
\`\`\`

The DPAPI file is usable only by the same Windows user on the same machine. The browser profile is the live source of authentication for Speech generation; the DPAPI copy is a protected session snapshot for the PowerShell RPC layer. Google may expire or rotate cookies. Run \`.aistudio login\` again when the browser session expires.

Commands:

\`\`\`text
.aistudio status
.aistudio login [chrome|edge]
.aistudio logout
\`\`\`

\`.aistudio logout\` removes the DPAPI session and clears cookies from the active dedicated browser profile. It does not delete the browser profile directory.

## TTS

The \`.speak\` command now uses the AI Studio Speech page, not the Gemini Developer API endpoint. It uses the current configured TTS model and voice, applies the configured TTS direction/scene text, then stores the resulting WAV in the existing content-addressed cache.

\`\`\`text
.speak
.replay
.stop
\`\`\`

No Developer API key is read by the new TTS code. The first \`.speak\` requires a successful \`.aistudio login\`. Subsequent calls reuse the dedicated browser profile and the session already signed in there.

### Why a browser bridge is used

AI Studio's Playground \`GenerateContent\` request is protected by fresh, request-bound BotGuard/WAA proof. A normal PowerShell \`HttpWebRequest\` with copied cookies is not enough to reliably issue that request. This prototype lets the official AI Studio Speech page obtain its own proof and execute its own protected generation request. Gemma then reads the page's generated audio Blob over the local DevTools connection and writes the WAV cache file.

So this is API-backed generation through the official web application's WAA lifecycle, not a standalone PowerShell implementation of BotGuard and not a raw \`GenerateContent\` POST from PowerShell. The local browser connection is bound to \`127.0.0.1\`; it is not exposed on the network.

The bridge uses the page controls for the speech text, voice, style and Run action. Google can change its private page structure or WAA protocol without notice. The current selectors are based on the observed Speech page DOM and require an end-to-end account test.

## Dashboard read functions

Import the read module directly when doing protocol research:

\`\`\`powershell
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
\`\`\`

The generic RPC transport is exposed for research, but only call methods whose body schemas have been established:

\`\`\`powershell
Invoke-GemmaAiStudioRpc -Method 'ListModels' -Body @()
\`\`\`

## Current boundaries

Implemented:
- Local Chrome/Edge login using a separate browser profile.
- Cookie capture via local DevTools and DPAPI-protected session persistence.
- Dashboard read calls already listed in \`AiStudio.psm1\`.
- Gemma \`.aistudio login|status|logout\` commands.
- \`.speak\` through the AI Studio Speech page, with WAV retrieval and the existing audio cache.
- Offline PowerShell 5.1 tests for module parsing, URL construction, and WAV validation.

Not implemented:
- A standalone PowerShell WAA/BotGuard proof engine.
- Direct native PowerShell \`GenerateContent\` POST using a generated proof.
- General chat/Playground generation, image/video/music generation, Live, tools, or Build write operations.
- Automatic recovery from all Google UI changes, CAPTCHA, MFA interruptions, consent screens, or unexpected browser dialogs.

The code targets Windows PowerShell 5.1 syntax. The CI runner checks syntax and offline helper behavior on Windows Server 2022. That does not verify your Google account, current AI Studio quota, browser compatibility, or live speech generation. Windows 7 runtime compatibility is not yet validated.
