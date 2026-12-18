# GEMMA Google AI Studio protocol research

This directory contains an experimental PowerShell 5.1 implementation of selected AI Studio web-app RPCs. It is not connected to GEMMA's .speak command and does not provide an automatic Chrome login flow.

## Current TTS behavior

GEMMA's existing TTS implementation has been restored in gemma/agent/Tts.ps1. It uses the original Gemini API path and its existing model fallback, cache, and playback helpers. The proposed AI Studio TTS replacement was not validated against a live Google account and is not enabled.

## Session handling in the RPC module

AiStudio.psm1 can store a supplied AI Studio session locally using Windows DPAPI:

    Import-Module .\gemma\aistudio\AiStudio.psm1 -Force
    Connect-GemmaAiStudio

The current Connect-GemmaAiStudio implementation asks for a Cookie header copied from an authenticated AI Studio request. It does not read or reuse Chrome's default profile, does not open Chrome, and is not the login workflow requested for GEMMA. The saved session is tied to the current Windows user through DPAPI.

Session functions include:

    Get-GemmaAiStudioSession
    Set-GemmaAiStudioSession
    Import-GemmaAiStudioSession
    Remove-GemmaAiStudioSession

The module also exposes selected read-only dashboard RPCs:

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

## Not implemented

- Default Chrome profile login/session extraction.
- A browser-free, PowerShell-native WAA proof implementation for protected generation requests.
- AI Studio Speech generation wired into GEMMA.
- A verified live-session or live-audio test.

The previous separate-profile Chrome/CDP prototype has been removed because it did not meet the required login/session model and would have required Chrome to remain open during generation.

The protocol module is retained as research code only. Do not treat it as a completed TTS backend.
