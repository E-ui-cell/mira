#requires -Version 5.1
# GEMMA's original, PowerShell-only CDP bridge to the signed-in AI Studio Speech page.
# AI Studio's own page performs the WAA-protected GenerateContent request.

$script:GemmaAiStudioBrowserProfilePath = Join-Path (Join-Path $HOME '.gemma\aistudio') 'browser-profile'
$script:GemmaAiStudioBrowserPort = 9222
$script:GemmaAiStudioCdpNextId = 0
Import-Module -Name (Join-Path $PSScriptRoot 'AiStudio.psm1') -Prefix Core -Force -ErrorAction Stop

function Get-GemmaAiStudioBrowserExecutable {
    [CmdletBinding()]
    param([ValidateSet('Chrome')][string]$Browser = 'Chrome')
    $name = 'chrome.exe'
    $command = Get-Command $name -ErrorAction SilentlyContinue
    if ($null -ne $command -and $command.Source) {
        if (Test-Path -LiteralPath $command.Source -PathType Leaf) { return [string]$command.Source }
    }
    $candidates = New-Object 'System.Collections.Generic.List[string]'
    if ($env:LOCALAPPDATA) { [void]$candidates.Add((Join-Path $env:LOCALAPPDATA 'Google\Chrome\Application\chrome.exe')) }
    if ($env:ProgramFiles) { [void]$candidates.Add((Join-Path $env:ProgramFiles 'Google\Chrome\Application\chrome.exe')) }
    $pf86 = [Environment]::GetEnvironmentVariable('ProgramFiles(x86)')
    if ($pf86) { [void]$candidates.Add((Join-Path $pf86 'Google\Chrome\Application\chrome.exe')) }
    foreach ($candidate in $candidates) {
        if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
    }
    throw 'Could not find Chrome. Install Google Chrome or add chrome.exe to PATH.'
}

function Get-GemmaAiStudioCdpVersion {
    [CmdletBinding()]
    param([ValidateRange(1024,65535)][int]$Port = $script:GemmaAiStudioBrowserPort)
    $request = [System.Net.HttpWebRequest]::Create(("http://127.0.0.1:{0}/json/version" -f $Port))
    $request.Method = 'GET'
    $request.Proxy = $null
    $request.Timeout = 1500
    $request.ReadWriteTimeout = 1500
    $request.KeepAlive = $false
    $response = $null
    try {
        $response = [System.Net.HttpWebResponse]$request.GetResponse()
        $reader = New-Object System.IO.StreamReader($response.GetResponseStream(),[System.Text.Encoding]::UTF8)
        try { $raw = $reader.ReadToEnd() } finally { $reader.Dispose() }
        $version = ConvertFrom-Json -InputObject $raw -ErrorAction Stop
        if ([string]$version.Browser -notmatch '^Chrome/') {
            throw ("Port {0} is not a Chrome DevTools endpoint." -f $Port)
        }
        if ([Uri]$version.webSocketDebuggerUrl -eq $null -or ([Uri]$version.webSocketDebuggerUrl).Scheme -ne 'ws' -or ([Uri]$version.webSocketDebuggerUrl).Host -notin @('localhost','127.0.0.1')) {
            throw 'DevTools WebSocket is not bound to loopback; refusing to connect.'
        }
        return $version
    } catch [System.Net.WebException] {
        return $null
    } finally {
        if ($null -ne $response) { $response.Close() }
    }
}

function Get-GemmaAiStudioDevToolsOwner {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][ValidateRange(1024,65535)][int]$Port,
        [Parameter(Mandatory = $true)][string]$ProfilePath
    )

    # Do not attach to an arbitrary Chrome debugging session. Confirm the PID
    # listening on this port is using GEMMA's dedicated browser profile.
    $netstatPath = Join-Path $env:SystemRoot 'System32\netstat.exe'
    if (-not (Test-Path -LiteralPath $netstatPath -PathType Leaf)) { return $null }
    $lines = @(& $netstatPath -ano -p tcp 2>$null)
    $pattern = '^\s*TCP\s+\S+:' + [regex]::Escape([string]$Port) + '\s+\S+\s+LISTENING\s+(\d+)\s*$'
    $processIds = @(
        foreach ($line in $lines) {
            $match = [regex]::Match([string]$line,$pattern,[Text.RegularExpressions.RegexOptions]::IgnoreCase)
            if ($match.Success) { [int]$match.Groups[1].Value }
        }
    )
    if ($processIds.Count -eq 0) { return $null }

    $expectedPath = [IO.Path]::GetFullPath($ProfilePath).TrimEnd('\')
    foreach ($processId in ($processIds | Select-Object -Unique)) {
        try {
            $process = Get-WmiObject -Class Win32_Process -Filter ("ProcessId={0}" -f $processId) -ErrorAction Stop
        } catch { continue }
        if ($null -eq $process -or [string]$process.Name -ine 'chrome.exe') { continue }
        $commandLine = [string]$process.CommandLine
        $match = [regex]::Match($commandLine,'(?i)--user-data-dir=(?:"(?<quoted>[^"]+)"|(?<plain>\S+))')
        if (-not $match.Success) { continue }
        $actualPath = if ($match.Groups['quoted'].Success) { $match.Groups['quoted'].Value } else { $match.Groups['plain'].Value }
        try { $actualPath = [IO.Path]::GetFullPath($actualPath).TrimEnd('\') } catch { continue }
        if ([string]::Equals($actualPath,$expectedPath,[StringComparison]::OrdinalIgnoreCase)) {
            return [pscustomobject]@{ ProcessId = [int]$processId; Name = [string]$process.Name; ProfilePath = $actualPath }
        }
    }
    return $null
}

function Start-GemmaAiStudioBrowser {
    [CmdletBinding()]
    param(
        [ValidateSet('Chrome')][string]$Browser = 'Chrome',
        [ValidateRange(1024,65535)][int]$Port = 9222,
        [string]$ProfilePath = $script:GemmaAiStudioBrowserProfilePath,
        [string]$Url = 'https://aistudio.google.com/'
    )
    $existing = Get-GemmaAiStudioCdpVersion -Port $Port
    if ($null -ne $existing) {
        if ([string]$existing.Browser -notmatch '^Chrome/') {
            throw ("Port {0} is occupied by {1}, not Chrome." -f $Port,$existing.Browser)
        }
        $owner = Get-GemmaAiStudioDevToolsOwner -Port $Port -ProfilePath $ProfilePath
        if ($null -eq $owner) {
            throw ("Port {0} belongs to another Chrome profile. Close that debugging browser or choose a free port; GEMMA will not attach to your normal Chrome session." -f $Port)
        }
        return [pscustomobject]@{ Started = $false; Browser = [string]$existing.Browser; Port = $Port; ProfilePath = $ProfilePath; ProcessId = $owner.ProcessId }
    }
    $exe = Get-GemmaAiStudioBrowserExecutable -Browser $Browser
    if (-not (Test-Path -LiteralPath $ProfilePath -PathType Container)) {
        [void](New-Item -ItemType Directory -Path $ProfilePath -Force)
    }
    $browserArgs = @(
        '--remote-debugging-address=127.0.0.1'
        ('--remote-debugging-port=' + $Port)
        ('--user-data-dir="' + $ProfilePath + '"')
        '--no-first-run'
        '--no-default-browser-check'
        $Url
    )
    $proc = Start-Process -FilePath $exe -ArgumentList $browserArgs -PassThru -ErrorAction Stop
    $script:GemmaAiStudioBrowserPort = $Port
    $deadline = [DateTime]::UtcNow.AddSeconds(35)
    do {
        Start-Sleep -Milliseconds 350
        $version = Get-GemmaAiStudioCdpVersion -Port $Port
        if ($null -ne $version) {
            if ([string]$version.Browser -notmatch '^Chrome/') { throw 'The selected DevTools port was taken by a different browser.' }
            return [pscustomobject]@{ Started = $true; Browser = [string]$version.Browser; Port = $Port; ProfilePath = $ProfilePath; ProcessId = $proc.Id }
        }
        if ($proc.HasExited) { throw ("{0} exited before DevTools became ready (code {1})." -f $Browser,$proc.ExitCode) }
    } while ([DateTime]::UtcNow -lt $deadline)
    throw ("{0} did not open its local DevTools port {1}." -f $Browser,$Port)
}

function Get-GemmaAiStudioCdpPageTarget {
    [CmdletBinding()]
    param([ValidateRange(1024,65535)][int]$Port = $script:GemmaAiStudioBrowserPort)
    $request = [System.Net.HttpWebRequest]::Create(("http://127.0.0.1:{0}/json/list" -f $Port))
    $request.Method = 'GET'
    $request.Proxy = $null
    $request.Timeout = 3000
    $response = $null
    try {
        $response = [System.Net.HttpWebResponse]$request.GetResponse()
        $reader = New-Object System.IO.StreamReader($response.GetResponseStream(),[System.Text.Encoding]::UTF8)
        try { $raw = $reader.ReadToEnd() } finally { $reader.Dispose() }
        $targets = @(ConvertFrom-Json -InputObject $raw -ErrorAction Stop)
    } finally {
        if ($null -ne $response) { $response.Close() }
    }
    $pages = @($targets | Where-Object {
        $_.type -eq 'page' -and ([Uri]$_.webSocketDebuggerUrl).Scheme -eq 'ws' -and ([Uri]$_.webSocketDebuggerUrl).Host -in @('localhost','127.0.0.1')
    })
    if ($pages.Count -eq 0) { throw 'No browser page is available through DevTools.' }
    $studio = @($pages | Where-Object { [string]$_.url -match '^https://aistudio\.google\.com/' } | Select-Object -First 1)
    if ($studio.Count -gt 0) { return $studio[0] }
    return $pages[0]
}

function New-GemmaAiStudioCdpConnection {
    param([Parameter(Mandatory = $true)][string]$WebSocketUrl)
    $wsUri = [Uri]$WebSocketUrl
    if ($wsUri.Scheme -ne 'ws' -or $wsUri.Host -notin @('localhost','127.0.0.1')) { throw 'Refusing a non-loopback DevTools WebSocket URL.' }
    $builder = New-Object System.UriBuilder -ArgumentList $wsUri
    $builder.Host = '127.0.0.1'
    $socket = New-Object System.Net.WebSockets.ClientWebSocket
    $cancel = New-Object System.Threading.CancellationTokenSource
    $cancel.CancelAfter(15000)
    try {
        $socket.ConnectAsync($builder.Uri,$cancel.Token).GetAwaiter().GetResult()
    } catch {
        $socket.Dispose()
        throw ("Could not connect to local browser DevTools: " + $_.Exception.Message)
    } finally { $cancel.Dispose() }
    return [pscustomobject]@{ Socket = $socket }
}

function Connect-GemmaAiStudioCdp {
    param([ValidateRange(1024,65535)][int]$Port = $script:GemmaAiStudioBrowserPort)
    $version = Get-GemmaAiStudioCdpVersion -Port $Port
    if ($null -eq $version) { throw ("No browser DevTools endpoint on 127.0.0.1:{0}. Run .aistudio login first." -f $Port) }
    $owner = Get-GemmaAiStudioDevToolsOwner -Port $Port -ProfilePath $script:GemmaAiStudioBrowserProfilePath
    if ($null -eq $owner) { throw 'The DevTools port does not belong to GEMMA''s dedicated Chrome profile; refusing to attach.' }
    $target = Get-GemmaAiStudioCdpPageTarget -Port $Port
    $connection = New-GemmaAiStudioCdpConnection -WebSocketUrl ([string]$target.webSocketDebuggerUrl)
    $connection | Add-Member -NotePropertyName Port -NotePropertyValue $Port
    return $connection
}

function Close-GemmaAiStudioCdp {
    param([psobject]$Connection)
    if ($null -ne $Connection -and $null -ne $Connection.Socket) {
        try { $Connection.Socket.Abort() } catch {}
        try { $Connection.Socket.Dispose() } catch {}
    }
}

function Invoke-GemmaAiStudioCdpCommand {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][psobject]$Connection,
        [Parameter(Mandatory = $true)][string]$Method,
        [hashtable]$Parameters = @{},
        [ValidateRange(1000,300000)][int]$TimeoutMilliseconds = 30000
    )
    if ($Connection.Socket.State -ne [System.Net.WebSockets.WebSocketState]::Open) { throw 'DevTools connection is closed.' }
    $script:GemmaAiStudioCdpNextId++
    $id = [int]$script:GemmaAiStudioCdpNextId
    $json = @{ id = $id; method = $Method; params = $Parameters } | ConvertTo-Json -Depth 40 -Compress
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    $sendTimeout = New-Object System.Threading.CancellationTokenSource
    $sendTimeout.CancelAfter($TimeoutMilliseconds)
    try {
        $segment = [System.ArraySegment[byte]]::new($bytes)
        [void]$Connection.Socket.SendAsync($segment,[System.Net.WebSockets.WebSocketMessageType]::Text,$true,$sendTimeout.Token).GetAwaiter().GetResult()
    } finally { $sendTimeout.Dispose() }

    $deadline = [DateTime]::UtcNow.AddMilliseconds($TimeoutMilliseconds)
    while ([DateTime]::UtcNow -lt $deadline) {
        $stream = New-Object System.IO.MemoryStream
        $readTimeout = New-Object System.Threading.CancellationTokenSource
        $remaining = [int][Math]::Max(500,($deadline - [DateTime]::UtcNow).TotalMilliseconds)
        $readTimeout.CancelAfter($remaining)
        try {
            do {
                $buffer = New-Object byte[] 65536
                $segment = [System.ArraySegment[byte]]::new($buffer)
                $part = $Connection.Socket.ReceiveAsync($segment,$readTimeout.Token).GetAwaiter().GetResult()
                if ($part.MessageType -eq [System.Net.WebSockets.WebSocketMessageType]::Close) { throw 'Browser closed DevTools connection.' }
                if ($part.Count -gt 0) { $stream.Write($buffer,0,$part.Count) }
            } while (-not $part.EndOfMessage)
            $messageText = [System.Text.Encoding]::UTF8.GetString($stream.ToArray())
        } catch {
            throw ("DevTools {0} receive failed: {1}" -f $Method,$_.Exception.Message)
        } finally {
            $readTimeout.Dispose()
            $stream.Dispose()
        }
        $message = ConvertFrom-Json -InputObject $messageText -ErrorAction Stop
        if ($null -ne $message.id -and [int]$message.id -eq $id) {
            if ($null -ne $message.error) { throw ("DevTools {0}: {1}" -f $Method,[string]$message.error.message) }
            return $message.result
        }
    }
    throw ("Timed out waiting for DevTools {0}." -f $Method)
}

function Invoke-GemmaAiStudioPageExpression {
    param(
        [Parameter(Mandatory = $true)][psobject]$Connection,
        [Parameter(Mandatory = $true)][string]$Expression,
        [ValidateRange(1000,300000)][int]$TimeoutMilliseconds = 30000
    )
    $r = Invoke-GemmaAiStudioCdpCommand -Connection $Connection -Method 'Runtime.evaluate' -Parameters @{
        expression = $Expression; returnByValue = $true; awaitPromise = $true; userGesture = $true
    } -TimeoutMilliseconds $TimeoutMilliseconds
    if ($null -ne $r.exceptionDetails) {
        $message = [string]$r.exceptionDetails.text
        if ($r.exceptionDetails.exception.description) { $message = [string]$r.exceptionDetails.exception.description }
        throw ("AI Studio page script failed: " + $message)
    }
    if ($null -eq $r.result) { return $null }
    return $r.result.value
}

function ConvertTo-GemmaAiStudioJavaScriptString {
    param([AllowEmptyString()][string]$Value)
    return (ConvertTo-Json -InputObject $Value -Compress)
}

function Send-GemmaAiStudioPageText {
    param(
        [Parameter(Mandatory = $true)][psobject]$Connection,
        [Parameter(Mandatory = $true)][string]$Selector,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text
    )
    $selectorJson = ConvertTo-GemmaAiStudioJavaScriptString -Value $Selector
    $focused = Invoke-GemmaAiStudioPageExpression -Connection $Connection -Expression ("(() => {{ const e=document.querySelector({0}); if(!e) return false; e.focus(); return true; }})()" -f $selectorJson)
    if (-not $focused) { throw ("AI Studio input control not found: " + $Selector) }
    [void](Invoke-GemmaAiStudioCdpCommand -Connection $Connection -Method 'Input.insertText' -Parameters @{ text = $Text })
}

function Send-GemmaAiStudioEscapeKey {
    param([Parameter(Mandatory = $true)][psobject]$Connection)
    [void](Invoke-GemmaAiStudioCdpCommand -Connection $Connection -Method 'Input.dispatchKeyEvent' -Parameters @{ type='keyDown'; key='Escape'; code='Escape'; windowsVirtualKeyCode=27 })
    [void](Invoke-GemmaAiStudioCdpCommand -Connection $Connection -Method 'Input.dispatchKeyEvent' -Parameters @{ type='keyUp'; key='Escape'; code='Escape'; windowsVirtualKeyCode=27 })
}

function Get-GemmaAiStudioBrowserCookies {
    param([Parameter(Mandatory = $true)][psobject]$Connection)
    $r = Invoke-GemmaAiStudioCdpCommand -Connection $Connection -Method 'Network.getCookies' -Parameters @{
        urls = @('https://aistudio.google.com/','https://alkalimakersuite-pa.clients6.google.com/')
    }
    $now = [int64](([DateTime]::UtcNow - [DateTime]::SpecifyKind([DateTime]'1970-01-01',[DateTimeKind]::Utc)).TotalSeconds)
    $picked = @{}
    foreach ($c in @($r.cookies)) {
        $domain = ([string]$c.domain).TrimStart('.').ToLowerInvariant()
        if ($domain -ne 'google.com' -and -not $domain.EndsWith('.google.com')) { continue }
        if ([string]::IsNullOrWhiteSpace([string]$c.name) -or $null -eq $c.value) { continue }
        if ($c.PSObject.Properties['expires'] -and [double]$c.expires -gt 0 -and [double]$c.expires -lt $now) { continue }
        $name = [string]$c.name
        $rank = if ($c.path) { ([string]$c.path).Length } else { 0 }
        if (-not $picked.ContainsKey($name) -or $rank -ge [int]$picked[$name].Rank) {
            $picked[$name] = [pscustomobject]@{ Value=[string]$c.value; Rank=$rank }
        }
    }
    $cookies = @{}
    foreach ($name in $picked.Keys) { $cookies[$name] = [string]$picked[$name].Value }
    if (-not $cookies.ContainsKey('SAPISID') -or -not $cookies['SAPISID']) {
        throw 'Google sign-in is not complete in the AI Studio browser profile (SAPISID cookie missing).'
    }
    return $cookies
}

function Save-GemmaAiStudioBrowserSession {
    param([Parameter(Mandatory = $true)][hashtable]$Cookies,[ValidateRange(0,9)][int]$AuthUser = 0)
    $pairs = New-Object 'System.Collections.Generic.List[string]'
    foreach ($name in ($Cookies.Keys | Sort-Object)) { [void]$pairs.Add(([string]$name + '=' + [string]$Cookies[$name])) }
    $header = [string]::Join('; ',$pairs.ToArray())
    $secure = ConvertTo-SecureString -String $header -AsPlainText -Force
    try { $saved = Set-CoreGemmaAiStudioSession -CookieHeader $secure -AuthUser $AuthUser }
    finally {
        $header = $null
        if ($null -ne $secure) { $secure.Dispose() }
    }
    return $saved
}

function Connect-GemmaAiStudio {
    [CmdletBinding()]
    param(
        [ValidateSet('Chrome')][string]$Browser = 'Chrome',
        [ValidateRange(1024,65535)][int]$Port = 9222,
        [ValidateRange(0,9)][int]$AuthUser = 0
    )
    $started = Start-GemmaAiStudioBrowser -Browser $Browser -Port $Port -Url 'https://aistudio.google.com/'
    $connection = Connect-GemmaAiStudioCdp -Port $Port
    try {
        [void](Invoke-GemmaAiStudioCdpCommand -Connection $connection -Method 'Page.enable')
        [void](Invoke-GemmaAiStudioCdpCommand -Connection $connection -Method 'Network.enable')
        [void](Invoke-GemmaAiStudioCdpCommand -Connection $connection -Method 'Page.navigate' -Parameters @{url='https://aistudio.google.com/'})
        Start-Sleep -Milliseconds 1000
        try { $cookies = Get-GemmaAiStudioBrowserCookies -Connection $connection }
        catch {
            Write-Host 'Sign in to Google in the dedicated browser window. Complete any MFA prompts.' -ForegroundColor Yellow
            Write-Host 'The profile is separate from your normal Chrome profile.' -ForegroundColor DarkGray
            [void](Read-Host 'Press Enter after AI Studio has opened signed in')
            $cookies = Get-GemmaAiStudioBrowserCookies -Connection $connection
        }
        $saved = Save-GemmaAiStudioBrowserSession -Cookies $cookies -AuthUser $AuthUser
        return [pscustomobject]@{
            Connected=$true; Browser=$Browser; Port=$Port; AuthUser=$AuthUser
            CookieCount=[int]$saved.CookieCount; SessionPath=[string]$saved.Path
            ProfilePath=[string]$started.ProfilePath; BrowserStarted=[bool]$started.Started
        }
    } finally { Close-GemmaAiStudioCdp -Connection $connection }
}

function Get-GemmaAiStudioBrowserStatus {
    [CmdletBinding()]
    param([ValidateRange(1024,65535)][int]$Port = $script:GemmaAiStudioBrowserPort)
    $saved = $false
    $authUser = $null
    $sessionPath = Join-Path (Join-Path $HOME '.gemma\aistudio') 'session.dpapi'
    try {
        $meta = Get-CoreGemmaAiStudioSession
        $saved = [bool]$meta.HasSapisid
        $authUser = [int]$meta.AuthUser
    } catch {}
    $version = Get-GemmaAiStudioCdpVersion -Port $Port
    $owner = $null
    if ($null -ne $version) {
        $owner = Get-GemmaAiStudioDevToolsOwner -Port $Port -ProfilePath $script:GemmaAiStudioBrowserProfilePath
    }
    return [pscustomobject]@{
        SignedInSessionSaved=$saved; AuthUser=$authUser; SessionPath=$sessionPath
        BrowserProfileExists=(Test-Path -LiteralPath $script:GemmaAiStudioBrowserProfilePath -PathType Container)
        BrowserProfilePath=$script:GemmaAiStudioBrowserProfilePath
        BrowserConnected=($null -ne $owner); Browser=if($version){[string]$version.Browser}else{$null}
        BrowserProcessId=if($owner){[int]$owner.ProcessId}else{$null}; Port=$Port
    }
}

function Remove-GemmaAiStudioBrowserSession {
    [CmdletBinding()]
    param([ValidateRange(1024,65535)][int]$Port = $script:GemmaAiStudioBrowserPort)

    # Clear cookies from the persistent browser profile even when its window
    # was closed before logout. The profile is dedicated to GEMMA.
    [void](Start-GemmaAiStudioBrowser -Browser Chrome -Port $Port -Url 'about:blank')
    $c = Connect-GemmaAiStudioCdp -Port $Port
    $cleared = $false
    try {
        [void](Invoke-GemmaAiStudioCdpCommand -Connection $c -Method 'Network.enable')
        [void](Invoke-GemmaAiStudioCdpCommand -Connection $c -Method 'Network.clearBrowserCookies')
        $cleared = $true
    } finally { Close-GemmaAiStudioCdp -Connection $c }

    $removed = [bool](Remove-CoreGemmaAiStudioSession)
    return [pscustomobject]@{SessionFileRemoved=$removed; BrowserCookiesCleared=$cleared; ProfilePreserved=$true}
}

function New-GemmaAiStudioSpeechPageUrl {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$Model,[ValidateRange(0,9)][int]$AuthUser = 0)
    if ($Model -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$') { throw 'Invalid AI Studio speech model identifier.' }
    return ('https://aistudio.google.com/u/{0}/generate-speech?model={1}' -f $AuthUser,[Uri]::EscapeDataString($Model))
}

function Test-GemmaAiStudioWaveBytes {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][byte[]]$Bytes)
    return ($Bytes.Length -ge 44 -and
        [System.Text.Encoding]::ASCII.GetString($Bytes,0,4) -eq 'RIFF' -and
        [System.Text.Encoding]::ASCII.GetString($Bytes,8,4) -eq 'WAVE')
}

function Set-GemmaAiStudioSpeechVoice {
    param([psobject]$Connection,[string]$Voice)
    $opened = Invoke-GemmaAiStudioPageExpression -Connection $Connection -Expression "(() => { const b=document.querySelector('button.voice-chip'); if(!b) return false; b.click(); return true; })()"
    if (-not $opened) { throw 'AI Studio Speech did not expose its voice selector.' }
    $ready = $false
    for ($i=0; $i -lt 30; $i++) {
        $ready = Invoke-GemmaAiStudioPageExpression -Connection $Connection -Expression "Boolean(document.querySelector('input[type=search]'))"
        if ($ready) { break }; Start-Sleep -Milliseconds 150
    }
    if (-not $ready) { throw 'AI Studio voice panel did not open.' }
    Send-GemmaAiStudioPageText -Connection $Connection -Selector 'input[type=search]' -Text $Voice
    $voiceJson = ConvertTo-GemmaAiStudioJavaScriptString -Value $Voice
    $selected = $false
    for ($i=0; $i -lt 40; $i++) {
        $expr = "(() => {{ const v={0}; const a=Array.from(document.querySelectorAll('button.voice-card-content')); const b=a.find(x => (x.querySelector('.voice-name') ? x.querySelector('.voice-name').textContent.trim() : '') === v || (x.getAttribute('aria-label') || '').split(' (')[0] === v); if(!b) return false; b.click(); return true; }})()" -f $voiceJson
        $selected = Invoke-GemmaAiStudioPageExpression -Connection $Connection -Expression $expr
        if ($selected) { break }; Start-Sleep -Milliseconds 150
    }
    if (-not $selected) { throw ("AI Studio voice catalogue does not contain '" + $Voice + "'.") }
    Send-GemmaAiStudioEscapeKey -Connection $Connection
}

function Set-GemmaAiStudioSpeechStyle {
    param([psobject]$Connection,[string]$Style)
    if ([string]::IsNullOrWhiteSpace($Style)) { return }
    $blockStyle = Invoke-GemmaAiStudioPageExpression -Connection $Connection -Expression "Boolean(document.querySelector('.speech-block-card .voice-style-dropdown button'))"
    if ($blockStyle) {
        [void](Invoke-GemmaAiStudioPageExpression -Connection $Connection -Expression "(() => { const b=document.querySelector('.speech-block-card .voice-style-dropdown button'); if(!b) return false; b.click(); return true; })()")
        $customReady = $false
        for ($i=0; $i -lt 20; $i++) {
            $customReady = Invoke-GemmaAiStudioPageExpression -Connection $Connection -Expression "Boolean(document.querySelector('textarea.custom-style-textarea'))"
            if ($customReady) { break }; Start-Sleep -Milliseconds 100
        }
        if (-not $customReady) { throw 'AI Studio style menu did not expose its custom direction field.' }
        Send-GemmaAiStudioPageText -Connection $Connection -Selector 'textarea.custom-style-textarea' -Text $Style
        Send-GemmaAiStudioEscapeKey -Connection $Connection
        return
    }

    # Classic speech models keep voice direction in the speaker settings panel.
    $opened = Invoke-GemmaAiStudioPageExpression -Connection $Connection -Expression "(() => { const b=document.querySelector('button.voice-chip'); if(!b) return false; b.click(); return true; })()"
    if (-not $opened) { throw 'AI Studio did not expose speaker settings for the voice direction.' }
    $personaReady = $false
    for ($i=0; $i -lt 20; $i++) {
        $personaReady = Invoke-GemmaAiStudioPageExpression -Connection $Connection -Expression "Boolean(document.querySelector('textarea.persona-textarea'))"
        if ($personaReady) { break }; Start-Sleep -Milliseconds 100
    }
    if (-not $personaReady) { throw 'AI Studio speaker settings did not expose the voice direction field.' }
    Send-GemmaAiStudioPageText -Connection $Connection -Selector 'textarea.persona-textarea' -Text $Style
    Send-GemmaAiStudioEscapeKey -Connection $Connection
}

function Invoke-GemmaAiStudioSpeechPage {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Transcript,
        [Parameter(Mandatory = $true)][string]$Model,
        [Parameter(Mandatory = $true)][string]$Voice,
        [string]$Style = '',
        [ValidateRange(30,600)][int]$TimeoutSeconds = 180,
        [ValidateRange(1024,65535)][int]$Port = 9222,
        [ValidateRange(0,9)][int]$AuthUser = 0,
        [ValidateSet('Chrome')][string]$Browser = 'Chrome'
    )
    if ([string]::IsNullOrWhiteSpace($Transcript)) { throw 'TTS transcript is empty.' }
    [void](Start-GemmaAiStudioBrowser -Browser $Browser -Port $Port -Url 'https://aistudio.google.com/')
    $connection = Connect-GemmaAiStudioCdp -Port $Port
    try {
        [void](Invoke-GemmaAiStudioCdpCommand -Connection $connection -Method 'Page.enable')
        [void](Invoke-GemmaAiStudioCdpCommand -Connection $connection -Method 'Runtime.enable')
        [void](Invoke-GemmaAiStudioCdpCommand -Connection $connection -Method 'Network.enable')
        $cookies = Get-GemmaAiStudioBrowserCookies -Connection $connection
        [void](Save-GemmaAiStudioBrowserSession -Cookies $cookies -AuthUser $AuthUser)

        $url = New-GemmaAiStudioSpeechPageUrl -Model $Model -AuthUser $AuthUser
        [void](Invoke-GemmaAiStudioCdpCommand -Connection $connection -Method 'Page.navigate' -Parameters @{url=$url})
        $deadline = [DateTime]::UtcNow.AddSeconds(45)
        $ready = $false
        do {
            $ready = Invoke-GemmaAiStudioPageExpression -Connection $connection -Expression "Boolean(document.querySelector('button.action-card') || document.querySelector('div.speech-block-card textarea.textarea'))"
            if ($ready) { break }; Start-Sleep -Milliseconds 350
        } while ([DateTime]::UtcNow -lt $deadline)
        if (-not $ready) {
            $currentUrl = Invoke-GemmaAiStudioPageExpression -Connection $connection -Expression 'location.href'
            throw ("AI Studio Speech page did not load. Current URL: " + [string]$currentUrl + ". Run .aistudio login if Google sign-in is required.")
        }

        $hasComposer = Invoke-GemmaAiStudioPageExpression -Connection $connection -Expression "Boolean(document.querySelector('div.speech-block-card textarea.textarea'))"
        if ($hasComposer) {
            # The Speech page retains its state when changing routes. Reset it
            # first so old audio, text blocks or multi-speaker turns cannot leak
            # into this request.
            $reset = Invoke-GemmaAiStudioPageExpression -Connection $connection -Expression "(() => { const b=document.querySelector('button.ms-button-borderless.ms-button-icon[aria-disabled=""false""]'); if(!b) return false; b.click(); return true; })()"
            if (-not $reset) { throw 'Could not reset the existing AI Studio Speech conversation.' }

            $zeroReady = $false
            $zeroDeadline = [DateTime]::UtcNow.AddSeconds(12)
            do {
                $zeroReady = Invoke-GemmaAiStudioPageExpression -Connection $connection -Expression "Boolean(document.querySelector('button.action-card') && !document.querySelector('div.speech-block-card textarea.textarea'))"
                if ($zeroReady) { break }; Start-Sleep -Milliseconds 150
            } while ([DateTime]::UtcNow -lt $zeroDeadline)
            if (-not $zeroReady) { throw 'AI Studio did not return to the new Speech dialog screen after reset.' }
        }

        # On the zero-state page the first action card is "Create dialog".
        # It calls the page's newDialog() action and creates one empty speech block.
        $created = Invoke-GemmaAiStudioPageExpression -Connection $connection -Expression "(() => { const b=document.querySelector('button.action-card'); if(!b) return false; b.click(); return true; })()"
        if (-not $created) { throw 'AI Studio Speech page did not expose the Create dialog action.' }

        $textBox = $false
        for ($i=0; $i -lt 50; $i++) {
            $textBox = Invoke-GemmaAiStudioPageExpression -Connection $connection -Expression "Boolean(document.querySelector('div.speech-block-card textarea.textarea'))"
            if ($textBox) { break }; Start-Sleep -Milliseconds 150
        }
        if (-not $textBox) { throw 'AI Studio did not create a speech text block.' }

        Set-GemmaAiStudioSpeechVoice -Connection $connection -Voice $Voice
        Set-GemmaAiStudioSpeechStyle -Connection $connection -Style $Style
        Send-GemmaAiStudioPageText -Connection $connection -Selector 'div.speech-block-card textarea.textarea' -Text $Transcript
        $textJson = ConvertTo-GemmaAiStudioJavaScriptString -Value $Transcript
        $matches = Invoke-GemmaAiStudioPageExpression -Connection $connection -Expression ("(() => {{ const e=document.querySelector('div.speech-block-card textarea.textarea'); return Boolean(e && e.value === {0}); }})()" -f $textJson)
        if (-not $matches) { throw 'AI Studio speech textbox did not retain the transcript.' }

        $buttonReady = $false
        $buttonDeadline = [DateTime]::UtcNow.AddSeconds(15)
        do {
            $buttonReady = Invoke-GemmaAiStudioPageExpression -Connection $connection -Expression "(() => { const b=document.querySelector('button.run-button'); return Boolean(b && b.getAttribute('aria-disabled') !== 'true' && !b.querySelector('.spin')); })()"
            if ($buttonReady) { break }; Start-Sleep -Milliseconds 200
        } while ([DateTime]::UtcNow -lt $buttonDeadline)
        if (-not $buttonReady) { throw 'AI Studio Run button did not become enabled.' }

        $rectJson = Invoke-GemmaAiStudioPageExpression -Connection $connection -Expression "(() => { const b=document.querySelector('button.run-button'); if(!b) return ''; b.scrollIntoView({block:'center'}); const r=b.getBoundingClientRect(); return JSON.stringify({x:r.left+r.width/2,y:r.top+r.height/2}); })()"
        if (-not $rectJson) { throw 'AI Studio Run button has no visible hit area.' }
        $rect = ConvertFrom-Json -InputObject ([string]$rectJson) -ErrorAction Stop
        $x = [double]$rect.x; $y = [double]$rect.y
        [void](Invoke-GemmaAiStudioCdpCommand -Connection $connection -Method 'Input.dispatchMouseEvent' -Parameters @{type='mouseMoved';x=$x;y=$y})
        [void](Invoke-GemmaAiStudioCdpCommand -Connection $connection -Method 'Input.dispatchMouseEvent' -Parameters @{type='mousePressed';x=$x;y=$y;button='left';clickCount=1})
        [void](Invoke-GemmaAiStudioCdpCommand -Connection $connection -Method 'Input.dispatchMouseEvent' -Parameters @{type='mouseReleased';x=$x;y=$y;button='left';clickCount=1})

        Write-Host ("[TTS] AI Studio is generating speech ({0}, {1})..." -f $Model,$Voice) -ForegroundColor DarkGray
        $audioReady = $false
        $audioDeadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
        do {
            $audioReady = Invoke-GemmaAiStudioPageExpression -Connection $connection -Expression "Boolean(document.querySelector('audio[src^=""blob:""]'))"
            if ($audioReady) { break }; Start-Sleep -Milliseconds 500
        } while ([DateTime]::UtcNow -lt $audioDeadline)
        if (-not $audioReady) {
            $diag = Invoke-GemmaAiStudioPageExpression -Connection $connection -Expression "(() => { const b=document.querySelector('button.run-button'); const e=document.querySelector('[role=alert]'); return JSON.stringify({button:b?b.getAttribute('aria-label'):'missing',error:e?e.innerText:'',tail:(document.body.innerText||'').slice(-800)}); })()"
            throw ("AI Studio did not return audio before timeout. Page state: " + [string]$diag)
        }

        $audioJson = Invoke-GemmaAiStudioPageExpression -Connection $connection -TimeoutMilliseconds 120000 -Expression "(async () => { const a=document.querySelector('audio[src^=""blob:""]'); if(!a) throw new Error('audio blob missing'); const r=await fetch(a.src); if(!r.ok) throw new Error('audio blob read failed: '+r.status); const b=await r.blob(); const u=new Uint8Array(await b.arrayBuffer()); let s=''; for(let i=0;i<u.length;i+=32768){s+=String.fromCharCode.apply(null,u.subarray(i,i+32768));} return JSON.stringify({mime:b.type||a.type||'',base64:btoa(s)}); })()"
        $audio = ConvertFrom-Json -InputObject ([string]$audioJson) -ErrorAction Stop
        if ([string]::IsNullOrWhiteSpace([string]$audio.base64)) { throw 'AI Studio returned an empty audio Blob.' }
        $bytes = [Convert]::FromBase64String([string]$audio.base64)
        if (-not (Test-GemmaAiStudioWaveBytes -Bytes $bytes)) {
            throw ("AI Studio audio Blob was not WAV (MIME {0}, {1} bytes)." -f [string]$audio.mime,$bytes.Length)
        }
        return [pscustomobject]@{
            Bytes=[byte[]]$bytes; MimeType=[string]$audio.mime; Size=[int]$bytes.Length
            Model=$Model; Voice=$Voice; Source='AI Studio Speech page / protected GenerateContent'
        }
    } finally { Close-GemmaAiStudioCdp -Connection $connection }
}

function Invoke-GemmaAiStudioCommand {
    [CmdletBinding()]
    param([string]$Argument = '')

    $parts = @($Argument.Trim() -split '\s+')
    $action = if ($parts.Count -gt 0 -and $parts[0]) { [string]$parts[0].ToLowerInvariant() } else { 'status' }
    switch ($action) {
        'login' {
            $authUser = 0
            if ($parts.Count -gt 1) {
                if ($parts[1] -match '^\d+
        'status' {
            $status = Get-GemmaAiStudioBrowserStatus
            Write-Host ("[AI Studio session saved: {0}]" -f $status.SignedInSessionSaved) -ForegroundColor Cyan
            Write-Host ("[Chrome profile exists: {0}]" -f $status.BrowserProfileExists) -ForegroundColor DarkGray
            Write-Host ("[Chrome DevTools connected: {0} | port {1}]" -f $status.BrowserConnected,$status.Port) -ForegroundColor DarkGray
        }
        'logout' {
            try {
                $result = Remove-GemmaAiStudioBrowserSession
                Write-Host ("[AI Studio logout] DPAPI session removed: {0}; Chrome cookies cleared: {1}. Profile retained." -f $result.SessionFileRemoved,$result.BrowserCookiesCleared) -ForegroundColor Yellow
            } catch {
                Write-Host ("[AI Studio logout failed] " + $_.Exception.Message) -ForegroundColor Red
            }
        }
        default {
            Write-Host 'Usage: .aistudio login [auth-user-index] | .aistudio status | .aistudio logout' -ForegroundColor Yellow
        }
    }
}

Export-ModuleMember -Function @(
    'Get-GemmaAiStudioBrowserExecutable',
    'Get-GemmaAiStudioDevToolsOwner',
    'Start-GemmaAiStudioBrowser',
    'Get-GemmaAiStudioCdpVersion',
    'Connect-GemmaAiStudio',
    'Get-GemmaAiStudioBrowserStatus',
    'Remove-GemmaAiStudioBrowserSession',
    'New-GemmaAiStudioSpeechPageUrl',
    'Test-GemmaAiStudioWaveBytes',
    'Invoke-GemmaAiStudioSpeechPage',
    'Invoke-GemmaAiStudioCommand'
)
 -and [int]$parts[1] -le 9) {
                    $authUser = [int]$parts[1]
                } elseif ($parts[1] -notmatch '^(?i:chrome)
        'status' {
            $status = Get-GemmaAiStudioBrowserStatus
            Write-Host ("[AI Studio session saved: {0}]" -f $status.SignedInSessionSaved) -ForegroundColor Cyan
            Write-Host ("[Chrome profile exists: {0}]" -f $status.BrowserProfileExists) -ForegroundColor DarkGray
            Write-Host ("[Chrome DevTools connected: {0} | port {1}]" -f $status.BrowserConnected,$status.Port) -ForegroundColor DarkGray
        }
        'logout' {
            try {
                $result = Remove-GemmaAiStudioBrowserSession
                Write-Host ("[AI Studio logout] DPAPI session removed: {0}; Chrome cookies cleared: {1}. Profile retained." -f $result.SessionFileRemoved,$result.BrowserCookiesCleared) -ForegroundColor Yellow
            } catch {
                Write-Host ("[AI Studio logout failed] " + $_.Exception.Message) -ForegroundColor Red
            }
        }
        default {
            Write-Host 'Usage: .aistudio login | .aistudio status | .aistudio logout' -ForegroundColor Yellow
        }
    }
}

Export-ModuleMember -Function @(
    'Get-GemmaAiStudioBrowserExecutable',
    'Get-GemmaAiStudioDevToolsOwner',
    'Start-GemmaAiStudioBrowser',
    'Get-GemmaAiStudioCdpVersion',
    'Connect-GemmaAiStudio',
    'Get-GemmaAiStudioBrowserStatus',
    'Remove-GemmaAiStudioBrowserSession',
    'New-GemmaAiStudioSpeechPageUrl',
    'Test-GemmaAiStudioWaveBytes',
    'Invoke-GemmaAiStudioSpeechPage',
    'Invoke-GemmaAiStudioCommand'
)
) {
                    Write-Host 'Usage: .aistudio login [auth-user-index]' -ForegroundColor Yellow
                    break
                }
            }
            try {
                $result = Connect-GemmaAiStudio -Browser 'Chrome' -AuthUser $authUser
                Write-Host ("[AI Studio] Session saved ({0} cookies), account index {1}." -f $result.CookieCount,$result.AuthUser) -ForegroundColor Green
                Write-Host ("[AI Studio] Dedicated Chrome profile: {0}" -f $result.ProfilePath) -ForegroundColor DarkGray
            } catch {
                Write-Host ("[AI Studio login failed] " + $_.Exception.Message) -ForegroundColor Red
            }
        }
        'status' {
            $status = Get-GemmaAiStudioBrowserStatus
            Write-Host ("[AI Studio session saved: {0}]" -f $status.SignedInSessionSaved) -ForegroundColor Cyan
            Write-Host ("[Chrome profile exists: {0}]" -f $status.BrowserProfileExists) -ForegroundColor DarkGray
            Write-Host ("[Chrome DevTools connected: {0} | port {1}]" -f $status.BrowserConnected,$status.Port) -ForegroundColor DarkGray
        }
        'logout' {
            try {
                $result = Remove-GemmaAiStudioBrowserSession
                Write-Host ("[AI Studio logout] DPAPI session removed: {0}; Chrome cookies cleared: {1}. Profile retained." -f $result.SessionFileRemoved,$result.BrowserCookiesCleared) -ForegroundColor Yellow
            } catch {
                Write-Host ("[AI Studio logout failed] " + $_.Exception.Message) -ForegroundColor Red
            }
        }
        default {
            Write-Host 'Usage: .aistudio login | .aistudio status | .aistudio logout' -ForegroundColor Yellow
        }
    }
}

Export-ModuleMember -Function @(
    'Get-GemmaAiStudioBrowserExecutable',
    'Get-GemmaAiStudioDevToolsOwner',
    'Start-GemmaAiStudioBrowser',
    'Get-GemmaAiStudioCdpVersion',
    'Connect-GemmaAiStudio',
    'Get-GemmaAiStudioBrowserStatus',
    'Remove-GemmaAiStudioBrowserSession',
    'New-GemmaAiStudioSpeechPageUrl',
    'Test-GemmaAiStudioWaveBytes',
    'Invoke-GemmaAiStudioSpeechPage',
    'Invoke-GemmaAiStudioCommand'
)
