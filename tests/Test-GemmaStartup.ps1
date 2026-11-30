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
if ($toolNames.Count -ne 1 -or $toolNames[0] -ne 'run_powershell') {
    throw 'GEMMA startup loaded, but its tool registry did not classify a file-list request correctly.'
}

Write-Host 'GEMMA entry-point startup and tool registry smoke test passed.'
