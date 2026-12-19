# MIRA TUI CORE
# Ported from backups/mira-tui-1.0.5-fat-shell.ps1.
# Shared terminal backend and temporary completion-pane renderer.
# Windows PowerShell 5.1 / PowerShell 7; no external module dependency.

$script:GemmaTuiTranscriptVersion = 0
$script:GemmaTuiTranscriptRowsCache = $null
$script:GemmaTuiTranscriptRowsCacheWidth = -1
$script:GemmaTuiTranscriptRowsCacheVersion = -1

$script:GemTuiUseVtCursor = $false
try {
    if ($env:WT_SESSION -or $env:ConEmuANSI -eq 'ON' -or $env:TERM) {
        $script:GemTuiUseVtCursor = $true
    }
} catch {}

function Set-GemTuiCursorPosition {
    param([int]$X,[int]$Y)

    try {
        $bufferWidth = [Console]::BufferWidth
        $bufferHeight = [Console]::BufferHeight
        if ($bufferWidth -le 0 -or $bufferHeight -le 0) { return $false }
        $X = [Math]::Max(0,[Math]::Min($X,$bufferWidth - 1))
        $Y = [Math]::Max(0,[Math]::Min($Y,$bufferHeight - 1))
        [Console]::SetCursorPosition($X,$Y)
        return $true
    } catch {
        try {
            $raw = $Host.UI.RawUI
            $bufferWidth = [int]$raw.BufferSize.Width
            $bufferHeight = [int]$raw.BufferSize.Height
            if ($bufferWidth -le 0 -or $bufferHeight -le 0) { return $false }
            $X = [Math]::Max(0,[Math]::Min($X,$bufferWidth - 1))
            $Y = [Math]::Max(0,[Math]::Min($Y,$bufferHeight - 1))
            $raw.CursorPosition = New-Object System.Management.Automation.Host.Coordinates($X,$Y)
            return $true
        } catch { return $false }
    }
}

function Get-GemTuiCursorTop {
    try { return [Console]::CursorTop } catch {
        try { return [int]$Host.UI.RawUI.CursorPosition.Y } catch { return 0 }
    }
}

function Get-GemTuiWindowWidth {
    try {
        $width = [Console]::WindowWidth
        if ($width -gt 0) { return $width }
    } catch {}
    try {
        $width = $Host.UI.RawUI.WindowSize.Width
        if ($width -gt 0) { return $width }
    } catch {}
    return 80
}

function Get-GemTuiWindowHeight {
    try {
        $height = [Console]::WindowHeight
        if ($height -gt 0) { return $height }
    } catch {}
    try {
        $height = $Host.UI.RawUI.WindowSize.Height
        if ($height -gt 0) { return $height }
    } catch {}
    return 25
}

function Get-GemTuiWindowTop {
    try { return [Console]::WindowTop } catch {
        try { return [int]$Host.UI.RawUI.WindowPosition.Y } catch { return 0 }
    }
}

function Get-GemTuiBufferHeight {
    try {
        $height = [Console]::BufferHeight
        if ($height -gt 0) { return $height }
    } catch {}
    try {
        $height = $Host.UI.RawUI.BufferSize.Height
        if ($height -gt 0) { return $height }
    } catch {}
    return (Get-GemTuiWindowTop) + (Get-GemTuiWindowHeight)
}

function Read-GemTuiKey {
    try {
        return [Console]::ReadKey($true)
    } catch {
        $raw = $Host.UI.RawUI.ReadKey('NoEcho,IncludeKeyDown')
        $mods = [ConsoleModifiers]0
        $state = [int]$raw.ControlKeyState
        if (($state -band 16) -ne 0) { $mods = $mods -bor [ConsoleModifiers]::Shift }
        if (($state -band 12) -ne 0) { $mods = $mods -bor [ConsoleModifiers]::Control }
        if (($state -band 3) -ne 0) { $mods = $mods -bor [ConsoleModifiers]::Alt }
        return New-Object PSObject -Property @{
            Key = [ConsoleKey][int]$raw.VirtualKeyCode
            KeyChar = [char]$raw.Character
            Modifiers = $mods
        }
    }
}

function Test-GemTuiKeyAvailable {
    try { return [Console]::KeyAvailable } catch {
        try { return [bool]$Host.UI.RawUI.KeyAvailable } catch { return $false }
    }
}

function Get-GemTuiCompletionLayout {
    param(
        [string[]]$Items,
        [int]$PromptRow
    )

    $width = [Math]::Max(40,(Get-GemTuiWindowWidth))
    $windowHeight = [Math]::Max(10,(Get-GemTuiWindowHeight))
    $windowTop = Get-GemTuiWindowTop
    $windowBottom = $windowTop + $windowHeight
    $maxRows = [Math]::Max(1,[Math]::Min(8,$windowHeight - 6))

    $maxName = 1
    foreach ($item in $Items) {
        if ($null -ne $item -and ([string]$item).Length -gt $maxName) {
            $maxName = ([string]$item).Length
        }
    }

    # Keep columns useful on narrow consoles and stop one long path from
    # forcing every other candidate into a single-column list.
    $targetCellWidth = [Math]::Max(14,[Math]::Min(34,$maxName + 3))
    $columns = [Math]::Max(1,[Math]::Min(4,[int][Math]::Floor(($width - 4) / [double]$targetCellWidth)))
    $innerWidth = [Math]::Max(1,$width - 2)
    $cellWidth = [Math]::Max(1,[int][Math]::Floor($innerWidth / [double]$columns))

    $visibleRows = [Math]::Min($maxRows,[Math]::Max(1,[int][Math]::Ceiling($Items.Count / [double]$columns)))
    $menuHeight = $visibleRows + 3
    $below = $windowBottom - ($PromptRow + 1)
    $above = $PromptRow - $windowTop

    if ($below -ge $menuHeight) {
        $top = $PromptRow + 1
    } elseif ($above -ge $menuHeight) {
        $top = $PromptRow - $menuHeight
    } else {
        $available = [Math]::Max(1,[Math]::Max($below,$above) - 3)
        $visibleRows = [Math]::Max(1,[Math]::Min($visibleRows,$available))
        $menuHeight = $visibleRows + 3
        if ($below -ge $above) { $top = $PromptRow + 1 } else { $top = [Math]::Max($windowTop,$PromptRow - $menuHeight) }
    }

    return [pscustomobject]@{
        Top = [int]$top
        Rows = [int]$visibleRows
        Columns = [int]$columns
        CellWidth = [int]$cellWidth
        Width = [int]$width
        Height = [int]$menuHeight
        PageSize = [int]($visibleRows * $columns)
        ItemCount = [int]$Items.Count
    }
}

function Clear-GemTuiCompletionMenu {
    param([object]$Layout)

    if ($null -eq $Layout) { return }
    $clearWidth = [Math]::Max(1,[int]$Layout.Width - 1)
    for ($rowIndex = 0; $rowIndex -lt [int]$Layout.Height; $rowIndex++) {
        if (Set-GemTuiCursorPosition -X 0 -Y ([int]$Layout.Top + $rowIndex)) {
            [Console]::Write((' ' * $clearWidth))
        }
    }
}

function Draw-GemTuiCompletionMenu {
    param(
        [string[]]$Items,
        [int]$SelectedIndex,
        [object]$Layout,
        [string]$Kind = 'completion'
    )

    if ($null -eq $Layout -or $Items.Count -eq 0) { return }
    $oldForeground = [Console]::ForegroundColor
    $oldBackground = [Console]::BackgroundColor
    $width = [int]$Layout.Width
    $clearWidth = [Math]::Max(1,$width - 1)
    $pageSize = [Math]::Max(1,[int]$Layout.PageSize)
    $pageStart = [int]([Math]::Floor($SelectedIndex / [double]$pageSize) * $pageSize)
    $pageNumber = [int][Math]::Floor($SelectedIndex / [double]$pageSize) + 1
    $pageCount = [int][Math]::Ceiling($Items.Count / [double]$pageSize)

    $tl = [string][char]0x250C
    $tr = [string][char]0x2510
    $bl = [string][char]0x2514
    $br = [string][char]0x2518
    $hz = [string][char]0x2500
    $vt = [string][char]0x2502

    $title = (' {0}  {1}  {2}/{3} ' -f $Kind,$Items.Count,($SelectedIndex + 1),$Items.Count)
    $headerInner = [Math]::Max(0,$clearWidth - 2)
    if ($title.Length -gt $headerInner) { $title = $title.Substring(0,$headerInner) }
    $header = $tl + $title + ($hz * [Math]::Max(0,$headerInner - $title.Length)) + $tr

    $hint = ' j/k or Up/Down move   Enter select   Esc cancel '
    if ($hint.Length -gt $headerInner) { $hint = $hint.Substring(0,$headerInner) }
    $hintLine = $vt + $hint.PadRight($headerInner) + $vt

    try {
        if (-not (Set-GemTuiCursorPosition -X 0 -Y ([int]$Layout.Top))) { return }
        [Console]::ForegroundColor = [ConsoleColor]::Cyan
        [Console]::BackgroundColor = $oldBackground
        [Console]::Write($header.PadRight($clearWidth).Substring(0,$clearWidth))
        [Console]::WriteLine()

        [Console]::ForegroundColor = [ConsoleColor]::DarkGray
        [Console]::Write($hintLine.PadRight($clearWidth).Substring(0,$clearWidth))
        [Console]::WriteLine()

        for ($rowIndex = 0; $rowIndex -lt [int]$Layout.Rows; $rowIndex++) {
            if (-not (Set-GemTuiCursorPosition -X 0 -Y ([int]$Layout.Top + 2 + $rowIndex))) { continue }
            [Console]::Write($vt)
            for ($columnIndex = 0; $columnIndex -lt [int]$Layout.Columns; $columnIndex++) {
                $itemIndex = $pageStart + $rowIndex + ($columnIndex * [int]$Layout.Rows)
                $cellWidth = [int]$Layout.CellWidth
                if ($columnIndex -eq ([int]$Layout.Columns - 1)) {
                    $cellWidth = $headerInner - ($columnIndex * [int]$Layout.CellWidth)
                }
                $cellWidth = [Math]::Max(1,$cellWidth)
                if ($itemIndex -lt $Items.Count) {
                    $label = [string]$Items[$itemIndex]
                    $prefix = if ($itemIndex -eq $SelectedIndex) { '> ' } else { '  ' }
                    $labelWidth = [Math]::Max(0,$cellWidth - $prefix.Length)
                    if ($label.Length -gt $labelWidth) {
                        if ($labelWidth -gt 1) { $label = $label.Substring(0,$labelWidth - 1) + [string][char]0x2026 }
                        else { $label = $label.Substring(0,$labelWidth) }
                    }
                    $cell = $prefix + $label
                    if ($itemIndex -eq $SelectedIndex) {
                        [Console]::ForegroundColor = [ConsoleColor]::White
                        [Console]::BackgroundColor = [ConsoleColor]::DarkCyan
                    } else {
                        [Console]::ForegroundColor = [ConsoleColor]::Gray
                        [Console]::BackgroundColor = $oldBackground
                    }
                    [Console]::Write($cell.PadRight($cellWidth))
                    [Console]::ForegroundColor = [ConsoleColor]::Gray
                    [Console]::BackgroundColor = $oldBackground
                } else {
                    [Console]::Write((' ' * $cellWidth))
                }
            }
            [Console]::ForegroundColor = [ConsoleColor]::DarkGray
            [Console]::BackgroundColor = $oldBackground
            [Console]::Write($vt)
        }

        if (-not (Set-GemTuiCursorPosition -X 0 -Y ([int]$Layout.Top + 2 + [int]$Layout.Rows))) { return }
        $footerText = (' {0}/{1}  page {2}/{3} ' -f ($SelectedIndex + 1),$Items.Count,$pageNumber,$pageCount)
        if ($footerText.Length -gt $headerInner) { $footerText = $footerText.Substring(0,$headerInner) }
        $footer = $bl + $footerText + ($hz * [Math]::Max(0,$headerInner - $footerText.Length)) + $br
        [Console]::ForegroundColor = [ConsoleColor]::DarkGray
        [Console]::BackgroundColor = $oldBackground
        [Console]::Write($footer.PadRight($clearWidth).Substring(0,$clearWidth))
        [Console]::ForegroundColor = $oldForeground
        [Console]::BackgroundColor = $oldBackground
    } finally {
        [Console]::ForegroundColor = $oldForeground
        [Console]::BackgroundColor = $oldBackground
    }
}

function Get-GemTuiLayout {
    param([int]$WindowWidth=0,[int]$WindowHeight=0,[int]$WindowTop=-1,[int]$BufferHeight=0,[int]$PreferredEditorRows=5)
    if ($WindowWidth -le 0) { $WindowWidth = Get-GemTuiWindowWidth }
    if ($WindowHeight -le 0) { $WindowHeight = Get-GemTuiWindowHeight }
    if ($WindowTop -lt 0) { $WindowTop = Get-GemTuiWindowTop }
    if ($BufferHeight -le 0) { $BufferHeight = Get-GemTuiBufferHeight }
    $WindowWidth = [Math]::Max(8,$WindowWidth)
    $WindowHeight = [Math]::Max(1,$WindowHeight)
    $WindowTop = [Math]::Max(0,[Math]::Min($WindowTop,[Math]::Max(0,$BufferHeight - 1)))
    $windowBottom = [Math]::Min($BufferHeight,$WindowTop + $WindowHeight)
    if ($windowBottom -le $WindowTop) { $windowBottom = $WindowTop + 1 }
    $availableHeight = [Math]::Max(1,$windowBottom - $WindowTop)
    if ($availableHeight -eq 1) {
        return [pscustomobject]@{
            WindowTop=[int]$WindowTop; WindowBottom=[int]$windowBottom
            WindowWidth=[int]$WindowWidth; WindowHeight=1
            BufferHeight=[int]$BufferHeight; UsableWidth=[int][Math]::Max(1,$WindowWidth - 1)
            OutputTop=[int]$WindowTop; OutputBottom=([int]$WindowTop - 1); OutputHeight=0
            SeparatorRow=-1; EditorTop=[int]$WindowTop; EditorRows=1; StatusRow=-1
        }
    }
    $maxEditorRows = [Math]::Max(1,$availableHeight - 3)
    $editorRows = [Math]::Max(1,[Math]::Min([Math]::Max(1,$PreferredEditorRows),$maxEditorRows))
    $statusRow = $windowBottom - 1
    $editorTop = $statusRow - $editorRows
    if ($editorTop -lt $WindowTop) {
        $editorRows = [Math]::Max(1,$statusRow - $WindowTop)
        $editorTop = $statusRow - $editorRows
    }
    $separatorRow = $editorTop - 1
    $outputTop = $WindowTop
    $outputBottom = $separatorRow - 1
    $outputHeight = [Math]::Max(0,$outputBottom - $outputTop + 1)
    return [pscustomobject]@{
        WindowTop=[int]$WindowTop; WindowBottom=[int]$windowBottom
        WindowWidth=[int]$WindowWidth; WindowHeight=[int]$availableHeight
        BufferHeight=[int]$BufferHeight; UsableWidth=[int][Math]::Max(1,$WindowWidth - 1)
        OutputTop=[int]$outputTop; OutputBottom=[int]$outputBottom; OutputHeight=[int]$outputHeight
        SeparatorRow=[int]$separatorRow; EditorTop=[int]$editorTop; EditorRows=[int]$editorRows; StatusRow=[int]$statusRow
    }
}

function Get-GemTuiDisplayWidth {
    param([AllowEmptyString()][string]$Text)
    if ($null -eq $Text) { return 0 }
    $column = 0
    $enumerator = [Globalization.StringInfo]::GetTextElementEnumerator($Text)
    while ($enumerator.MoveNext()) {
        $element = [string]$enumerator.Current
        if ($element -eq [string][char]10 -or $element -eq [string][char]13) {
            $column = 0
            continue
        }
        $column += Get-GemEditorElementWidth -Element $element -Column $column
    }
    return $column
}

function Format-GemTuiLine {
    param([AllowEmptyString()][string]$Text,[int]$Width)
    if ($null -eq $Text) { $Text = '' }
    $Width = [Math]::Max(1,$Width)
    $builder = New-Object System.Text.StringBuilder
    $column = 0
    $enumerator = [Globalization.StringInfo]::GetTextElementEnumerator($Text)
    while ($enumerator.MoveNext()) {
        $element = [string]$enumerator.Current
        if ($element -eq [string][char]10 -or $element -eq [string][char]13) { break }
        $elementWidth = Get-GemEditorElementWidth -Element $element -Column $column
        if ($column + $elementWidth -gt $Width) { break }
        if ($element -eq [string][char]9) {
            [void]$builder.Append((' ' * $elementWidth))
        } else {
            [void]$builder.Append($element)
        }
        $column += $elementWidth
    }
    if ($column -lt $Width) { [void]$builder.Append((' ' * ($Width - $column))) }
    return $builder.ToString()
}

function Add-GemTuiTranscriptEntry {
    param([ValidateSet('user','assistant','system','error')][string]$Role,[AllowEmptyString()][string]$Text)
    if ($null -eq $script:GemmaTuiTranscript) { $script:GemmaTuiTranscript = New-Object 'System.Collections.Generic.List[object]' }
    if ($null -eq $Text) { $Text = '' }
    [void]$script:GemmaTuiTranscript.Add([pscustomobject]@{ Role=$Role; Text=[string]$Text })
    while ($script:GemmaTuiTranscript.Count -gt 500) { $script:GemmaTuiTranscript.RemoveAt(0) }
    $script:GemmaTuiTranscriptVersion = [int]$script:GemmaTuiTranscriptVersion + 1
    $script:GemmaTuiTranscriptRowsCache = $null
}

function Clear-GemTuiTranscript {
    if ($null -ne $script:GemmaTuiTranscript) { $script:GemmaTuiTranscript.Clear() }
    $script:GemmaTuiTranscriptVersion = [int]$script:GemmaTuiTranscriptVersion + 1
    $script:GemmaTuiTranscriptRowsCache = $null
}

function Add-GemTuiWrappedRows {
    param([System.Collections.Generic.List[object]]$Rows,[AllowEmptyString()][string]$Text,[ConsoleColor]$Color,[int]$Width)
    if ($null -eq $Rows -or [string]::IsNullOrEmpty($Text)) { return }
    if ($Text.Length -gt 12000) {
        $Text = '[Earlier text omitted from viewport]' + [string][char]10 + $Text.Substring($Text.Length - 12000)
    }
    $Text = $Text.Replace(([string][char]13 + [string][char]10),[string][char]10).Replace([string][char]13,[string][char]10)
    $visual = Get-GemEditorVisualLayout -Text $Text -Cursor $Text.Length -Width $Width -Prompt ''
    foreach ($line in @($visual.Rows)) { [void]$Rows.Add([pscustomobject]@{ Text=[string]$line; Color=$Color }) }
}

function Get-GemTuiTranscriptRows {
    param([int]$Width)
    $Width = [Math]::Max(1,$Width)
    if ($null -ne $script:GemmaTuiTranscriptRowsCache -and
        [int]$script:GemmaTuiTranscriptRowsCacheWidth -eq $Width -and
        [int]$script:GemmaTuiTranscriptRowsCacheVersion -eq [int]$script:GemmaTuiTranscriptVersion) {
        return ,$script:GemmaTuiTranscriptRowsCache
    }

    $rows = New-Object 'System.Collections.Generic.List[object]'
    if ($null -ne $script:GemmaTuiTranscript) {
        foreach ($entry in $script:GemmaTuiTranscript) {
            switch ([string]$entry.Role) {
                'user' { $prefix='You: '; $color=[ConsoleColor]::Gray }
                'assistant' { $prefix='Gemma: '; $color=[ConsoleColor]::Cyan }
                'error' { $prefix='[Error] '; $color=[ConsoleColor]::Red }
                default { $prefix=''; $color=[ConsoleColor]::DarkYellow }
            }
            Add-GemTuiWrappedRows -Rows $rows -Text ($prefix + [string]$entry.Text) -Color $color -Width $Width
            [void]$rows.Add([pscustomobject]@{ Text=''; Color=$color })
        }
    }
    $script:GemmaTuiTranscriptRowsCache = @($rows.ToArray())
    $script:GemmaTuiTranscriptRowsCacheWidth = $Width
    $script:GemmaTuiTranscriptRowsCacheVersion = [int]$script:GemmaTuiTranscriptVersion
    return ,$script:GemmaTuiTranscriptRowsCache
}

function Get-GemTuiOutputRows {
    param([int]$Width,[AllowEmptyString()][string]$Preview = '')
    $rows = New-Object 'System.Collections.Generic.List[object]'
    foreach ($row in @(Get-GemTuiTranscriptRows -Width $Width)) {
        [void]$rows.Add($row)
    }
    if (-not [string]::IsNullOrEmpty($Preview)) {
        Add-GemTuiWrappedRows -Rows $rows -Text ('Gemma: ' + $Preview) -Color ([ConsoleColor]::Cyan) -Width $Width
    }
    return @($rows.ToArray())
}

function Get-GemTuiVisibleOutputRows {
    param([object[]]$Rows,[object]$Layout)
    if ($null -eq $Layout -or [int]$Layout.OutputHeight -le 0 -or $null -eq $Rows -or $Rows.Count -eq 0) {
        return @()
    }
    $start = [Math]::Max(0,$Rows.Count - [int]$Layout.OutputHeight)
    $visible = [Math]::Min([int]$Layout.OutputHeight,$Rows.Count - $start)
    $drawTop = [int]$Layout.OutputBottom - $visible + 1
    $result = New-Object 'System.Collections.Generic.List[object]'
    for ($i = 0; $i -lt $visible; $i++) {
        $row = $Rows[$start + $i]
        [void]$result.Add([pscustomobject]@{
            Text = [string]$row.Text
            Color = [ConsoleColor]$row.Color
            Y = [int]($drawTop + $i)
        })
    }
    return @($result.ToArray())
}

function Show-GemTuiScreen {
    param([hashtable]$State,[switch]$EditorOnly)
    if ($null -eq $State) { return $null }
    $layout=Get-GemTuiLayout; $width=[int]$layout.UsableWidth; $clearLine=' '*$width
    $oldForeground=[ConsoleColor]::Gray; $oldBackground=[ConsoleColor]::Black; $oldCursorVisible=$true
    try { $oldForeground=[Console]::ForegroundColor } catch {}
    try { $oldBackground=[Console]::BackgroundColor } catch {}
    try { $oldCursorVisible=[Console]::CursorVisible } catch {}
    try {
        if (-not $EditorOnly) {
            $rows = @(Get-GemTuiOutputRows -Width $width -Preview ([string]$State.OutputText))
            for($i=0;$i -lt [int]$layout.OutputHeight;$i++) {
                $y=[int]$layout.OutputTop+$i
                if(Set-GemTuiCursorPosition -X 0 -Y $y) {
                    [Console]::ForegroundColor=$oldForeground; [Console]::BackgroundColor=$oldBackground
                    [Console]::Write($clearLine)
                }
            }
            $visibleRows = @(Get-GemTuiVisibleOutputRows -Rows $rows -Layout $layout)
            foreach ($row in $visibleRows) {
                $line = Format-GemTuiLine -Text ([string]$row.Text) -Width $width
                if (Set-GemTuiCursorPosition -X 0 -Y ([int]$row.Y)) {
                    [Console]::ForegroundColor = [ConsoleColor]$row.Color
                    [Console]::BackgroundColor = $oldBackground
                    [Console]::Write($line)
                }
            }
            if([int]$layout.SeparatorRow -ge [int]$layout.WindowTop) {
                if(Set-GemTuiCursorPosition -X 0 -Y ([int]$layout.SeparatorRow)) {
                    [Console]::ForegroundColor=[ConsoleColor]::DarkGray
                    [Console]::BackgroundColor=$oldBackground
                    [Console]::Write('-'*$width)
                }
            }
        }
        for($i=0;$i -lt [int]$layout.EditorRows;$i++) {
            if(Set-GemTuiCursorPosition -X 0 -Y ([int]$layout.EditorTop+$i)) {
                [Console]::ForegroundColor=$oldForeground; [Console]::BackgroundColor=$oldBackground
                [Console]::Write($clearLine)
            }
        }
        $buffer=[string]$State.Buffer
        $cursor=[Math]::Max(0,[Math]::Min([int]$State.Cursor,$buffer.Length))
        $prompt=if($null -ne $State.Prompt){[string]$State.Prompt}else{'> '}
        $inputLayout=Get-GemEditorVisualLayout -Text $buffer -Cursor $cursor -Width $width -Prompt $prompt
        $visualRows=@($inputLayout.Rows); if($visualRows.Count -eq 0){$visualRows=@($prompt)}
        $drawCount=[Math]::Min([int]$layout.EditorRows,$visualRows.Count)
        $maxStart=[Math]::Max(0,$visualRows.Count-$drawCount)
        $scrollStart=[Math]::Max(0,[int]$inputLayout.CursorRow-$drawCount+1)
        $scrollStart=[Math]::Min($maxStart,$scrollStart)
        $fieldStart=[int]$layout.EditorTop+([int]$layout.EditorRows-$drawCount)
        for($i=0;$i -lt $drawCount;$i++) {
            $line=Format-GemTuiLine -Text ([string]$visualRows[$scrollStart+$i]) -Width $width
            if(Set-GemTuiCursorPosition -X 0 -Y ($fieldStart+$i)) {
                [Console]::ForegroundColor=[ConsoleColor]::Cyan; [Console]::BackgroundColor=$oldBackground
                [Console]::Write($line)
            }
        }
        $status=[string]$State.Status
        if([string]::IsNullOrWhiteSpace($status)){$status='Enter send   Shift+Enter newline   Tab complete   Ctrl+C clear'}
        $statusRowVisible = ([int]$layout.StatusRow -ge [int]$layout.WindowTop)
        if($statusRowVisible -and (Set-GemTuiCursorPosition -X 0 -Y ([int]$layout.StatusRow))) {
            [Console]::ForegroundColor=[ConsoleColor]::DarkGray; [Console]::BackgroundColor=$oldBackground
            [Console]::Write((Format-GemTuiLine -Text $status -Width $width))
        }
        $cursorRow=[int]$inputLayout.CursorRow
        if($cursorRow -lt $scrollStart){$cursorRow=$scrollStart}
        if($cursorRow -ge ($scrollStart+$drawCount)){$cursorRow=$scrollStart+$drawCount-1}
        $screenRow=$fieldStart+($cursorRow-$scrollStart)
        $screenColumn=[Math]::Max(0,[Math]::Min([int]$inputLayout.CursorColumn,$width-1))
        [Console]::CursorVisible=$true
        [void](Set-GemTuiCursorPosition -X $screenColumn -Y $screenRow)
        $State.Layout=$layout
        return $layout
    } catch {
        try{[Console]::ForegroundColor=$oldForeground}catch{}
        try{[Console]::BackgroundColor=$oldBackground}catch{}
        try{[Console]::CursorVisible=$oldCursorVisible}catch{}
        return $null
    } finally {
        try{[Console]::ForegroundColor=$oldForeground}catch{}
        try{[Console]::BackgroundColor=$oldBackground}catch{}
    }
}

function Clear-GemTuiFrame {
    try {
        $layout=Get-GemTuiLayout; $width=[int]$layout.UsableWidth; $clearLine=' '*$width
        $end=[Math]::Min([int]$layout.WindowBottom,[Console]::BufferHeight)
        for($y=[int]$layout.WindowTop;$y -lt $end;$y++) {
            if(Set-GemTuiCursorPosition -X 0 -Y $y){[Console]::Write($clearLine)}
        }
        [Console]::CursorVisible=$true
        [void](Set-GemTuiCursorPosition -X 0 -Y ([int]$layout.OutputTop))
    } catch {}
}
