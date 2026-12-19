[CmdletBinding()]
param(
    [Alias('p')][string]$Prompt,
    [Alias('e')][string]$ExplainCommand,
    [Parameter(ValueFromRemainingArguments = $true)][string[]]$RemainingArgs
)

$script:GemmaStartupProfile = ([string]$env:MIRA_PROFILE_STARTUP -eq '1')
if ($script:GemmaStartupProfile) {
    $script:GemmaStartupStopwatch = [Diagnostics.Stopwatch]::StartNew()
}

# Explorer's legacy "Run with PowerShell" association can append an
# execution-policy wrapper after -File. Capture and remove only that exact
# suffix before Gemma processes any remaining CLI arguments.
. (Join-Path $PSScriptRoot 'config\Cli.ps1')
$Prompt = Initialize-GemmaCliMode -Prompt $Prompt -ExplainCommand $ExplainCommand -RemainingArgs $RemainingArgs
$script:GemmaRoot = $PSScriptRoot
. (Join-Path $PSScriptRoot 'config\Defaults.ps1')
$script:GemmaTtsLoaded = $false
function Initialize-GemmaTts {
    if (-not $script:GemmaTtsLoaded) {
        . (Join-Path $script:GemmaRoot 'agent\Tts.ps1')
        $script:GemmaTtsLoaded = $true
    }
}
$script:GemmaPromptDirectory = Join-Path $PSScriptRoot 'prompts'

. (Join-Path $PSScriptRoot 'providers\GeminiApi.ps1')
. (Join-Path $PSScriptRoot 'providers\OpenAI.ps1')
. (Join-Path $PSScriptRoot 'providers\Groq.ps1')
. (Join-Path $PSScriptRoot 'providers\Antigravity.ps1')
. (Join-Path $PSScriptRoot 'ui\ModelPicker.ps1')
. (Join-Path $PSScriptRoot 'agent\Execution.ps1')
. (Join-Path $PSScriptRoot 'agent\Skills.ps1')
. (Join-Path $PSScriptRoot 'agent\Tools.ps1')
. (Join-Path $PSScriptRoot 'windows\Native.ps1')

. (Join-Path $PSScriptRoot 'agent\Settings.ps1')
. (Join-Path $PSScriptRoot 'agent\Conversation.ps1')
. (Join-Path $PSScriptRoot 'ui\Output.ps1')
. (Join-Path $PSScriptRoot 'ui\Tui.ps1')
$script:GemmaTuiEnabled = $false
$script:GemmaTuiTranscript = New-Object 'System.Collections.Generic.List[object]'

$Contents = [System.Collections.ArrayList]::new()
$script:NoSession = $false

# Interactive input state
$script:MiraInputHistory = [System.Collections.Generic.List[string]]::new()
$script:MiraHistoryIndex = -1
$script:MiraHistoryDraft = ''
$script:MiraHistoryMax = $MIRA_MAX_HISTORY
$script:GemCommands = @('.q','.clear','.diff','.file','.text','.save','.exportsession','.loadsession','.shot','.model','.sysprompt','.effort','.verbose','.oneshot','.streaming','.auth','.grounding','.ask','.autopilot','.skills','.skill','.usage','.speak','.stop','.replay','.kill')
$script:GemmaPromptQueue = New-Object 'System.Collections.Generic.Queue[string]'
$script:GemmaBusyInputDraft = ''

# GEMMA line editor.
# PowerShell 5.1 / .NET Framework implementation. No external TUI runtime.
# Editing changes the text model; rendering only paints the current model.
# Behaviour references: PowerShell/PSReadLine and google-gemini/gemini-cli.

function Get-GemCommands {
    param([string]$Prefix)
    if ($null -eq $Prefix) { $Prefix = '' }
    @(
        Get-Command -CommandType Cmdlet,Function,Alias,Filter,ExternalScript,Application -ErrorAction SilentlyContinue |
        Sort-Object Name -Unique |
        Where-Object { $_.Name.StartsWith($Prefix,[StringComparison]::OrdinalIgnoreCase) } |
        Select-Object -ExpandProperty Name
    )
}

function Get-GemFiles {
    param([string]$Prefix)
    if ($null -eq $Prefix) { $Prefix = '' }

    if ($Prefix.StartsWith('"') -or $Prefix.StartsWith("'")) {
        $pathText = $Prefix.Substring(1)
    } else {
        $pathText = $Prefix
    }
    if ($pathText.StartsWith('~')) {
        $home = [string]$env:USERPROFILE
        if ($home) { $pathText = $home + $pathText.Substring(1) }
    }

    try {
        $directory = [IO.Path]::GetDirectoryName($pathText)
        $leaf = [IO.Path]::GetFileName($pathText)
    } catch {
        return @()
    }
    if ([string]::IsNullOrEmpty($directory)) { $directory = (Get-Location).Path }

    try {
        @(
            Get-ChildItem -LiteralPath $directory -Force -ErrorAction Stop |
            Where-Object { $_.Name.StartsWith($leaf,[StringComparison]::OrdinalIgnoreCase) } |
            Sort-Object Name
        )
    } catch {
        @()
    }
}

function Get-GemWordStart {
    param([string]$Text,[int]$Position)
    $i = [Math]::Max(0,[Math]::Min($Position,$Text.Length))
    while ($i -gt 0 -and [char]::IsWhiteSpace($Text[$i - 1])) { --$i }
    while ($i -gt 0 -and -not [char]::IsWhiteSpace($Text[$i - 1])) { --$i }
    return $i
}

function Get-GemWordEnd {
    param([string]$Text,[int]$Position)
    $i = [Math]::Max(0,[Math]::Min($Position,$Text.Length))
    while ($i -lt $Text.Length -and [char]::IsWhiteSpace($Text[$i])) { ++$i }
    while ($i -lt $Text.Length -and -not [char]::IsWhiteSpace($Text[$i])) { ++$i }
    return $i
}

function Get-GemPreviousTextIndex {
    param([string]$Text,[int]$Position)
    if ([string]::IsNullOrEmpty($Text) -or $Position -le 0) { return 0 }
    $Position = [Math]::Min($Position,$Text.Length)
    $previousStart = 0
    $enumerator = [Globalization.StringInfo]::GetTextElementEnumerator($Text)
    while ($enumerator.MoveNext()) {
        $start = [int]$enumerator.ElementIndex
        if ($start -ge $Position) { return $previousStart }
        $previousStart = $start
    }
    return $previousStart
}

function Get-GemNextTextIndex {
    param([string]$Text,[int]$Position)
    if ([string]::IsNullOrEmpty($Text) -or $Position -ge $Text.Length) { return $Text.Length }
    $Position = [Math]::Max(0,$Position)
    $enumerator = [Globalization.StringInfo]::GetTextElementEnumerator($Text)
    while ($enumerator.MoveNext()) {
        $start = [int]$enumerator.ElementIndex
        $element = [string]$enumerator.Current
        $end = $start + $element.Length
        if ($start -ge $Position -or $end -gt $Position) { return $end }
    }
    return $Text.Length
}

function Get-GemEditorElementWidth {
    param([string]$Element,[int]$Column)
    if ([string]::IsNullOrEmpty($Element)) { return 0 }
    if ($Element -eq [string][char]9) { return (4 - ($Column % 4)) }

    try {
        $codePoint = [char]::ConvertToUtf32($Element,0)
        if (($codePoint -ge 0x1100 -and $codePoint -le 0x115F) -or
            ($codePoint -ge 0x2E80 -and $codePoint -le 0xA4CF) -or
            ($codePoint -ge 0xAC00 -and $codePoint -le 0xD7A3) -or
            ($codePoint -ge 0xF900 -and $codePoint -le 0xFAFF) -or
            ($codePoint -ge 0xFE10 -and $codePoint -le 0xFE6F) -or
            ($codePoint -ge 0xFF01 -and $codePoint -le 0xFF60) -or
            ($codePoint -ge 0xFFE0 -and $codePoint -le 0xFFE6) -or
            ($codePoint -ge 0x1F300 -and $codePoint -le 0x1FAFF) -or
            ($codePoint -ge 0x20000 -and $codePoint -le 0x3FFFD)) {
            return 2
        }
    } catch {}
    return 1
}

function Get-GemEditorVisualLayout {
    param(
        [string]$Text,
        [int]$Cursor,
        [int]$Width,
        [string]$Prompt = '> '
    )
    if ($null -eq $Text) { $Text = '' }
    $Cursor = [Math]::Max(0,[Math]::Min($Cursor,$Text.Length))
    $Width = [Math]::Max(8,$Width)
    $lastColumn = $Width - 1

    $rows = New-Object 'System.Collections.Generic.List[string]'
    $current = [string]$Prompt
    if ($current.Length -gt $lastColumn) { $current = $current.Substring(0,$lastColumn) }
    $column = $current.Length
    $cursorRow = 0
    $cursorColumn = $column
    $cursorFound = $false

    $enumerator = [Globalization.StringInfo]::GetTextElementEnumerator($Text)
    while ($enumerator.MoveNext()) {
        $start = [int]$enumerator.ElementIndex
        $element = [string]$enumerator.Current
        $end = $start + $element.Length

        if ($element -eq [string][char]10 -or $element -eq [string][char]13) {
            if (-not $cursorFound -and $Cursor -le $start) {
                $cursorRow = $rows.Count
                $cursorColumn = $column
                $cursorFound = $true
            }
            [void]$rows.Add($current)
            $current = ''
            $column = 0
            if (-not $cursorFound -and $Cursor -eq $end) {
                $cursorRow = $rows.Count
                $cursorColumn = 0
                $cursorFound = $true
            }
            continue
        }

        $elementWidth = Get-GemEditorElementWidth -Element $element -Column $column
        if ($column + $elementWidth -gt $lastColumn) {
            [void]$rows.Add($current)
            $current = ''
            $column = 0
            $elementWidth = Get-GemEditorElementWidth -Element $element -Column $column
            if ($Cursor -eq $start) {
                $cursorRow = $rows.Count
                $cursorColumn = 0
                $cursorFound = $true
            }
        }

        if (-not $cursorFound -and $Cursor -le $start) {
            $cursorRow = $rows.Count
            $cursorColumn = $column
            $cursorFound = $true
        }

        if ($element -eq [string][char]9) {
            $display = ' ' * $elementWidth
        } else {
            $display = $element
        }
        $current += $display
        $column += $elementWidth

        if (-not $cursorFound -and $Cursor -gt $start -and $Cursor -le $end) {
            if ($Cursor -eq $end) {
                if ($column -ge $lastColumn) {
                    [void]$rows.Add($current)
                    $current = ''
                    $column = 0
                    $cursorRow = $rows.Count
                    $cursorColumn = 0
                } else {
                    $cursorRow = $rows.Count
                    $cursorColumn = $column
                }
            } else {
                $cursorRow = $rows.Count
                $cursorColumn = [Math]::Max(0,$column - $elementWidth)
            }
            $cursorFound = $true
        }

        if ($column -ge $lastColumn) {
            [void]$rows.Add($current)
            $current = ''
            $column = 0
        }
    }

    if (-not $cursorFound) {
        $cursorRow = $rows.Count
        $cursorColumn = $column
    }
    [void]$rows.Add($current)

    return [pscustomobject]@{
        Rows = @($rows.ToArray())
        CursorRow = [int]$cursorRow
        CursorColumn = [int]$cursorColumn
    }
}

function Get-GemHistorySearchPrompt {
    param(
        [int]$Direction = -1,
        [string]$Term = '',
        [int]$Width = 80
    )

    $directionName = if ($Direction -lt 0) { 'reverse' } else { 'forward' }
    $prefix = '(' + $directionName + '-i-search) '
    $suffix = ': '
    $Width = [Math]::Max(1,$Width)
    $available = [Math]::Max(0,$Width - $prefix.Length - $suffix.Length)
    $visibleTerm = [string]$Term

    if ($visibleTerm.Length -gt $available) {
        if ($available -le 3) {
            $visibleTerm = $visibleTerm.Substring(0,$available)
        } elseif ($available -gt 0) {
            $visibleTerm = '...' + $visibleTerm.Substring($visibleTerm.Length - $available + 3)
        }
    }

    $prompt = $prefix + $visibleTerm + $suffix
    if ($prompt.Length -gt $Width) { $prompt = $prompt.Substring(0,$Width) }
    return $prompt
}

function Find-GemHistoryMatch {
    param([string]$Term,[int]$Start,[int]$Direction)
    if ($null -eq $script:MiraInputHistory) { return -1 }
    if ($Direction -lt 0) {
        for ($i = [Math]::Min($Start - 1,$script:MiraInputHistory.Count - 1); $i -ge 0; $i--) {
            if ($script:MiraInputHistory[$i].IndexOf($Term,[StringComparison]::OrdinalIgnoreCase) -ge 0) {
                return $i
            }
        }
    } else {
        for ($i = [Math]::Max(0,$Start + 1); $i -lt $script:MiraInputHistory.Count; $i++) {
            if ($script:MiraInputHistory[$i].IndexOf($Term,[StringComparison]::OrdinalIgnoreCase) -ge 0) {
                return $i
            }
        }
    }
    return -1
}

function Get-GemCompletionPath {
    param([string]$Prefix,[string]$TypedPath,[object]$Item)
    $quote = ''
    if ($TypedPath.StartsWith('"') -or $TypedPath.StartsWith("'")) {
        $quote = $TypedPath.Substring(0,1)
        $cleanPath = $TypedPath.Substring(1)
    } else {
        $cleanPath = $TypedPath
    }

    $directory = ''
    try { $directory = [IO.Path]::GetDirectoryName($cleanPath) } catch {}
    if ([string]::IsNullOrEmpty($directory)) {
        $path = [string]$Item.Name
    } elseif ($directory.EndsWith('\') -or $directory.EndsWith('/')) {
        $path = $directory + [string]$Item.Name
    } else {
        $path = $directory + [IO.Path]::DirectorySeparatorChar + [string]$Item.Name
    }
    if ($quote) { $path = $quote + $path + $quote }
    if ($Item.PSIsContainer) { $path += [IO.Path]::DirectorySeparatorChar }
    return $Prefix + $path
}

function Get-GemCompletionCandidates {
    param([string]$Text,[int]$Cursor)
    $values = New-Object 'System.Collections.Generic.List[string]'
    $labels = New-Object 'System.Collections.Generic.List[string]'
    if ($Cursor -ne $Text.Length) {
        return [pscustomobject]@{ Values = @(); Labels = @() }
    }

    $argumentCommands = @('.model','.sysprompt','.skill','.kill','.verbose','.oneshot',
        '.streaming','.grounding','.auth','.effort','.exportsession','.loadsession')

    if ($Text -match '^\.[^\s]*$') {
        foreach ($item in @($script:GemCommands)) {
            if ([string]$item -and $item.StartsWith($Text,[StringComparison]::OrdinalIgnoreCase)) {
                $value = [string]$item
                if ($argumentCommands -contains $value) { $value += ' ' }
                [void]$values.Add($value)
                [void]$labels.Add([string]$item)
            }
        }
    } elseif ($Text -match '^!(.*)$') {
        $commandText = $matches[1]
        if ($commandText -notmatch '\s' -and
            ($commandText -match '[\\/]' -or $commandText.StartsWith('.') -or $commandText.StartsWith('~'))) {
            foreach ($item in @(Get-GemFiles -Prefix $commandText)) {
                [void]$values.Add((Get-GemCompletionPath -Prefix '!' -TypedPath $commandText -Item $item))
                [void]$labels.Add([string]$item.Name)
            }
        } elseif ($commandText -notmatch '\s') {
            foreach ($item in @(Get-GemCommands -Prefix $commandText)) {
                [void]$values.Add(('!' + [string]$item))
                [void]$labels.Add([string]$item)
            }
        } else {
            $tokenMatch = [regex]::Match($commandText,'(?:^|\s)([^\s]*)$')
            $typedPath = $tokenMatch.Groups[1].Value
            if ($typedPath -match '[\\/]|\.$|^~') {
                $prefixLength = $commandText.Length - $typedPath.Length
                $head = '!' + $commandText.Substring(0,$prefixLength)
                foreach ($item in @(Get-GemFiles -Prefix $typedPath)) {
                    [void]$values.Add((Get-GemCompletionPath -Prefix $head -TypedPath $typedPath -Item $item))
                    [void]$labels.Add([string]$item.Name)
                }
            }
        }
    } elseif ($Text -match '^(\.(?:file|text|exportsession|loadsession)\s+)(.*)$') {
        $head = $matches[1]
        $typedPath = $matches[2]
        foreach ($item in @(Get-GemFiles -Prefix $typedPath)) {
            [void]$values.Add((Get-GemCompletionPath -Prefix $head -TypedPath $typedPath -Item $item))
            [void]$labels.Add([string]$item.Name)
        }
    } elseif ($Text -match '^\.diff\s+(.*)$') {
        $typed = $matches[1]
        $tokenMatch = [regex]::Match($typed,'(?:^|\s)([^\s]*)$')
        $typedPath = $tokenMatch.Groups[1].Value
        $prefixLength = $typed.Length - $typedPath.Length
        $head = '.diff ' + $typed.Substring(0,$prefixLength)
        foreach ($item in @(Get-GemFiles -Prefix $typedPath)) {
            [void]$values.Add((Get-GemCompletionPath -Prefix $head -TypedPath $typedPath -Item $item))
            [void]$labels.Add([string]$item.Name)
        }
    } elseif ($Text -match '^\.model\s+(\S*)$') {
        if ($null -ne (Get-Command -Name Get-GemmaModelCompletionCandidates -ErrorAction SilentlyContinue)) {
            foreach ($item in @(Get-GemmaModelCompletionCandidates -Prefix $matches[1])) {
                [void]$values.Add(('.model ' + [string]$item))
                [void]$labels.Add([string]$item)
            }
        }
    } elseif ($Text -match '^\.sysprompt\s+(\S*)$') {
        if ($null -ne (Get-Command -Name Get-GemmaSystemPromptNames -ErrorAction SilentlyContinue)) {
            foreach ($item in @(Get-GemmaSystemPromptNames)) {
                if ([string]$item -and $item.StartsWith($matches[1],[StringComparison]::OrdinalIgnoreCase)) {
                    [void]$values.Add(('.sysprompt ' + [string]$item))
                    [void]$labels.Add([string]$item)
                }
            }
        }
    } elseif ($Text -match '^\.skill\s+(\S*)$') {
        if ($null -ne (Get-Command -Name Get-GemmaSkill -ErrorAction SilentlyContinue)) {
            try {
                $skillResult = Get-GemmaSkill -Name 'list'
                foreach ($item in @($skillResult.skills)) {
                    if ([string]$item -and $item.StartsWith($matches[1],[StringComparison]::OrdinalIgnoreCase)) {
                        [void]$values.Add(('.skill ' + [string]$item))
                        [void]$labels.Add([string]$item)
                    }
                }
            } catch {}
        }
    } elseif ($Text -match '^\.verbose\s+(\S*)$') {
        foreach ($item in @('on','off')) {
            if ($item.StartsWith($matches[1],[StringComparison]::OrdinalIgnoreCase)) {
                [void]$values.Add(('.verbose ' + $item))
                [void]$labels.Add($item)
            }
        }
    } elseif ($Text -match '^\.oneshot\s+(\S*)$') {
        foreach ($item in @('on','off')) {
            if ($item.StartsWith($matches[1],[StringComparison]::OrdinalIgnoreCase)) {
                [void]$values.Add(('.oneshot ' + $item))
                [void]$labels.Add($item)
            }
        }
    } elseif ($Text -match '^\.streaming\s+(\S*)$') {
        foreach ($item in @('line','delta','off')) {
            if ($item.StartsWith($matches[1],[StringComparison]::OrdinalIgnoreCase)) {
                [void]$values.Add(('.streaming ' + $item))
                [void]$labels.Add($item)
            }
        }
    } elseif ($Text -match '^\.(grounding|auth|effort)\s+(\S*)$') {
        $head = '.' + $matches[1] + ' '
        if ($matches[1] -eq 'grounding') {
            $options = @('on','off','status')
        } elseif ($matches[1] -eq 'effort') {
            $options = @('low','medium','high')
        } else {
            $options = @('login','status','logout')
        }
        foreach ($item in $options) {
            if ($item.StartsWith($matches[2],[StringComparison]::OrdinalIgnoreCase)) {
                [void]$values.Add(($head + $item))
                [void]$labels.Add($item)
            }
        }
    } elseif ($Text -match '^\.kill\s+(\S*)$') {
        $options = New-Object 'System.Collections.Generic.List[string]'
        [void]$options.Add('last')
        [void]$options.Add('all')
        if ($null -ne $script:MiraTrackedProcessOrder) {
            foreach ($item in $script:MiraTrackedProcessOrder) { [void]$options.Add([string]$item) }
        }
        foreach ($item in $options) {
            if ($item.StartsWith($matches[1],[StringComparison]::OrdinalIgnoreCase)) {
                [void]$values.Add(('.kill ' + $item))
                [void]$labels.Add($item)
            }
        }
    }

    return [pscustomobject]@{
        Values = @($values.ToArray())
        Labels = @($labels.ToArray())
    }
}

function Read-GemEditorKey {
    try {
        return [Console]::ReadKey($true)
    } catch {
        $raw = $Host.UI.RawUI.ReadKey('NoEcho,IncludeKeyDown')
        $modifiers = [ConsoleModifiers]0
        $state = [int]$raw.ControlKeyState
        if (($state -band 16) -ne 0) { $modifiers = $modifiers -bor [ConsoleModifiers]::Shift }
        if (($state -band 12) -ne 0) { $modifiers = $modifiers -bor [ConsoleModifiers]::Control }
        if (($state -band 3) -ne 0) { $modifiers = $modifiers -bor [ConsoleModifiers]::Alt }
        return New-Object PSObject -Property @{
            Key = [ConsoleKey][int]$raw.VirtualKeyCode
            KeyChar = [char]$raw.Character
            Modifiers = $modifiers
        }
    }
}

function Test-GemEditorKeyAvailable {
    try {
        return [bool][Console]::KeyAvailable
    } catch {
        try { return [bool]$Host.UI.RawUI.KeyAvailable } catch { return $false }
    }
}


function Remove-GemBusyInput {
    param([hashtable]$State)
    if($null -eq $State -or -not [bool]$State.Active){return}
    try{Clear-GemTuiFrame}catch{}
    $State.Active=$false; $State.OutputText=''; $State.PaintedRows=0
}
function Show-GemBusyInput {
    param([hashtable]$State,[switch]$EditorOnly)
    if($null -eq $State -or -not [bool]$State.Active){return}
    $windowWidth = Get-GemTuiWindowWidth
    $windowHeight = Get-GemTuiWindowHeight
    $windowTop = Get-GemTuiWindowTop
    $renderEditorOnly = [bool]$EditorOnly
    if (-not $renderEditorOnly -or
        $windowWidth -ne [int]$State.LastWindowWidth -or
        $windowHeight -ne [int]$State.LastWindowHeight -or
        $windowTop -ne [int]$State.LastWindowTop) {
        $renderEditorOnly = $false
        $State.LastWindowWidth = $windowWidth
        $State.LastWindowHeight = $windowHeight
        $State.LastWindowTop = $windowTop
    }
    [void](Show-GemTuiScreen -State $State -EditorOnly:$renderEditorOnly)
}

function Edit-GemBusyInput {
    param([hashtable]$State,[System.ConsoleKeyInfo]$Key)
    if ($null -eq $State -or $null -eq $Key) { return }
    $control = (($Key.Modifiers -band [ConsoleModifiers]::Control) -ne 0)
    $shift = (($Key.Modifiers -band [ConsoleModifiers]::Shift) -ne 0)
    $buffer = [string]$State.Buffer
    $cursor = [Math]::Max(0,[Math]::Min([int]$State.Cursor,$buffer.Length))
    $changed = $false
    $originalBuffer = $buffer
    $originalCursor = $cursor
    if ($control -and -not $shift -and $Key.Key -eq [ConsoleKey]::Z) {
        if ($null -eq $State.UndoStack) { $State.UndoStack = New-Object 'System.Collections.Generic.List[object]' }
        if ($null -eq $State.RedoStack) { $State.RedoStack = New-Object 'System.Collections.Generic.List[object]' }
        if ($State.UndoStack.Count -gt 0) {
            [void]$State.RedoStack.Add([pscustomobject]@{ Buffer=$buffer; Cursor=$cursor })
            $snapshot = $State.UndoStack[$State.UndoStack.Count - 1]
            $State.UndoStack.RemoveAt($State.UndoStack.Count - 1)
            $buffer = [string]$snapshot.Buffer
            $cursor = [int]$snapshot.Cursor
            $State.Status = ''
        }
    } elseif ($control -and $shift -and $Key.Key -eq [ConsoleKey]::Z) {
        if ($null -eq $State.UndoStack) { $State.UndoStack = New-Object 'System.Collections.Generic.List[object]' }
        if ($null -eq $State.RedoStack) { $State.RedoStack = New-Object 'System.Collections.Generic.List[object]' }
        if ($State.RedoStack.Count -gt 0) {
            [void]$State.UndoStack.Add([pscustomobject]@{ Buffer=$buffer; Cursor=$cursor })
            $snapshot = $State.RedoStack[$State.RedoStack.Count - 1]
            $State.RedoStack.RemoveAt($State.RedoStack.Count - 1)
            $buffer = [string]$snapshot.Buffer
            $cursor = [int]$snapshot.Cursor
            $State.Status = ''
        }
    } elseif ($Key.Key -eq [ConsoleKey]::Enter -and ($shift -or $control)) {
        $buffer = $buffer.Insert($cursor,"`n"); $cursor++; $changed = $true
    } elseif ($Key.Key -eq [ConsoleKey]::Tab -or $Key.Key -eq [ConsoleKey]::Enter) {
        if ([string]::IsNullOrWhiteSpace($buffer)) {
            $State.Status = ''
        } elseif ($buffer.TrimStart() -match '^(?:\.|!)') {
            $State.Status = 'Local commands cannot be queued during a response.'
        } else {
            if ($null -eq $script:GemmaPromptQueue) { $script:GemmaPromptQueue = New-Object 'System.Collections.Generic.Queue[string]' }
            $script:GemmaPromptQueue.Enqueue($buffer)
            $buffer = ''; $cursor = 0
            $State.Status = '[Queued. It will run after the current turn.]'
        }
    } elseif ($Key.Key -eq [ConsoleKey]::Escape) {
        $buffer = ''; $cursor = 0; $changed = $true
    } elseif ($control -and $Key.Key -eq [ConsoleKey]::A) {
        $cursor = 0
    } elseif ($control -and $Key.Key -eq [ConsoleKey]::E) {
        $cursor = $buffer.Length
    } elseif ($control -and $Key.Key -eq [ConsoleKey]::U) {
        $buffer = ''; $cursor = 0; $changed = $true
    } elseif ($control -and $Key.Key -eq [ConsoleKey]::K) {
        if ($cursor -lt $buffer.Length) { $buffer = $buffer.Substring(0,$cursor); $changed = $true }
    } elseif ($control -and $Key.Key -eq [ConsoleKey]::W) {
        $start = $cursor
        while ($start -gt 0 -and [char]::IsWhiteSpace($buffer[$start - 1])) { $start-- }
        while ($start -gt 0 -and -not [char]::IsWhiteSpace($buffer[$start - 1])) { $start-- }
        if ($start -lt $cursor) { $buffer = $buffer.Remove($start,$cursor - $start); $cursor = $start; $changed = $true }
    } elseif ($control -and $Key.Key -eq [ConsoleKey]::V) {
        try {
            $paste = [string](Get-Clipboard -Raw -ErrorAction Stop)
            if (-not [string]::IsNullOrEmpty($paste)) {
                $paste = [regex]::Replace($paste,'\r\n|\r',([string][char]10))
                $clean = New-Object System.Text.StringBuilder
                foreach ($character in $paste.ToCharArray()) {
                    if ($character -eq [char]10 -or $character -eq [char]9 -or -not [char]::IsControl($character)) {
                        [void]$clean.Append($character)
                    }
                }
                $paste = $clean.ToString()
                if ($paste.Length -gt 0) {
                    $buffer = $buffer.Insert($cursor,$paste)
                    $cursor += $paste.Length
                    $changed = $true
                }
            }
        } catch {
            try { [Console]::Beep(700,50) } catch {}
        }
    } elseif ($Key.Key -eq [ConsoleKey]::Backspace) {
        $previous = Get-GemPreviousTextIndex -Text $buffer -Position $cursor
        if ($previous -lt $cursor) {
            $buffer = $buffer.Remove($previous,$cursor - $previous)
            $cursor = $previous
            $changed = $true
        }
    } elseif ($Key.Key -eq [ConsoleKey]::Delete) {
        $next = Get-GemNextTextIndex -Text $buffer -Position $cursor
        if ($next -gt $cursor) {
            $buffer = $buffer.Remove($cursor,$next - $cursor)
            $changed = $true
        }
    } elseif ($Key.Key -eq [ConsoleKey]::LeftArrow) {
        if ($control) {
            while ($cursor -gt 0 -and [char]::IsWhiteSpace($buffer[$cursor - 1])) { $cursor-- }
            while ($cursor -gt 0 -and -not [char]::IsWhiteSpace($buffer[$cursor - 1])) { $cursor-- }
        } else {
            $cursor = Get-GemPreviousTextIndex -Text $buffer -Position $cursor
        }
    } elseif ($Key.Key -eq [ConsoleKey]::RightArrow) {
        if ($control) {
            while ($cursor -lt $buffer.Length -and [char]::IsWhiteSpace($buffer[$cursor])) { $cursor++ }
            while ($cursor -lt $buffer.Length -and -not [char]::IsWhiteSpace($buffer[$cursor])) { $cursor++ }
        } else {
            $cursor = Get-GemNextTextIndex -Text $buffer -Position $cursor
        }
    } elseif ($Key.Key -eq [ConsoleKey]::UpArrow) {
        $lineStart = 0
        if ($cursor -gt 0) { $lineStart = $buffer.LastIndexOf([char]10,$cursor - 1) + 1 }
        if ($lineStart -gt 0) {
            $column = $cursor - $lineStart
            $previousEnd = $lineStart - 1
            $previousStart = 0
            if ($previousEnd -gt 0) { $previousStart = $buffer.LastIndexOf([char]10,$previousEnd - 1) + 1 }
            $cursor = $previousStart + [Math]::Min($column,$previousEnd - $previousStart)
        }
    } elseif ($Key.Key -eq [ConsoleKey]::DownArrow) {
        $lineEnd = $buffer.IndexOf([char]10,$cursor)
        if ($lineEnd -ge 0) {
            $lineStart = 0
            if ($cursor -gt 0) { $lineStart = $buffer.LastIndexOf([char]10,$cursor - 1) + 1 }
            $column = $cursor - $lineStart
            $nextStart = $lineEnd + 1
            $nextEnd = $buffer.IndexOf([char]10,$nextStart)
            if ($nextEnd -lt 0) { $nextEnd = $buffer.Length }
            $cursor = $nextStart + [Math]::Min($column,$nextEnd - $nextStart)
        }
    } elseif ($Key.Key -eq [ConsoleKey]::Home) {
        if ($cursor -le 0) {
            $cursor = 0
        } else {
            $lineStart = $buffer.LastIndexOf([char]10,$cursor - 1)
            $cursor = $lineStart + 1
        }
    } elseif ($Key.Key -eq [ConsoleKey]::End) {
        $lineEnd = $buffer.IndexOf([char]10,$cursor)
        if ($lineEnd -lt 0) { $lineEnd = $buffer.Length }
        $cursor = $lineEnd
    } else {
        $character = [char]$Key.KeyChar
        if ($character -ne [char]0 -and -not [char]::IsControl($character)) { $buffer = $buffer.Insert($cursor,[string]$character); $cursor++; $changed = $true }
    }
    if ($changed -and $buffer -ne $originalBuffer) {
        if ($null -eq $State.UndoStack) { $State.UndoStack = New-Object 'System.Collections.Generic.List[object]' }
        if ($null -eq $State.RedoStack) { $State.RedoStack = New-Object 'System.Collections.Generic.List[object]' }
        [void]$State.UndoStack.Add([pscustomobject]@{ Buffer=$originalBuffer; Cursor=$originalCursor })
        while ($State.UndoStack.Count -gt 100) { $State.UndoStack.RemoveAt(0) }
        $State.RedoStack.Clear()
    }
    if ($changed) { $State.Status = '' }
    $State.Buffer = $buffer
    $State.Cursor = $cursor
}

function Read-GemLineConsole {
    param([System.Collections.IList]$Contents,[string]$InitialText = '')

    $oldTreatControlCAsInput = $false
    $oldCursorVisible = $true
    $oldForeground = [ConsoleColor]::Gray
    $oldBackground = [ConsoleColor]::Black
    $stateCaptured = $false

    try {
        $oldTreatControlCAsInput = [Console]::TreatControlCAsInput
        $oldCursorVisible = [Console]::CursorVisible
        $oldForeground = [Console]::ForegroundColor
        $oldBackground = [Console]::BackgroundColor
        $stateCaptured = $true
        $script:GemmaTuiEnabled = $true
        $script:GemmaTuiFrameInitialized = $false
        if($null -eq $script:GemmaTuiTranscript){$script:GemmaTuiTranscript=New-Object 'System.Collections.Generic.List[object]'}
        [Console]::TreatControlCAsInput = $true
        [Console]::CursorVisible = $true

        if ($null -eq $script:GemKillRing) {
            $script:GemKillRing = New-Object 'System.Collections.Generic.List[string]'
        }
        if ($null -eq $script:MiraInputHistory) {
            $script:MiraInputHistory = New-Object 'System.Collections.Generic.List[string]'
        }
        if ([Console]::CursorLeft -gt 0) { [Console]::WriteLine() }

        $anchorRow = [Console]::CursorTop
        $promptText = '> '
        $buffer = [string]$InitialText
        $cursor = $buffer.Length
        $historyDraft = ''
        $historyIndex = -1
        $searchTerm = $null
        $searchDraft = ''
        $searchDirection = -1
        $undoStack = New-Object 'System.Collections.Generic.List[object]'
        $redoStack = New-Object 'System.Collections.Generic.List[object]'
        $completionValues = @()
        $completionLabels = @()
        $completionIndex = -1
        $pendingKeys = New-Object 'System.Collections.Generic.Queue[object]'
        $lastYankStart = -1
        $lastYankLength = 0
        $killRingIndex = 0

        $renderState = [pscustomobject]@{
            LastRows = @()
            LastFieldRows = 0
            LastMenuRows = 0
            LastMenuTop = -1
            LastWindowWidth = 0
            LastWindowHeight = 0
            LastWindowTop = -1
        }

        $render = {
            param([string]$Text,[int]$Position,[string]$Prompt,[string[]]$Suggestions,[string[]]$SuggestionLabels,[int]$Selected)
            $status='Enter send   Shift+Enter newline   Tab complete   Ctrl+C clear'
            if($Prompt -match 'i-search'){$status='Enter accept search   Esc cancel search'}
            $state=@{Buffer=$Text;Cursor=$Position;Prompt=$Prompt;OutputText='';Status=$status}
            $windowWidth = Get-GemTuiWindowWidth
            $windowHeight = Get-GemTuiWindowHeight
            $windowTop = Get-GemTuiWindowTop
            $resized = ($windowWidth -ne [int]$renderState.LastWindowWidth -or
                $windowHeight -ne [int]$renderState.LastWindowHeight -or
                $windowTop -ne [int]$renderState.LastWindowTop)
            $hasMenu = ($Suggestions.Count -gt 1)
            $menuTransition = (($hasMenu -and $renderState.LastMenuRows -le 0) -or
                (-not $hasMenu -and $renderState.LastMenuRows -gt 0))
            $fullRender = (-not [bool]$script:GemmaTuiFrameInitialized -or $resized -or $menuTransition)
            if ($fullRender) {
                $geometry=Show-GemTuiScreen -State $state
                $script:GemmaTuiFrameInitialized = $true
            } else {
                $geometry=Show-GemTuiScreen -State $state -EditorOnly
            }
            $renderState.LastWindowWidth = $windowWidth
            $renderState.LastWindowHeight = $windowHeight
            $renderState.LastWindowTop = $windowTop
            if($Suggestions.Count -gt 1 -and $null -ne $geometry -and [int]$geometry.OutputHeight -gt 0) {
                $menuCount=[Math]::Min([int]$geometry.OutputHeight,[Math]::Min(6,$Suggestions.Count+1))
                $menuTop=[int]$geometry.OutputTop+[int]$geometry.OutputHeight-$menuCount
                if (-not $fullRender -and $renderState.LastMenuRows -gt 0) {
                    for ($clearIndex=0; $clearIndex -lt [int]$renderState.LastMenuRows; $clearIndex++) {
                        if (Set-GemTuiCursorPosition -X 0 -Y ([int]$renderState.LastMenuTop + $clearIndex)) {
                            [Console]::Write((' ' * [int]$geometry.UsableWidth))
                        }
                    }
                }
                for($i=0;$i -lt $menuCount;$i++) {
                    if($i -eq 0){$label=('Suggestions: {0} matches' -f $Suggestions.Count)}
                    else {
                        $idx=$i-1
                        $display=if($idx -lt $SuggestionLabels.Count){[string]$SuggestionLabels[$idx]}else{[string]$Suggestions[$idx]}
                        $marker=if($idx -eq $Selected){'> '}else{'  '}
                        $label=$marker+$display
                    }
                    $label=Format-GemTuiLine -Text $label -Width ([int]$geometry.UsableWidth)
                    if(Set-GemTuiCursorPosition -X 0 -Y ($menuTop+$i)) {
                        [Console]::ForegroundColor=[ConsoleColor]::DarkCyan
                        [Console]::Write($label)
                    }
                }
                $renderState.LastMenuRows = $menuCount
                $renderState.LastMenuTop = $menuTop
            } else {
                $renderState.LastMenuRows = 0
                $renderState.LastMenuTop = -1
            }
            return (Get-GemEditorVisualLayout -Text $Text -Cursor $Position -Width ([int](Get-GemTuiWindowWidth)-1) -Prompt $Prompt)
        }
        $null = & $render $buffer $cursor $promptText @() @() -1

        while ($true) {
            if ($pendingKeys.Count -gt 0) {
                $key = $pendingKeys.Dequeue()
            } else {
                $key = Read-GemEditorKey
            }
            $control = (($key.Modifiers -band [ConsoleModifiers]::Control) -ne 0)
            $alt = (($key.Modifiers -band [ConsoleModifiers]::Alt) -ne 0)
            $shift = (($key.Modifiers -band [ConsoleModifiers]::Shift) -ne 0)
            $oldBuffer = $buffer
            $changed = $false
            if (-not ($alt -and $key.Key -eq [ConsoleKey]::Y)) {
                $lastYankStart = -1
                $lastYankLength = 0
            }

            if ($completionValues.Count -gt 1) {
                if ($key.Key -eq [ConsoleKey]::Escape) {
                    $completionValues = @()
                    $completionLabels = @()
                    $completionIndex = -1
                    $null = & $render $buffer $cursor $promptText @() @() -1
                    continue
                }
                if ($key.Key -eq [ConsoleKey]::Tab -or $key.Key -eq [ConsoleKey]::DownArrow -or $key.Key -eq [ConsoleKey]::UpArrow) {
                    $step = 1
                    if ($shift -or $key.Key -eq [ConsoleKey]::UpArrow) { $step = -1 }
                    $completionIndex = ($completionIndex + $step + $completionValues.Count) % $completionValues.Count
                    $null = & $render $buffer $cursor $promptText $completionValues $completionLabels $completionIndex
                    continue
                }
                if ($key.Key -eq [ConsoleKey]::Enter) {
                    [void]$undoStack.Add([pscustomobject]@{ Buffer = $buffer; Cursor = $cursor })
                    if ($undoStack.Count -gt 100) { $undoStack.RemoveAt(0) }
                    $redoStack.Clear()
                    $buffer = [string]$completionValues[$completionIndex]
                    $cursor = $buffer.Length
                    $completionValues = @()
                    $completionLabels = @()
                    $completionIndex = -1
                    $null = & $render $buffer $cursor $promptText @() @() -1
                    continue
                }

                [void]$undoStack.Add([pscustomobject]@{ Buffer = $buffer; Cursor = $cursor })
                if ($undoStack.Count -gt 100) { $undoStack.RemoveAt(0) }
                $redoStack.Clear()
                $buffer = [string]$completionValues[$completionIndex]
                $cursor = $buffer.Length
                $completionValues = @()
                $completionLabels = @()
                $completionIndex = -1
            }

            if ($key.Key -eq [ConsoleKey]::C -and $control) {
                if ($null -ne (Get-Command -Name Stop-GemmaTtsPlayback -CommandType Function -ErrorAction SilentlyContinue)) {
                    try { Stop-GemmaTtsPlayback } catch {}
                }
                $buffer = ''
                $cursor = 0
                $promptText = '> '
                $searchTerm = $null
                $historyIndex = -1
                $completionValues = @()
                $completionLabels = @()
                $completionIndex = -1
                $null = & $render $buffer $cursor $promptText @() @() -1
                continue
            }

            if ($null -ne $searchTerm) {
                if (($control -and $key.Key -eq [ConsoleKey]::G) -or $key.Key -eq [ConsoleKey]::Escape) {
                    $buffer = $searchDraft
                    $cursor = $buffer.Length
                    $searchTerm = $null
                    $promptText = '> '
                    $historyIndex = -1
                    $null = & $render $buffer $cursor $promptText @() @() -1
                    continue
                }
                if ($key.Key -eq [ConsoleKey]::Enter) {
                    $promptText = '> '
                    $null = & $render $buffer $buffer.Length $promptText @() @() -1
                    return $buffer
                }
                if ($control -and ($key.Key -eq [ConsoleKey]::R -or $key.Key -eq [ConsoleKey]::S)) {
                    $searchDirection = if ($key.Key -eq [ConsoleKey]::R) { -1 } else { 1 }
                    $startAt = if ($historyIndex -ge 0) { $historyIndex } elseif ($searchDirection -lt 0) { $script:MiraInputHistory.Count } else { -1 }
                    $match = Find-GemHistoryMatch -Term $searchTerm -Start $startAt -Direction $searchDirection
                    if ($match -ge 0) {
                        $historyIndex = $match
                        $buffer = [string]$script:MiraInputHistory[$match]
                        $cursor = $buffer.Length
                    } else {
                        try { [Console]::Beep(700,50) } catch {}
                    }
                    $directionName = if ($searchDirection -lt 0) { 'reverse' } else { 'forward' }
                    $searchWidth = 80
                    try { $searchWidth = [Console]::WindowWidth } catch {}
                    $promptText = Get-GemHistorySearchPrompt -Direction $searchDirection -Term $searchTerm -Width $searchWidth
                    $null = & $render $buffer $cursor $promptText @() @() -1
                    continue
                }
                if ($key.Key -eq [ConsoleKey]::Backspace -or ($control -and $key.Key -eq [ConsoleKey]::H)) {
                    if ($searchTerm.Length -gt 0) { $searchTerm = $searchTerm.Substring(0,$searchTerm.Length - 1) }
                } elseif (-not [char]::IsControl($key.KeyChar) -and -not $control -and -not $alt) {
                    $searchTerm += [string]$key.KeyChar
                } else {
                    try { [Console]::Beep(700,50) } catch {}
                    continue
                }

                $historyIndex = -1
                $match = -1
                if ($searchTerm.Length -gt 0) {
                    $match = Find-GemHistoryMatch -Term $searchTerm -Start $script:MiraInputHistory.Count -Direction -1
                }
                if ($match -ge 0) {
                    $historyIndex = $match
                    $buffer = [string]$script:MiraInputHistory[$match]
                    $cursor = $buffer.Length
                } else {
                    $buffer = $searchDraft
                    $cursor = $buffer.Length
                    if ($searchTerm.Length -gt 0) { try { [Console]::Beep(700,50) } catch {} }
                }
                $directionName = if ($searchDirection -lt 0) { 'reverse' } else { 'forward' }
                $searchWidth = 80
                    try { $searchWidth = [Console]::WindowWidth } catch {}
                    $promptText = Get-GemHistorySearchPrompt -Direction $searchDirection -Term $searchTerm -Width $searchWidth
                $null = & $render $buffer $cursor $promptText @() @() -1
                continue
            }

            if ($control -and $key.Key -eq [ConsoleKey]::G) {
                try { [Console]::Beep(700,50) } catch {}
                continue
            }

            if ($key.Key -eq [ConsoleKey]::Enter) {
                if ($control -or $shift) {
                    [void]$undoStack.Add([pscustomobject]@{ Buffer = $buffer; Cursor = $cursor })
                    if ($undoStack.Count -gt 100) { $undoStack.RemoveAt(0) }
                    $redoStack.Clear()
                    $buffer = $buffer.Insert($cursor,[string][char]10)
                    ++$cursor
                    $changed = $true
                } else {
                    $null = & $render $buffer $buffer.Length $promptText @() @() -1
                    return $buffer
                }
            } elseif ($control -and ($key.Key -eq [ConsoleKey]::J -or $key.KeyChar -eq [char]10)) {
                [void]$undoStack.Add([pscustomobject]@{ Buffer = $buffer; Cursor = $cursor })
                if ($undoStack.Count -gt 100) { $undoStack.RemoveAt(0) }
                $redoStack.Clear()
                $buffer = $buffer.Insert($cursor,[string][char]10)
                ++$cursor
                $changed = $true
            } elseif ($key.Key -eq [ConsoleKey]::Escape) {
                $completionValues = @()
                $completionLabels = @()
                $completionIndex = -1
            } elseif ($control -and ($key.Key -eq [ConsoleKey]::R -or $key.Key -eq [ConsoleKey]::S)) {
                $searchDraft = $buffer
                $searchTerm = $buffer
                $searchDirection = if ($key.Key -eq [ConsoleKey]::R) { -1 } else { 1 }
                $historyIndex = -1
                $startAt = if ($searchDirection -lt 0) { $script:MiraInputHistory.Count } else { -1 }
                $match = -1
                if ($searchTerm.Length -gt 0) {
                    $match = Find-GemHistoryMatch -Term $searchTerm -Start $startAt -Direction $searchDirection
                }
                if ($match -ge 0) {
                    $historyIndex = $match
                    $buffer = [string]$script:MiraInputHistory[$match]
                    $cursor = $buffer.Length
                }
                $directionName = if ($searchDirection -lt 0) { 'reverse' } else { 'forward' }
                $searchWidth = 80
                    try { $searchWidth = [Console]::WindowWidth } catch {}
                    $promptText = Get-GemHistorySearchPrompt -Direction $searchDirection -Term $searchTerm -Width $searchWidth
            } elseif ($key.Key -eq [ConsoleKey]::Tab) {
                $atLineStart = ($cursor -eq 0 -or ($cursor -gt 0 -and $buffer[$cursor - 1] -eq [char]10))
                if ($control -and $atLineStart) {
                    if ($null -ne (Get-Command -Name Initialize-GemmaTts -ErrorAction SilentlyContinue)) { Initialize-GemmaTts }
                    if ($null -ne (Get-Command -Name Invoke-GemmaTtsModelPicker -ErrorAction SilentlyContinue)) {
                        Invoke-GemmaTtsModelPicker
                    }
                    $anchorRow = [Console]::CursorTop
                    $renderState.LastRows = @()
                    $renderState.LastFieldRows = 0
                    $renderState.LastMenuRows = 0
                    $renderState.LastMenuTop = -1
                    $null = & $render $buffer $cursor '> ' @() @() -1
                    continue
                } elseif ($cursor -eq 0 -and $buffer.Length -eq 0) {
                    if ($null -ne (Get-Command -Name Initialize-GemmaTts -ErrorAction SilentlyContinue)) { Initialize-GemmaTts }
                    if ($null -ne (Get-Command -Name Invoke-GemmaSpeakLatest -ErrorAction SilentlyContinue)) {
                        Invoke-GemmaSpeakLatest -Contents $Contents
                    }
                    continue
                } else {
                    $candidates = Get-GemCompletionCandidates -Text $buffer -Cursor $cursor
                    if ($candidates.Values.Count -eq 1) {
                        [void]$undoStack.Add([pscustomobject]@{ Buffer = $buffer; Cursor = $cursor })
                        if ($undoStack.Count -gt 100) { $undoStack.RemoveAt(0) }
                        $redoStack.Clear()
                        $buffer = [string]$candidates.Values[0]
                        $cursor = $buffer.Length
                        $changed = $true
                    } elseif ($candidates.Values.Count -gt 1) {
                        $completionValues = @($candidates.Values)
                        $completionLabels = @($candidates.Labels)
                        $completionIndex = 0
                    } else {
                        try { [Console]::Beep(700,50) } catch {}
                    }
                }
            } elseif ($control -and $key.Key -eq [ConsoleKey]::D) {
                if ($buffer.Length -eq 0) { return '.q' }
                $next = Get-GemNextTextIndex -Text $buffer -Position $cursor
                if ($next -gt $cursor) {
                    [void]$undoStack.Add([pscustomobject]@{ Buffer = $buffer; Cursor = $cursor })
                    if ($undoStack.Count -gt 100) { $undoStack.RemoveAt(0) }
                    $redoStack.Clear()
                    $buffer = $buffer.Remove($cursor,$next - $cursor)
                    $changed = $true
                }
            } elseif (($key.Key -eq [ConsoleKey]::Backspace -and -not $alt) -or ($control -and $key.Key -eq [ConsoleKey]::H)) {
                if ($cursor -gt 0) {
                    if ($key.Key -eq [ConsoleKey]::Backspace -and $control) {
                        $previous = Get-GemWordStart -Text $buffer -Position $cursor
                    } else {
                        $previous = Get-GemPreviousTextIndex -Text $buffer -Position $cursor
                    }
                    [void]$undoStack.Add([pscustomobject]@{ Buffer = $buffer; Cursor = $cursor })
                    if ($undoStack.Count -gt 100) { $undoStack.RemoveAt(0) }
                    $redoStack.Clear()
                    $buffer = $buffer.Remove($previous,$cursor - $previous)
                    $cursor = $previous
                    $changed = $true
                }
            } elseif ($key.Key -eq [ConsoleKey]::Delete) {
                if ($control) {
                    $next = Get-GemWordEnd -Text $buffer -Position $cursor
                } else {
                    $next = Get-GemNextTextIndex -Text $buffer -Position $cursor
                }
                if ($next -gt $cursor) {
                    [void]$undoStack.Add([pscustomobject]@{ Buffer = $buffer; Cursor = $cursor })
                    if ($undoStack.Count -gt 100) { $undoStack.RemoveAt(0) }
                    $redoStack.Clear()
                    $buffer = $buffer.Remove($cursor,$next - $cursor)
                    $changed = $true
                }
            } elseif ($key.Key -eq [ConsoleKey]::LeftArrow -or ($control -and $key.Key -eq [ConsoleKey]::B)) {
                if ($cursor -gt 0) {
                    if ($key.Key -eq [ConsoleKey]::LeftArrow -and $control) {
                        $cursor = Get-GemWordStart -Text $buffer -Position $cursor
                    } else {
                        $cursor = Get-GemPreviousTextIndex -Text $buffer -Position $cursor
                    }
                }
            } elseif ($key.Key -eq [ConsoleKey]::RightArrow -or ($control -and $key.Key -eq [ConsoleKey]::F)) {
                if ($cursor -lt $buffer.Length) {
                    if ($key.Key -eq [ConsoleKey]::RightArrow -and $control) {
                        $cursor = Get-GemWordEnd -Text $buffer -Position $cursor
                    } else {
                        $cursor = Get-GemNextTextIndex -Text $buffer -Position $cursor
                    }
                }
            } elseif ($alt -and ($key.Key -eq [ConsoleKey]::B -or $key.Key -eq [ConsoleKey]::F)) {
                if ($key.Key -eq [ConsoleKey]::B) {
                    $cursor = Get-GemWordStart -Text $buffer -Position $cursor
                } else {
                    $cursor = Get-GemWordEnd -Text $buffer -Position $cursor
                }
            } elseif ($control -and $key.Key -eq [ConsoleKey]::Home) {
                $cursor = 0
            } elseif ($control -and $key.Key -eq [ConsoleKey]::End) {
                $cursor = $buffer.Length
            } elseif ($key.Key -eq [ConsoleKey]::Home -or ($control -and $key.Key -eq [ConsoleKey]::A)) {
                $lineStart = $(if ($cursor -gt 0) { $buffer.LastIndexOf([char]10,$cursor - 1) } else { -1 })
                $cursor = if ($lineStart -lt 0) { 0 } else { $lineStart + 1 }
            } elseif ($key.Key -eq [ConsoleKey]::End -or ($control -and $key.Key -eq [ConsoleKey]::E)) {
                $lineEnd = $buffer.IndexOf([char]10,$cursor)
                $cursor = if ($lineEnd -lt 0) { $buffer.Length } else { $lineEnd }
            } elseif ($control -and $key.Key -eq [ConsoleKey]::P) {
                if ($script:MiraInputHistory.Count -gt 0) {
                    if ($historyIndex -eq -1) {
                        $historyDraft = $buffer
                        $historyIndex = $script:MiraInputHistory.Count - 1
                    } elseif ($historyIndex -gt 0) {
                        --$historyIndex
                    }
                    if ($historyIndex -ge 0) {
                        $buffer = [string]$script:MiraInputHistory[$historyIndex]
                        $cursor = $buffer.Length
                    }
                }
            } elseif ($control -and $key.Key -eq [ConsoleKey]::N) {
                if ($historyIndex -ge 0) {
                    if ($historyIndex -lt ($script:MiraInputHistory.Count - 1)) {
                        ++$historyIndex
                        $buffer = [string]$script:MiraInputHistory[$historyIndex]
                    } else {
                        $historyIndex = -1
                        $buffer = $historyDraft
                    }
                    $cursor = $buffer.Length
                }
            } elseif ($key.Key -eq [ConsoleKey]::UpArrow -or $key.Key -eq [ConsoleKey]::DownArrow) {
                $lineStart = $(if ($cursor -gt 0) { $buffer.LastIndexOf([char]10,$cursor - 1) } else { -1 })
                $lineEnd = $buffer.IndexOf([char]10,$cursor)
                $hasMultipleLines = ($buffer.IndexOf([char]10) -ge 0)
                if ($hasMultipleLines) {
                    $column = $cursor - ($lineStart + 1)
                    if ($key.Key -eq [ConsoleKey]::UpArrow -and $lineStart -ge 0) {
                        $previousEnd = $lineStart
                        $previousStart = $(if ($previousEnd -gt 0) { $buffer.LastIndexOf([char]10,$previousEnd - 1) } else { -1 })
                        $targetStart = $previousStart + 1
                        $cursor = [Math]::Min($targetStart + $column,$previousEnd)
                    } elseif ($key.Key -eq [ConsoleKey]::DownArrow -and $lineEnd -ge 0) {
                        $targetStart = $lineEnd + 1
                        $targetEnd = $buffer.IndexOf([char]10,$targetStart)
                        if ($targetEnd -lt 0) { $targetEnd = $buffer.Length }
                        $cursor = [Math]::Min($targetStart + $column,$targetEnd)
                    } elseif ($key.Key -eq [ConsoleKey]::UpArrow -and $lineStart -lt 0) {
                        if ($script:MiraInputHistory.Count -gt 0) {
                            if ($historyIndex -eq -1) { $historyDraft = $buffer; $historyIndex = $script:MiraInputHistory.Count - 1 }
                            elseif ($historyIndex -gt 0) { --$historyIndex }
                            if ($historyIndex -ge 0) { $buffer = [string]$script:MiraInputHistory[$historyIndex]; $cursor = $buffer.Length }
                        }
                    } elseif ($key.Key -eq [ConsoleKey]::DownArrow -and $lineEnd -lt 0) {
                        if ($historyIndex -ge 0) {
                            if ($historyIndex -lt ($script:MiraInputHistory.Count - 1)) { ++$historyIndex; $buffer = [string]$script:MiraInputHistory[$historyIndex] }
                            else { $historyIndex = -1; $buffer = $historyDraft }
                            $cursor = $buffer.Length
                        }
                    }
                } else {
                    if ($key.Key -eq [ConsoleKey]::UpArrow) {
                        if ($script:MiraInputHistory.Count -gt 0) {
                            if ($historyIndex -eq -1) { $historyDraft = $buffer; $historyIndex = $script:MiraInputHistory.Count - 1 }
                            elseif ($historyIndex -gt 0) { --$historyIndex }
                            if ($historyIndex -ge 0) { $buffer = [string]$script:MiraInputHistory[$historyIndex]; $cursor = $buffer.Length }
                        }
                    } elseif ($historyIndex -ge 0) {
                        if ($historyIndex -lt ($script:MiraInputHistory.Count - 1)) { ++$historyIndex; $buffer = [string]$script:MiraInputHistory[$historyIndex] }
                        else { $historyIndex = -1; $buffer = $historyDraft }
                        $cursor = $buffer.Length
                    }
                }
            } elseif ($control -and ($key.Key -eq [ConsoleKey]::K -or $key.Key -eq [ConsoleKey]::U -or $key.Key -eq [ConsoleKey]::W)) {
                $start = $cursor
                $finish = $cursor
                if ($key.Key -eq [ConsoleKey]::K) {
                    $lineEnd = $buffer.IndexOf([char]10,$cursor)
                    if ($lineEnd -lt 0) { $lineEnd = $buffer.Length }
                    $finish = if ($lineEnd -eq $cursor -and $lineEnd -lt $buffer.Length) { $lineEnd + 1 } else { $lineEnd }
                } elseif ($key.Key -eq [ConsoleKey]::U) {
                    $lineStart = $(if ($cursor -gt 0) { $buffer.LastIndexOf([char]10,$cursor - 1) } else { -1 })
                    $start = if ($lineStart -lt 0) { 0 } else { $lineStart + 1 }
                } else {
                    $start = Get-GemWordStart -Text $buffer -Position $cursor
                }
                if ($finish -gt $start) {
                    $cut = $buffer.Substring($start,$finish - $start)
                    [void]$script:GemKillRing.Insert(0,$cut)
                    while ($script:GemKillRing.Count -gt 20) { $script:GemKillRing.RemoveAt($script:GemKillRing.Count - 1) }
                    [void]$undoStack.Add([pscustomobject]@{ Buffer = $buffer; Cursor = $cursor })
                    if ($undoStack.Count -gt 100) { $undoStack.RemoveAt(0) }
                    $redoStack.Clear()
                    $buffer = $buffer.Remove($start,$finish - $start)
                    $cursor = $start
                    $changed = $true
                }
            } elseif ($alt -and ($key.Key -eq [ConsoleKey]::D -or $key.Key -eq [ConsoleKey]::Backspace)) {
                $start = $cursor
                $finish = $cursor
                if ($key.Key -eq [ConsoleKey]::D) {
                    $finish = Get-GemWordEnd -Text $buffer -Position $cursor
                } else {
                    $start = Get-GemWordStart -Text $buffer -Position $cursor
                }
                if ($finish -gt $start) {
                    $cut = $buffer.Substring($start,$finish - $start)
                    [void]$script:GemKillRing.Insert(0,$cut)
                    while ($script:GemKillRing.Count -gt 20) { $script:GemKillRing.RemoveAt($script:GemKillRing.Count - 1) }
                    [void]$undoStack.Add([pscustomobject]@{ Buffer = $buffer; Cursor = $cursor })
                    if ($undoStack.Count -gt 100) { $undoStack.RemoveAt(0) }
                    $redoStack.Clear()
                    $buffer = $buffer.Remove($start,$finish - $start)
                    $cursor = $start
                    $changed = $true
                }
            } elseif ($control -and $key.Key -eq [ConsoleKey]::Y) {
                if ($script:GemKillRing.Count -gt 0) {
                    $yank = [string]$script:GemKillRing[0]
                    [void]$undoStack.Add([pscustomobject]@{ Buffer = $buffer; Cursor = $cursor })
                    if ($undoStack.Count -gt 100) { $undoStack.RemoveAt(0) }
                    $redoStack.Clear()
                    $lastYankStart = $cursor
                    $lastYankLength = $yank.Length
                    $killRingIndex = 0
                    $buffer = $buffer.Insert($cursor,$yank)
                    $cursor += $yank.Length
                    $changed = $true
                }
            } elseif ($control -and $key.Key -eq [ConsoleKey]::V) {
                try {
                    $paste = [string](Get-Clipboard -Raw -ErrorAction Stop)
                    if (-not [string]::IsNullOrEmpty($paste)) {
                        $paste = [regex]::Replace($paste,'\r\n|\r',([string][char]10))
                        $clean = New-Object System.Text.StringBuilder
                        foreach ($character in $paste.ToCharArray()) {
                            if ($character -eq [char]10 -or $character -eq [char]9 -or -not [char]::IsControl($character)) {
                                [void]$clean.Append($character)
                            }
                        }
                        $paste = $clean.ToString()
                        if ($paste.Length -gt 0) {
                            [void]$undoStack.Add([pscustomobject]@{ Buffer = $buffer; Cursor = $cursor })
                            if ($undoStack.Count -gt 100) { $undoStack.RemoveAt(0) }
                            $redoStack.Clear()
                            $buffer = $buffer.Insert($cursor,$paste)
                            $cursor += $paste.Length
                            $changed = $true
                        }
                    }
                } catch {
                    try { [Console]::Beep(700,50) } catch {}
                }
            } elseif ($control -and $key.Key -eq [ConsoleKey]::T) {
                if ($buffer.Length -ge 2 -and $cursor -gt 0) {
                    if ($cursor -eq $buffer.Length) {
                        $rightEnd = $cursor
                        $rightStart = Get-GemPreviousTextIndex -Text $buffer -Position $cursor
                        $leftEnd = $rightStart
                        $leftStart = Get-GemPreviousTextIndex -Text $buffer -Position $rightStart
                    } else {
                        $leftEnd = $cursor
                        $rightStart = $cursor
                        $rightEnd = Get-GemNextTextIndex -Text $buffer -Position $rightStart
                        $leftStart = Get-GemPreviousTextIndex -Text $buffer -Position $leftEnd
                    }
                    if ($leftStart -lt $leftEnd -and $rightEnd -gt $rightStart) {
                        $leftText = $buffer.Substring($leftStart,$leftEnd - $leftStart)
                        $rightText = $buffer.Substring($rightStart,$rightEnd - $rightStart)
                        [void]$undoStack.Add([pscustomobject]@{ Buffer = $buffer; Cursor = $cursor })
                        if ($undoStack.Count -gt 100) { $undoStack.RemoveAt(0) }
                        $redoStack.Clear()
                        $buffer = $buffer.Substring(0,$leftStart) + $rightText + $leftText + $buffer.Substring($rightEnd)
                        $cursor = $rightEnd
                        $changed = $true
                    }
                }
            } elseif ($alt -and $key.Key -eq [ConsoleKey]::T) {
                $firstStart = Get-GemWordStart -Text $buffer -Position $cursor
                $firstEnd = Get-GemWordEnd -Text $buffer -Position $firstStart
                $secondStart = Get-GemWordEnd -Text $buffer -Position $firstEnd
                if ($firstEnd -gt $firstStart -and $secondStart -lt $buffer.Length) {
                    $secondEnd = Get-GemWordEnd -Text $buffer -Position $secondStart
                    if ($secondEnd -gt $secondStart) {
                        [void]$undoStack.Add([pscustomobject]@{ Buffer = $buffer; Cursor = $cursor })
                        if ($undoStack.Count -gt 100) { $undoStack.RemoveAt(0) }
                        $redoStack.Clear()
                        $firstWord = $buffer.Substring($firstStart,$firstEnd - $firstStart)
                        $separator = $buffer.Substring($firstEnd,$secondStart - $firstEnd)
                        $secondWord = $buffer.Substring($secondStart,$secondEnd - $secondStart)
                        $buffer = $buffer.Substring(0,$firstStart) + $secondWord + $separator + $firstWord + $buffer.Substring($secondEnd)
                        $cursor = $firstStart + $secondWord.Length + $separator.Length + $firstWord.Length
                        $changed = $true
                    }
                }
            } elseif ($alt -and ($key.Key -eq [ConsoleKey]::C -or $key.Key -eq [ConsoleKey]::U -or $key.Key -eq [ConsoleKey]::L)) {
                $wordStart = Get-GemWordStart -Text $buffer -Position $cursor
                $wordEnd = Get-GemWordEnd -Text $buffer -Position $wordStart
                if ($wordEnd -gt $wordStart) {
                    [void]$undoStack.Add([pscustomobject]@{ Buffer = $buffer; Cursor = $cursor })
                    if ($undoStack.Count -gt 100) { $undoStack.RemoveAt(0) }
                    $redoStack.Clear()
                    $word = $buffer.Substring($wordStart,$wordEnd - $wordStart)
                    if ($key.Key -eq [ConsoleKey]::U) {
                        $changedWord = $word.ToUpperInvariant()
                    } elseif ($key.Key -eq [ConsoleKey]::L) {
                        $changedWord = $word.ToLowerInvariant()
                    } else {
                        $changedWord = $word.Substring(0,1).ToUpperInvariant() + $word.Substring(1).ToLowerInvariant()
                    }
                    $buffer = $buffer.Substring(0,$wordStart) + $changedWord + $buffer.Substring($wordEnd)
                    $cursor = $wordStart + $changedWord.Length
                    $changed = $true
                }
            } elseif ($alt -and $key.Key -eq [ConsoleKey]::Y) {
                if ($lastYankStart -ge 0 -and $script:GemKillRing.Count -gt 1) {
                    [void]$undoStack.Add([pscustomobject]@{ Buffer = $buffer; Cursor = $cursor })
                    if ($undoStack.Count -gt 100) { $undoStack.RemoveAt(0) }
                    $redoStack.Clear()
                    $buffer = $buffer.Remove($lastYankStart,$lastYankLength)
                    $killRingIndex = ($killRingIndex + 1) % $script:GemKillRing.Count
                    $yank = [string]$script:GemKillRing[$killRingIndex]
                    $buffer = $buffer.Insert($lastYankStart,$yank)
                    $lastYankLength = $yank.Length
                    $cursor = $lastYankStart + $lastYankLength
                    $changed = $true
                } else {
                    try { [Console]::Beep(700,50) } catch {}
                }
            } elseif ($alt -and ($key.KeyChar -eq '<' -or $key.KeyChar -eq '>')) {
                if ($script:MiraInputHistory.Count -gt 0) {
                    if ($historyIndex -eq -1) { $historyDraft = $buffer }
                    $historyIndex = if ($key.KeyChar -eq '<') { 0 } else { $script:MiraInputHistory.Count - 1 }
                    $buffer = [string]$script:MiraInputHistory[$historyIndex]
                    $cursor = $buffer.Length
                } else {
                    try { [Console]::Beep(700,50) } catch {}
                }
            } elseif ($control -and $key.Key -eq [ConsoleKey]::L) {
                [Console]::Clear()
                $anchorRow = [Console]::CursorTop
                $renderState.LastRows = @()
                $renderState.LastFieldRows = 0
                $renderState.LastMenuRows = 0
                $renderState.LastMenuTop = -1
                $null = & $render $buffer $cursor $promptText $completionValues $completionLabels $completionIndex
                continue
            } elseif ($control -and $shift -and $key.Key -eq [ConsoleKey]::Z) {
                if ($redoStack.Count -gt 0) {
                    [void]$undoStack.Add([pscustomobject]@{ Buffer = $buffer; Cursor = $cursor })
                    $state = $redoStack[$redoStack.Count - 1]
                    $redoStack.RemoveAt($redoStack.Count - 1)
                    $buffer = [string]$state.Buffer
                    $cursor = [int]$state.Cursor
                    $changed = $true
                }
            } elseif (($control -and $key.Key -eq [ConsoleKey]::Z) -or $key.KeyChar -eq [char]31) {
                if ($undoStack.Count -gt 0) {
                    [void]$redoStack.Add([pscustomobject]@{ Buffer = $buffer; Cursor = $cursor })
                    $state = $undoStack[$undoStack.Count - 1]
                    $undoStack.RemoveAt($undoStack.Count - 1)
                    $buffer = [string]$state.Buffer
                    $cursor = [int]$state.Cursor
                    $changed = $true
                }
            } elseif ($control -and $key.Key -eq [ConsoleKey]::Q) {
                $quoted = Read-GemEditorKey
                if ($quoted.Key -eq [ConsoleKey]::Enter) {
                    $insertText = [string][char]10
                } else {
                    $insertText = [string]$quoted.KeyChar
                }
                if (-not [string]::IsNullOrEmpty($insertText) -and $insertText -ne [string][char]0) {
                    [void]$undoStack.Add([pscustomobject]@{ Buffer = $buffer; Cursor = $cursor })
                    if ($undoStack.Count -gt 100) { $undoStack.RemoveAt(0) }
                    $redoStack.Clear()
                    $buffer = $buffer.Insert($cursor,$insertText)
                    $cursor += $insertText.Length
                    $changed = $true
                }
            } elseif (-not [char]::IsControl($key.KeyChar) -and -not $control -and -not $alt) {
                $insertText = [string]$key.KeyChar
                if (-not [string]::IsNullOrEmpty($insertText) -and $insertText -ne [string][char]0) {
                    [void]$undoStack.Add([pscustomobject]@{ Buffer = $buffer; Cursor = $cursor })
                    if ($undoStack.Count -gt 100) { $undoStack.RemoveAt(0) }
                    $redoStack.Clear()
                    $buffer = $buffer.Insert($cursor,$insertText)
                    $cursor += $insertText.Length
                    $changed = $true

                    # Console paste arrives as a burst of key records in classic
                    # conhost and some terminal hosts. Fold printable records
                    # into one edit; preserve control keys for the main loop.
                    while (Test-GemEditorKeyAvailable) {
                        $pasteKey = Read-GemEditorKey
                        if ($pasteKey.Key -eq [ConsoleKey]::Enter -or
                            $pasteKey.KeyChar -eq [char]13 -or
                            $pasteKey.KeyChar -eq [char]10) {
                            if ($pasteKey.KeyChar -eq [char]10 -and $buffer.EndsWith([string][char]10)) {
                                continue
                            }
                            if (Test-GemEditorKeyAvailable) {
                                if ($buffer.EndsWith([string][char]13)) {
                                    $buffer = $buffer.Substring(0,$buffer.Length - 1)
                                    --$cursor
                                }
                                $buffer = $buffer.Insert($cursor,[string][char]10)
                                ++$cursor
                                continue
                            }
                            [void]$pendingKeys.Enqueue($pasteKey)
                            break
                        }

                        $pasteControl = (($pasteKey.Modifiers -band [ConsoleModifiers]::Control) -ne 0)
                        $pasteAlt = (($pasteKey.Modifiers -band [ConsoleModifiers]::Alt) -ne 0)
                        if ([char]::IsControl($pasteKey.KeyChar) -or $pasteControl -or $pasteAlt) {
                            [void]$pendingKeys.Enqueue($pasteKey)
                            break
                        }

                        $pasteText = [string]$pasteKey.KeyChar
                        if (-not [string]::IsNullOrEmpty($pasteText) -and $pasteText -ne [string][char]0) {
                            $buffer = $buffer.Insert($cursor,$pasteText)
                            $cursor += $pasteText.Length
                        }
                    }
                }
            }

            if ($changed) {
                $historyIndex = -1
                $searchTerm = $null
            }

            if ($changed -or $buffer -ne $oldBuffer -or $key.Key -eq [ConsoleKey]::Tab -or
                $key.Key -eq [ConsoleKey]::Escape -or $key.Key -eq [ConsoleKey]::LeftArrow -or
                $key.Key -eq [ConsoleKey]::RightArrow -or $key.Key -eq [ConsoleKey]::Home -or
                $key.Key -eq [ConsoleKey]::End -or $key.Key -eq [ConsoleKey]::UpArrow -or
                $key.Key -eq [ConsoleKey]::DownArrow -or $control -or $alt) {
                $null = & $render $buffer $cursor $promptText $completionValues $completionLabels $completionIndex
            }
        }
    } finally {
        if ($stateCaptured) {
            try { [Console]::ForegroundColor = $oldForeground } catch {}
            try { [Console]::BackgroundColor = $oldBackground } catch {}
            try { [Console]::CursorVisible = $oldCursorVisible } catch {}
            try { [Console]::TreatControlCAsInput = $oldTreatControlCAsInput } catch {}
        } else {
            try { [Console]::TreatControlCAsInput = $false } catch {}
            try { [Console]::CursorVisible = $true } catch {}
        }
    }
}

function Read-GemLineFallback {
    param([System.Collections.IList]$Contents,[string]$InitialText = '')

    $useConsoleReader = $false
    try {
        $useConsoleReader = ($Host.Name -eq 'ConsoleHost' -and -not [Console]::IsInputRedirected)
    } catch {
        $useConsoleReader = $false
    }

    if (-not $useConsoleReader) {
        return Read-Host '> '
    }

    try {
        return Read-GemLineConsole -Contents $Contents -InitialText $InitialText
    } catch {
        $script:GemmaTuiEnabled = $false
        try { [Console]::TreatControlCAsInput = $false } catch {}
        try { [Console]::CursorVisible = $true } catch {}
        Write-Host ('[Console input fallback] ' + $_.Exception.Message) -ForegroundColor Yellow
        return Read-Host '   >'
    }
}

. (Join-Path $PSScriptRoot 'agent\ChatLoop.ps1')
if ($script:GemmaStartupProfile) {
    $script:GemmaStartupStopwatch.Stop()
    Write-Host (('[GEMMA startup] Module load: {0} ms' -f $script:GemmaStartupStopwatch.ElapsedMilliseconds)) -ForegroundColor DarkGray
}
Start-GemmaChatLoop
