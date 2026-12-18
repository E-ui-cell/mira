function Get-GemmaToolConfiguration {
    param(
        [string]$InputText = '',
        [object]$History = $null,
        [string]$Provider = ''
    )

    if ($script:CommandMode) {
        return @{ Tools = $null; ToolConfig = $null }
    }

    $text = [string]$InputText
    $recentToolNames = @{}
    if ($null -ne $History) {
        $historyCount = 0
        try { $historyCount = [int]$History.Count } catch {}
        $historyStart = [Math]::Max(0,$historyCount - 8)
        for ($historyIndex = $historyStart; $historyIndex -lt $historyCount; $historyIndex++) {
            $historyTurn = $History[$historyIndex]
            foreach ($historyPart in @($historyTurn.parts)) {
                if ($null -ne $historyPart.functionCall) {
                    $priorName = [string]$historyPart.functionCall.name
                    if (-not [string]::IsNullOrWhiteSpace($priorName)) { $recentToolNames[$priorName] = $true }
                }
            }
        }
    }

    $followUp = $text -match '(?i)\b(it|them|those|these|that|there|same|again|now|next|continue|also|what about|це|їх|ці|те|там|знову|тепер|далі|також|а як щодо|ще)\b'
    $localAction = $text -match '(?i)\b(list|show|find|search|open|read|write|create|delete|remove|move|copy|rename|run|execute|launch|start|stop|kill|install|uninstall|configure|change|set|check|inspect|scan|capture|screenshot|restart|shutdown|enable|disable|download|upload|organize|clean up|cleanup|turn on|turn off|покажи|показати|знайди|знайти|пошукай|відкрий|відкрити|прочитай|прочитати|запиши|записати|створи|створити|видали|видалити|перемісти|перемістити|скопіюй|скопіювати|перейменуй|перейменувати|запусти|запустити|виконай|виконати|зупини|зупинити|встанови|встановити|налаштуй|налаштувати|зміни|змінити|перевір|перевірити|оглянь|оглянути|зроби\s+скриншот|перезапусти|перезапустити|вимкни|вимкнути|увімкни|увімкнути|завантаж|скачай|онови|оновити|закрий|закрити)\b'
    $localTarget = $text -match '(?i)\b(files?|folders?|directories|drives?|disks?|processes?|services?|registry|clipboard|desktop|windows?|settings|screens?|displays?|networks?|wi-?fi|bluetooth|powershell|cmd(?:\.exe)?|terminal|applications?|apps?|programs?|paths?|computer|pc|system|printers?|devices?|volume|sound|ip address|browser|notepad|explorer|cpu|memory|ram|battery|файл\w*|папк\w*|диск\w*|процес\w*|служб\w*|реєстр\w*|буфер\s+обміну|робоч(ий|ого)\s+стіл|вікн\w*|параметр\w*|налаштуван\w*|екран\w*|диспле\w*|мереж\w*|блютуз|термінал|застосунк\w*|додат\w*|програм\w*|шлях\w*|комп.?ютер\w*|систем\w*|принтер\w*|пристр\w*|гучн\w*|звук\w*|ip\s+адрес\w*|браузер\w*|блокнот|провідник|процесор\w*|пам.?ять|батаре\w*)\b'
    $explicitShellCommand = $text -match '(?i)\b(git|gh|npm|npx|node|python|py|pip|uv|cargo|rustc|go|dotnet|msbuild|cmake|make|wsl|ssh|scp|curl(?:\.exe)?|sox(?:\.exe)?|ffmpeg(?:\.exe)?|ffplay(?:\.exe)?|ffprobe(?:\.exe)?|magick(?:\.exe)?|adb(?:\.exe)?|fastboot(?:\.exe)?|7z|tar|robocopy|icacls|reg(?:\.exe)?|net(?:\.exe)?|tasklist|systeminfo|choco|winget|scoop|devenv|code|where(?:\.exe)?|whoami|hostname)\s+\S+'
    $explicitCmdRequest = $text -match '(?i)(\bnircmd(?:\.exe)?\b|\bcmd(?:\.exe)?\b|\bcommand\s+prompt\b|\bbatch\s+file\b|\.bat\b|\.cmd\b)'
    $needsCmd = $explicitShellCommand -or $explicitCmdRequest -or
        ($followUp -and $recentToolNames.ContainsKey('run_cmd'))
    $directAppLaunchRequest = (
        $localAction -and $text -match '(?i)\b(open|launch|start|відкрий|відкрити|запусти|запустити)\b' -and
        $text -notmatch '(?i)\b(files?|folders?|directories|documents?|settings|websites?|urls?|links?|services?|process(?:es)?|jobs?|tasks?|servers?|daemons?|administrator|as\s+admin|файл\w*|папк\w*|документ\w*|параметр\w*|налаштуван\w*|сайт\w*|посилан\w*|служб\w*|процес\w*|завдан\w*|сервер\w*|адміністратор)\b'
    )
    $directSettingsRequest = (
        $text -match '(?i)\b(open|launch|start|відкрий|відкрити|запусти|запустити)\b.{0,60}\b(settings|control\s+panel|параметр\w*|налаштуван\w*|панель\s+керування)\b'
    )
    $directWindowRequest = (
        $text -match '(?i)\b(list|show|find|enumerate|activate|focus|bring|покажи|показати|знайди|перелічи|активуй|перемкни|переключи)\b.{0,60}\b(windows?|window|вікн\w*)\b'
    )
    $directClipboardRequest = (
        $text -match '(?i)\b(read|show|display|get|copy|set|write|прочитай|покажи|відобрази|отримай|скопіюй|встанови|запиши)\b.{0,60}\b(?:clipboard|буфер\s+обміну)\b'
    )
    $needsWindowsAction = $directAppLaunchRequest -or $directSettingsRequest -or $directWindowRequest -or $directClipboardRequest -or (
        $text -match '(?i)\b(open|launch|start|activate|focus|bring|відкрий|відкрити|запусти|запустити)\b.{0,80}\b(app|application|program|notepad|explorer|calculator|calc|paint|mspaint|browser|settings|window|clipboard|блокнот|провідник|калькулятор|параметр\w*|налаштуван\w*|вікн\w*|буфер\s+обміну)\b'
    ) -or (
        $text -match '(?i)\b(open|launch|start|run|відкрий|відкрити|запусти|запустити)\s+(?:the\s+)?(?:notepad|explorer|calculator|calc|paint|mspaint|control\s+panel|task\s+manager|settings|cmd|powershell|блокнот|провідник|калькулятор|параметри|налаштування|панель\s+керування)\b'
    ) -or (
        $localAction -and $text -match '(?i)\b(settings|windows\s+settings|window|windows|gui|desktop|clipboard|ui\s+automation|параметр\w*|налаштуван\w*|вікн\w*|робочий\s+стіл|буфер\s+обміну|графічн\w*\s+інтерфейс)\b'
    ) -or (
        $localAction -and $text -match '(?i)\b(open|launch|start|відкрий|відкрити|запусти|запустити)\b' -and
        $text -notmatch '(?i)\b(files?|folders?|directories|documents?|websites?|urls?|links?|файл\w*|папк\w*|каталог\w*|тек\w*|документ\w*|сайт\w*|посилан\w*|вебсторінк\w*)\b'
    ) -or (
        $followUp -and $recentToolNames.ContainsKey('windows_action')
    )
    $nativeActionOnlyRequest = ($directAppLaunchRequest -or $directSettingsRequest -or $directWindowRequest -or $directClipboardRequest)
    $needsPowerShell = (($localAction -and $localTarget) -or
        ($text -match '(?i)\b(is|are)\b.*\b(on|enabled|running|installed|connected|active)\b' -and $localTarget) -or
        ($text -match '(?i)\b(what|which)\s+(files?|folders?|directories|processes?|services?)\b') -or
        ($followUp -and $recentToolNames.ContainsKey('run_powershell'))) -and
        -not $needsCmd -and -not $nativeActionOnlyRequest
    $needsDateTime = ($text -match '(?i)\b(what time|current time|local time|what date|current date|today.s date|what day|weekday|time ?zone|timezone|how long until|tomorrow|tonight|this morning|this afternoon|right now|котра\s+година|яка\s+година|скільки\s+часу|яка\s+дата|який\s+сьогодні\s+день|сьогоднішня\s+дата|який\s+зараз\s+час)\b') -or
        ($text -match '(?i)\btoday\b' -and $text -match '(?i)\b(date|day|time|when)\b') -or
        ($followUp -and $recentToolNames.ContainsKey('get_current_datetime'))
    $needsQuickWeb = ($text -match '(?i)\b(weather|forecast|public ip|my ip|external ip|cheat.?sheet|command help|syntax for|how do i use|погод\w*|прогноз\s+погод\w*|моя\s+ip|зовнішня\s+ip|довідка\s+щодо\s+команд|синтаксис\s+команд)\b') -or
        ($followUp -and $recentToolNames.ContainsKey('quick_web'))
    $needsSkill = (($needsPowerShell -and $text -match '(?i)\b(organize|clean up|cleanup|bulk|multiple|many|automate|automation|gui|desktop|clipboard|settings|system|troubleshoot|diagnose|permissions|startup|registry|service|організуй|організувати|прибери|очисти|масово|автоматизуй|автоматизація|робочий\s+стіл|буфер\s+обміну|параметри|система|усунь\s+неполадки|діагностуй|дозволи|автозапуск|реєстр|служба)\b') -or
        ($followUp -and $recentToolNames.ContainsKey('get_skill')))
    # The delegated web_search tool is for Gemini Developer API models only.
    # Antigravity chat uses native Google Search grounding; OpenAI has its own
    # hosted web_search tool. Do not send the Gemini-only function to either.
    $activeProvider = [string]$script:Provider
    if (-not [string]::IsNullOrWhiteSpace($Provider)) { $activeProvider = $Provider }
    $needsWebSearch = ($activeProvider -eq 'gemini')

    $declarations = @()
    if ($needsDateTime) {
        $declarations += @{
            name = 'get_current_datetime'
            description = "Return the host computer's current local date, time, weekday, and timezone."
            parameters = @{ type = 'object'; properties = @{} }
        }
    }
    if ($needsPowerShell) {
        $declarations += @{
            name = 'run_powershell'
            description = 'Run PowerShell cmdlets, .NET code, or Windows scripting in the current session. Do not wrap CMD commands, NirCmd, or installed CLI utilities in PowerShell; use run_cmd for those. Use windows_action for supported native app, Settings, window, and UI Automation operations. Returns output, PowerShell error count, and native exit_code when available. Administrator commands require Windows UAC.'
            parameters = @{
                type = 'object'
                properties = @{
                    command = @{ type = 'string'; description = 'PowerShell command to execute.' }
                    elevated = @{ type = 'boolean'; description = 'Set true only when administrator rights are required; Windows UAC remains mandatory.' }
                }
                required = @('command')
            }
        }
    }
    if ($needsCmd) {
        $declarations += @{
            name = 'run_cmd'
            description = 'Execute a native Windows CMD command directly through cmd.exe. Use for CMD/batch syntax, NirCmd, and installed command-line utilities. Supply native CMD syntax, not PowerShell syntax; do not wrap it in a PowerShell command. The command uses the same ASK/AUTOPILOT policy and returns a native exit_code.'
            parameters = @{
                type = 'object'
                properties = @{
                    command = @{ type = 'string'; description = 'The command tail exactly as CMD should parse it, without a leading cmd.exe /c.' }
                }
                required = @('command')
            }
        }
    }
    if ($needsWindowsAction) {
        $declarations += @{
            name = 'windows_action'
            description = 'Use built-in native Windows actions directly instead of recreating them in PowerShell. Actions: app-launch, settings-open, window-list, window-activate, ui-tree, ui-action, clipboard-read, clipboard-write, system-info, process-list, network-check, file-search. Example: list all currently open windows with action="window-list" and no argument. window-list, system-info, process-list, network-check, file-search, ui-tree, and clipboard-read are read-only and do not ask for approval. app-launch, settings-open, window-activate, ui-action, and clipboard-write require ASK approval. Only read or write the clipboard when explicitly requested.'
            parameters = @{
                type = 'object'
                properties = @{
                    action = @{ type = 'string'; description = 'One supported action name from the tool description.' }
                    argument = @{ type = 'string'; description = 'Action argument. app-launch: executable/path; settings-open: allowed Settings page; window-activate/ui-tree: window handle; ui-action: handle|automation-id-or-name|invoke|toggle|setvalue|optional-value; file-search: path|wildcard.' }
                }
                required = @('action')
            }
        }
    }
    if ($needsQuickWeb) {
        $declarations += @{
            name = 'quick_web'
            description = 'Quick live lookup for weather, public IP, or command help.'
            parameters = @{
                type = 'object'
                properties = @{
                    action = @{ type = 'string'; description = 'weather, public-ip, or cheatsheet.' }
                    query = @{ type = 'string'; description = 'Optional location or command topic.' }
                }
                required = @('action')
            }
        }
    }
    if ($needsSkill) {
        $declarations += @{
            name = 'get_skill'
            description = 'Load task-specific guidance when useful. Skills cannot override permissions.'
            parameters = @{
                type = 'object'
                properties = @{
                    skill = @{ type = 'string'; description = 'Skill name or list.' }
                }
                required = @('skill')
            }
        }
    }

    # web_search is declared for the model whenever search is meaningful.
    # The handler falls back to Bing scraping when grounding is OFF or no
    # Google Search backend is available.
    if ($needsWebSearch) {
        $declarations += @{
            name = 'web_search'
            description = 'Search the web. Use when you do not know something, need current/fresh information (news, prices, versions, live data, databases), or want to verify facts with sources. Returns findings with source URLs.'
            parameters = @{
                type = 'object'
                properties = @{
                    query = @{ type = 'string'; description = 'Focused search query.' }
                }
                required = @('query')
            }
        }
    }

    if ($declarations.Count -eq 0) {
        return @{ Tools = $null; ToolConfig = $null }
    }

    return @{
        Tools = @(@{ functionDeclarations = $declarations })
        ToolConfig = @{ functionCallingConfig = @{ mode = 'AUTO' } }
    }
}

function Invoke-GemmaToolCall {
    param([Parameter(Mandatory = $true)][object]$Call)

    $toolName = [string]$Call.name
    $script:GemmaToolCallCancelled = $false
    $script:GemmaToolCallCancelledReason = ''
    try {
        switch ($toolName) {
            'get_current_datetime' {
                $now = [DateTimeOffset]::Now
                return @{
                    iso8601        = $now.ToString('o')
                    local_datetime = $now.ToString('yyyy-MM-dd HH:mm:ss')
                    day_of_week    = $now.DayOfWeek.ToString()
                    utc_offset     = $now.ToString('zzz')
                    timezone_id    = [TimeZoneInfo]::Local.Id
                }
            }
            'run_powershell' {
                $result = Invoke-GemmaPowerShellTool -Command ([string]$Call.args.command) -Elevated ([bool]$Call.args.elevated)
                if ($null -ne $result -and $result -is [System.Collections.IDictionary] -and
                    $result.Contains('cancelled') -and $result['cancelled'] -eq $true) {
                    $result['gemma_user_cancelled'] = $true
                }
                return $result
            }
            'run_cmd' {
                $result = Invoke-GemmaCmdTool -Command ([string]$Call.args.command)
                if ($null -ne $result -and $result -is [System.Collections.IDictionary] -and
                    $result.Contains('cancelled') -and $result['cancelled'] -eq $true) {
                    $result['gemma_user_cancelled'] = $true
                }
                return $result
            }
            'windows_action' {
                return Invoke-GemmaDirectCommand -Name ([string]$Call.args.action) -Argument ([string]$Call.args.argument)
            }
            'quick_web' {
                return Invoke-GemmaQuickWeb -Action ([string]$Call.args.action) -Query ([string]$Call.args.query)
            }
            'get_skill' {
                return Get-GemmaSkill -Name ([string]$Call.args.skill)
            }
            'web_search' {
                if (-not $script:GoogleSearchGrounding) {
                    # Grounding OFF: Google Search is disabled, but the model
                    # still needs a search path. Fall back to Bing scraping.
                    try {
                        return Invoke-GemmaFallbackWebSearch -Query ([string]$Call.args.query)
                    } catch {
                        return @{ error = 'Google Search is disabled (.grounding off) and the fallback search engine also failed: ' + $_.Exception.Message + '. Answer from your own knowledge and say it was not verified live.' }
                    }
                }
                if (-not $script:AgenticWebSearchEnabled) {
                    return @{ error = 'Agentic web search is disabled (MIRA_ENABLE_AGENTIC_WEB_SEARCH).' }
                }
                if (-not (Test-Path -LiteralPath (Get-AntigravityTokenPath))) {
                    # No Google Search backend: use the fallback engine.
                    try {
                        return Invoke-GemmaFallbackWebSearch -Query ([string]$Call.args.query)
                    } catch {
                        return @{ error = 'web_search has no Google Search backend (run .auth login) and the fallback engine also failed: ' + $_.Exception.Message }
                    }
                }
                try {
                    return Invoke-GemmaWebSearch -Query ([string]$Call.args.query)
                } catch {
                    # Google Search failed; try the fallback engine before giving up.
                    try {
                        return Invoke-GemmaFallbackWebSearch -Query ([string]$Call.args.query)
                    } catch {
                        return @{ error = 'Google Search failed and the fallback engine also failed. Do not claim that current information was verified. Error: ' + $_.Exception.Message }
                    }
                }
            }
            default {
                return @{ error = "Unknown tool: $toolName" }
            }
        }
    } catch {
        $message = [string]$_.Exception.Message
        if ([string]::IsNullOrWhiteSpace($message)) { $message = [string]$_ }
        if ($script:GemmaToolCallCancelled) {
            $cancelMessage = [string]$script:GemmaToolCallCancelledReason
            if ([string]::IsNullOrWhiteSpace($cancelMessage)) { $cancelMessage = 'User cancelled the requested Windows action.' }
            return @{ approved=$false; cancelled=$true; gemma_user_cancelled=$true; output=$cancelMessage; tool=$toolName }
        }
        return @{ error = $message; tool = $toolName }
    } finally {
        $script:GemmaToolCallCancelled = $false
        $script:GemmaToolCallCancelledReason = ''
    }
}
