# AI Studio web-session module

This is an original PowerShell implementation for the Google AI Studio web application.
It is not a wrapper around the public Gemini Developer API and does not require a
user-created Gemini API key for the dashboard read calls implemented so far.

The module is an early, read-oriented layer. It calls observed MakerSuite RPCs using
the signed-in Google web session. Those RPCs are undocumented and may change.

## Load

From the repository root:

\`\`\`powershell
Import-Module .\gemma\aistudio\AiStudio.psm1 -Force
\`\`\`

## First-time session setup

1. Sign in to [Google AI Studio](https://aistudio.google.com) in Chrome.
2. Open Chrome DevTools, select Network, and reload AI Studio.
3. Find an authenticated MakerSuite request such as \`ListModels\`.
4. Copy that request's \`Cookie\` request-header value.
5. In PowerShell, run:

\`\`\`powershell
Connect-GemmaAiStudio -AuthUser 0
\`\`\`

The command asks for the cookie header using a concealed prompt. Paste it into the
PowerShell prompt, not into chat, source files, or logs. The value is held briefly in
memory and saved using Windows DPAPI for the current Windows user.

If automatic discovery of the AI Studio web-client key fails, the command can accept
that web-client key explicitly:

\`\`\`powershell
Connect-GemmaAiStudio -AuthUser 0 -WebAppKey '<web-client-key>'
\`\`\`

This is the key used by the AI Studio web application, not a personal Gemini Developer
API key. Do not substitute a key from the user's Developer API project.

The default account index is \`0\`. Use the index matching the signed-in account's
\`/u/N/\` route when multiple Google accounts are active in the browser.

The encrypted session is stored at:

\`\`\`text
%USERPROFILE%\.gemma\aistudio\session.dpapi
\`\`\`

The file is encrypted for the current Windows user and machine context. It is not
portable to another Windows account or computer. The session can expire or Google
may rotate its cookies; connect again when requests begin returning authentication
errors.

## Read operations currently implemented

\`\`\`powershell
# Check saved-session metadata without displaying credentials
Get-GemmaAiStudioSession

# Read the model picker catalogue
Get-GemmaAiStudioModels

# Read saved prompts
Get-GemmaAiStudioPrompts

# Retrieve one saved prompt by ID (currently returns the raw decoded RPC response)
Get-GemmaAiStudioPrompt -Id '<prompt-id>'

# Account benefits and user preferences
Get-GemmaAiStudioBenefitTier
Get-GemmaAiStudioPreferences

# Dashboard-adjacent information
Get-GemmaAiStudioIncidents
Get-GemmaAiStudioLoggingContext
Get-GemmaAiStudioUserRestrictions
Get-GemmaAiStudioRecentItems

# Build and gallery reads
Get-GemmaAiStudioBuildApps
Get-GemmaAiStudioGalleryApps

# Collect the current read-only dashboard snapshot.
# Each section reports Succeeded/Data/Error independently.
Get-GemmaAiStudioDashboardSnapshot -IncludeBuild
\`\`\`

\`Get-GemmaAiStudioDashboardSnapshot\` performs sequential read calls. It does not
silently replace a failed section with fabricated data. Inspect each section's
\`Succeeded\` and \`Error\` fields.

The generic transport is also exposed for protocol research:

\`\`\`powershell
Invoke-GemmaAiStudioRpc -Method 'ListModels' -Body @()
\`\`\`

Only use method names and request bodies whose schemas have been established. A
successful response from one read method does not prove that another method uses the
same body or transport.

## Current boundaries

Implemented:
- SAPISID-based request authorization.
- Signed-in web-session persistence using DPAPI.
- AI Studio web-client key discovery from the public page, with an explicit override.
- JSON+protobuf sparse-array response decoding.
- Read calls for models, preferences, prompts, benefits, incidents, recent items,
  Build app listings and gallery entries.
- Per-section partial results for the dashboard snapshot.

Not implemented yet:
- Automatic Chrome/Edge session extraction or login.
- Normal Playground text/chat generation.
- Fresh WAA/BotGuard proof generation for \`GenerateContent\`.
- Chat history creation, updates, deletes, and prompt-library writes.
- Google Drive file upload/download and complete file management.
- Search/grounding execution, Code Execution, Maps and other Google tool flows.
- Build app creation/updates and other write operations.
- Image, audio, video, music, transcription, or Live generation.
- Gemma command-loop integration.

Generation is intentionally not faked through a normal HTTP RPC call. Observed
GenerateContent requests require fresh, request-bound WAA proof. That work is a
separate subsystem.

This module targets Windows PowerShell 5.1 syntax. The automated checks currently run
on a Windows Server 2022 PowerShell 5.1 runner. Windows 7 execution has not been
validated. The AI Studio interfaces used here are private and unsupported by Google,
so compatibility with future changes is not guaranteed.
