#requires -Version 5.1
# GEMMA AI Studio web-session protocol module.
# First layer: authenticated, non-generation MakerSuite RPCs.
# GenerateContent is separate because it requires fresh, content-bound WAA proof.

$script:GemmaAiStudioOrigin = 'https://aistudio.google.com'
$script:GemmaAiStudioRpcBase = 'https://alkalimakersuite-pa.clients6.google.com/$rpc/google.internal.alkali.applications.makersuite.v1.MakerSuiteService/'
$script:GemmaAiStudioSessionPath = Join-Path (Join-Path $HOME '.gemma\aistudio') 'session.dpapi'
$script:GemmaAiStudioSession = $null
$script:GemmaAiStudioCategoryCodes = @{
    3 = 'gemma'; 10 = 'featured'; 13 = 'audio'; 14 = 'video'
    15 = 'images'; 16 = 'music'; 17 = 'gemini'; 18 = 'live'; 19 = 'agents'
}

function ConvertFrom-GemmaAiStudioJson {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyString()]
        [string]$Text
    )

    $body = $Text.Trim()
    if ($body.StartsWith(")]}'")) { $body = $body.Substring(4).Trim() }
    if ([string]::IsNullOrWhiteSpace($body)) { return $null }

    # JSPB permits elided array slots such as [,"x"] and [1,,3].
    # Normalize commas outside strings. A final comma is not an extra slot.
    $builder = New-Object System.Text.StringBuilder
    $inString = $false
    $escaped = $false
    $previous = ''
    $lastComma = -1

    for ($i = 0; $i -lt $body.Length; $i++) {
        $ch = $body[$i]
        if ($inString) {
            [void]$builder.Append($ch)
            if ($escaped) { $escaped = $false }
            elseif ($ch -eq '\') { $escaped = $true }
            elseif ($ch -eq '"') { $inString = $false; $previous = '"' }
            continue
        }
        if ($ch -eq '"') {
            $inString = $true
            [void]$builder.Append($ch)
            continue
        }
        if ($ch -eq ',') {
            if ($previous -eq '[' -or $previous -eq ',') { [void]$builder.Append('null') }
            $lastComma = $builder.Length
            [void]$builder.Append(',')
            $previous = ','
            continue
        }
        if ($ch -eq ']') {
            if ($previous -eq ',' -and $lastComma -ge 0) { [void]$builder.Remove($lastComma, 1) }
            [void]$builder.Append($ch)
            $previous = ']'
            continue
        }
        [void]$builder.Append($ch)
        if (-not [char]::IsWhiteSpace($ch)) { $previous = [string]$ch }
    }

    try {
        return ConvertFrom-Json -InputObject $builder.ToString() -ErrorAction Stop
    } catch {
        throw ('AI Studio returned invalid JSON+protobuf data: ' + $_.Exception.Message)
    }
}

function ConvertTo-GemmaAiStudioCookieMap {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$CookieHeader)

    if ($CookieHeader -match '[\r\n]') { throw 'Cookie header contains a line break.' }

    $cookies = @{}
    foreach ($entry in ($CookieHeader -split ';')) {
        $part = $entry.Trim()
        if (-not $part) { continue }
        $equals = $part.IndexOf('=')
        if ($equals -le 0) { continue }
        $name = $part.Substring(0, $equals).Trim()
        $value = $part.Substring($equals + 1).Trim()
        if ($name -match '^[A-Za-z0-9_\-$]+$') { $cookies[$name] = $value }
    }
    if (-not $cookies.ContainsKey('SAPISID') -or
        [string]::IsNullOrWhiteSpace([string]$cookies['SAPISID'])) {
        throw 'The supplied browser cookies do not contain SAPISID.'
    }
    return $cookies
}

function New-GemmaAiStudioSession {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$CookieHeader,
        [string]$WebAppKey,
        [ValidateRange(0, 9)][int]$AuthUser = 0,
        [string]$AcceptLanguage = 'en-US,en;q=0.9'
    )

    $cookies = ConvertTo-GemmaAiStudioCookieMap -CookieHeader $CookieHeader
    return [pscustomobject]@{
        Cookies = $cookies
        WebAppKey = $WebAppKey
        AuthUser = $AuthUser
        AcceptLanguage = $AcceptLanguage
        SavePath = $null
    }
}

function New-GemmaAiStudioCookieContainer {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][psobject]$Session)

    # Reuse Google's parent-domain cookie scope for the MakerSuite host.
    # CookieContainer handles the Cookie header on .NET Framework.
    $container = New-Object System.Net.CookieContainer
    foreach ($name in $Session.Cookies.Keys) {
        $cookieName = [string]$name
        if ($cookieName -notmatch '^[A-Za-z0-9_\-$]+$') { continue }

        $cookie = New-Object System.Net.Cookie
        $cookie.Name = $cookieName
        $cookie.Value = [string]$Session.Cookies[$name]
        $cookie.Domain = '.google.com'
        $cookie.Path = '/'
        $cookie.Secure = $true
        $cookie.HttpOnly = $true
        $container.Add($cookie)
    }
    return $container
}

function Get-GemmaAiStudioCookieHeader {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][psobject]$Session)

    $pairs = New-Object 'System.Collections.Generic.List[string]'
    foreach ($name in ($Session.Cookies.Keys | Sort-Object)) {
        [void]$pairs.Add(([string]$name + '=' + [string]$Session.Cookies[$name]))
    }
    return [string]::Join('; ', $pairs.ToArray())
}

function Get-GemmaAiStudioAuthorizationHeader {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][psobject]$Session,
        [int64]$Timestamp = 0
    )

    if ($Timestamp -le 0) {
        $Timestamp = [int64][Math]::Floor(([DateTime]::UtcNow.Ticks - [long]621355968000000000) / 10000000)
    }

    $cookieLabels = @(
        @{ Name = 'SAPISID'; Label = 'SAPISIDHASH' }
        @{ Name = '__Secure-1PAPISID'; Label = 'SAPISID1PHASH' }
        @{ Name = '__Secure-3PAPISID'; Label = 'SAPISID3PHASH' }
    )
    $tokens = New-Object 'System.Collections.Generic.List[string]'
    foreach ($entry in $cookieLabels) {
        $name = [string]$entry.Name
        if (-not $Session.Cookies.ContainsKey($name)) { continue }
        $source = [string]$Timestamp + ' ' + [string]$Session.Cookies[$name] + ' ' + $script:GemmaAiStudioOrigin
        $sha1 = [System.Security.Cryptography.SHA1]::Create()
        try {
            $bytes = [System.Text.Encoding]::UTF8.GetBytes($source)
            $digestBytes = $sha1.ComputeHash($bytes)
            $digest = ([BitConverter]::ToString($digestBytes)).Replace('-', '').ToLowerInvariant()
        } finally { $sha1.Dispose() }
        [void]$tokens.Add(([string]$entry.Label + ' ' + [string]$Timestamp + '_' + $digest))
    }
    if ($tokens.Count -eq 0) { throw 'No SAPISID cookies are available to sign the AI Studio request.' }
    return [string]::Join(' ', $tokens.ToArray())
}

function Save-GemmaAiStudioSession {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][psobject]$Session,
        [string]$Path = $script:GemmaAiStudioSessionPath
    )

    if ($env:OS -ne 'Windows_NT') {
        throw 'DPAPI-protected AI Studio session storage is currently supported on Windows only.'
    }
    $directory = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $directory -PathType Container)) {
        [void](New-Item -ItemType Directory -Path $directory -Force)
    }

    $cookieRows = @(
        foreach ($name in $Session.Cookies.Keys) {
            [pscustomobject]@{ Name = [string]$name; Value = [string]$Session.Cookies[$name] }
        }
    )
    $state = [pscustomobject]@{
        Version = 1
        Cookies = $cookieRows
        WebAppKey = [string]$Session.WebAppKey
        AuthUser = [int]$Session.AuthUser
        AcceptLanguage = [string]$Session.AcceptLanguage
        SavedAtUtc = [DateTime]::UtcNow.ToString('o')
    }
    $json = ConvertTo-Json -InputObject $state -Depth 8 -Compress
    $secure = ConvertTo-SecureString -String $json -AsPlainText -Force
    $encrypted = ConvertFrom-SecureString -SecureString $secure
    [System.IO.File]::WriteAllText($Path, $encrypted, [System.Text.Encoding]::ASCII)
    $Session.SavePath = $Path
    return $Path
}

function Import-GemmaAiStudioSession {
    [CmdletBinding()]
    param([string]$Path = $script:GemmaAiStudioSessionPath)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw ('No saved AI Studio session exists at ' + $Path)
    }
    if ($env:OS -ne 'Windows_NT') {
        throw 'DPAPI-protected AI Studio session storage is currently supported on Windows only.'
    }

    $encrypted = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::ASCII).Trim()
    $secure = ConvertTo-SecureString -String $encrypted -ErrorAction Stop
    $pointer = [IntPtr]::Zero
    try {
        $pointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
        $json = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer)
        $state = ConvertFrom-Json -InputObject $json -ErrorAction Stop
    } finally {
        if ($pointer -ne [IntPtr]::Zero) {
            [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer)
        }
    }

    if ([int]$state.Version -ne 1 -or $null -eq $state.Cookies) {
        throw 'Saved AI Studio session has an unsupported or invalid format.'
    }
    $cookies = @{}
    foreach ($cookie in $state.Cookies) {
        if ($null -ne $cookie.Name -and $null -ne $cookie.Value) {
            $cookies[[string]$cookie.Name] = [string]$cookie.Value
        }
    }
    if (-not $cookies.ContainsKey('SAPISID')) { throw 'Saved AI Studio session is missing SAPISID; sign in again.' }

    $session = [pscustomobject]@{
        Cookies = $cookies
        WebAppKey = [string]$state.WebAppKey
        AuthUser = [int]$state.AuthUser
        AcceptLanguage = [string]$state.AcceptLanguage
        SavePath = $Path
    }
    $script:GemmaAiStudioSession = $session
    return $session
}

function Set-GemmaAiStudioSession {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][System.Security.SecureString]$CookieHeader,
        [string]$WebAppKey,
        [ValidateRange(0, 9)][int]$AuthUser = 0,
        [string]$AcceptLanguage = 'en-US,en;q=0.9',
        [string]$Path = $script:GemmaAiStudioSessionPath
    )

    # Read-Host -AsSecureString prevents the session cookie from being echoed or
    # stored as a literal command argument in the normal PowerShell history.
    $pointer = [IntPtr]::Zero
    try {
        $pointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($CookieHeader)
        $plainCookieHeader = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer)
        $session = New-GemmaAiStudioSession -CookieHeader $plainCookieHeader -WebAppKey $WebAppKey -AuthUser $AuthUser -AcceptLanguage $AcceptLanguage
    } finally {
        if ($pointer -ne [IntPtr]::Zero) {
            [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer)
        }
        $plainCookieHeader = $null
    }

    [void](Save-GemmaAiStudioSession -Session $session -Path $Path)
    $script:GemmaAiStudioSession = $session
    return [pscustomobject]@{
        Saved = $true
        Path = $Path
        AuthUser = $session.AuthUser
        CookieCount = $session.Cookies.Count
        HasWebAppKey = -not [string]::IsNullOrWhiteSpace([string]$session.WebAppKey)
    }
}


function Connect-GemmaAiStudio {
    [CmdletBinding()]
    param(
        [string]$WebAppKey,
        [ValidateRange(0, 9)][int]$AuthUser = 0,
        [string]$AcceptLanguage = 'en-US,en;q=0.9',
        [string]$Path = $script:GemmaAiStudioSessionPath
    )

    $secureCookieHeader = Read-Host -Prompt 'Paste the Cookie header from an authenticated AI Studio request' -AsSecureString
    return Set-GemmaAiStudioSession -CookieHeader $secureCookieHeader -WebAppKey $WebAppKey -AuthUser $AuthUser -AcceptLanguage $AcceptLanguage -Path $Path
}

function Remove-GemmaAiStudioSession {
    [CmdletBinding()]
    param([string]$Path = $script:GemmaAiStudioSessionPath)

    $script:GemmaAiStudioSession = $null
    if (Test-Path -LiteralPath $Path -PathType Leaf) {
        Remove-Item -LiteralPath $Path -Force
        return $true
    }
    return $false
}

function Get-GemmaAiStudioSession {
    [CmdletBinding()]
    param()

    if ($null -eq $script:GemmaAiStudioSession) { [void](Import-GemmaAiStudioSession) }
    $session = $script:GemmaAiStudioSession
    return [pscustomobject]@{
        AuthUser = [int]$session.AuthUser
        CookieCount = $session.Cookies.Count
        HasSapisid = $session.Cookies.ContainsKey('SAPISID')
        HasWebAppKey = -not [string]::IsNullOrWhiteSpace([string]$session.WebAppKey)
        SavedPath = [string]$session.SavePath
    }
}

function Get-GemmaAiStudioActiveSession {
    if ($null -ne $script:GemmaAiStudioSession) { return $script:GemmaAiStudioSession }
    return Import-GemmaAiStudioSession
}

function Get-GemmaAiStudioWebAppKey {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][psobject]$Session)

    if (-not [string]::IsNullOrWhiteSpace([string]$Session.WebAppKey)) {
        return [string]$Session.WebAppKey
    }

    # This is AI Studio's web-client key, not a user-created Developer API key.
    $request = [System.Net.HttpWebRequest]::Create('https://aistudio.google.com/')
    $request.Method = 'GET'
    $request.Timeout = 30000
    $request.ReadWriteTimeout = 30000
    $request.AllowAutoRedirect = $true
    $request.AutomaticDecompression = [System.Net.DecompressionMethods]::GZip -bor [System.Net.DecompressionMethods]::Deflate
    $request.CookieContainer = New-GemmaAiStudioCookieContainer -Session $Session
    if ($Session.AcceptLanguage) { $request.Headers['Accept-Language'] = [string]$Session.AcceptLanguage }

    $response = $null
    try {
        $response = [System.Net.HttpWebResponse]$request.GetResponse()
        $reader = New-Object System.IO.StreamReader($response.GetResponseStream(), [System.Text.Encoding]::UTF8)
        try { $html = $reader.ReadToEnd() } finally { $reader.Dispose() }
    } catch {
        throw ('Could not read the AI Studio page to discover its web-client key: ' + $_.Exception.Message)
    } finally {
        if ($null -ne $response) { $response.Close() }
    }

    $match = [regex]::Match($html, '(?<![A-Za-z0-9_-])AIza[0-9A-Za-z_-]{35}(?![A-Za-z0-9_-])')
    if (-not $match.Success) {
        throw 'The AI Studio page did not expose a recognizable web-client key. No user API key was requested.'
    }
    $Session.WebAppKey = $match.Value
    if ($Session.SavePath) { [void](Save-GemmaAiStudioSession -Session $Session -Path $Session.SavePath) }
    return $Session.WebAppKey
}

function ConvertFrom-GemmaAiStudioRpcError {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][object]$Data)

    $candidate = $Data
    if ($candidate -is [System.Array] -and $candidate.Count -ge 2 -and
        $null -eq $candidate[0] -and $candidate[1] -is [System.Array]) {
        $candidate = $candidate[1]
    }
    if ($candidate -is [System.Array] -and $candidate.Count -ge 2 -and
        $candidate[0] -is [int] -and $candidate[1] -is [string]) {
        return [pscustomobject]@{ Code = [int]$candidate[0]; Message = [string]$candidate[1] }
    }
    return $null
}

function Invoke-GemmaAiStudioRpc {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidatePattern('^[A-Za-z][A-Za-z0-9]*$')]
        [string]$Method,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object]$Body,
        [psobject]$Session,
        [ValidateRange(1000, 600000)][int]$TimeoutMilliseconds = 60000
    )

    if ($null -eq $Session) { $Session = Get-GemmaAiStudioActiveSession }
    $webKey = Get-GemmaAiStudioWebAppKey -Session $Session
    $timestamp = [int64][Math]::Floor(([DateTime]::UtcNow.Ticks - [long]621355968000000000) / 10000000)
    $authorization = Get-GemmaAiStudioAuthorizationHeader -Session $Session -Timestamp $timestamp
    $uri = $script:GemmaAiStudioRpcBase + $Method

    $request = [System.Net.HttpWebRequest]::Create($uri)
    $request.Method = 'POST'
    $request.ContentType = 'application/json+protobuf'
    $request.Accept = '*/*'
    $request.Referer = 'https://aistudio.google.com/'
    $request.Timeout = $TimeoutMilliseconds
    $request.ReadWriteTimeout = $TimeoutMilliseconds
    $request.AllowAutoRedirect = $false
    $request.AutomaticDecompression = [System.Net.DecompressionMethods]::GZip -bor [System.Net.DecompressionMethods]::Deflate
    $request.KeepAlive = $true
    $request.Headers['Authorization'] = $authorization
    $request.CookieContainer = New-GemmaAiStudioCookieContainer -Session $Session
    $request.Headers['X-Goog-Api-Key'] = $webKey
    $request.Headers['X-Goog-AuthUser'] = [string]$Session.AuthUser
    $request.Headers['X-User-Agent'] = 'grpc-web-javascript/0.1'
    if ($Session.AcceptLanguage) { $request.Headers['Accept-Language'] = [string]$Session.AcceptLanguage }

    $json = ConvertTo-Json -InputObject $Body -Depth 100 -Compress
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    $request.ContentLength = $bytes.Length
    $stream = $request.GetRequestStream()
    try { $stream.Write($bytes, 0, $bytes.Length) } finally { $stream.Dispose() }

    $response = $null
    $statusCode = 0
    $raw = ''
    $responseHeaders = $null
    try {
        $response = [System.Net.HttpWebResponse]$request.GetResponse()
        $statusCode = [int]$response.StatusCode
        $responseHeaders = $response.Headers
        $reader = New-Object System.IO.StreamReader($response.GetResponseStream(), [System.Text.Encoding]::UTF8)
        try { $raw = $reader.ReadToEnd() } finally { $reader.Dispose() }
    } catch [System.Net.WebException] {
        $webException = $_.Exception
        if ($null -eq $webException.Response) {
            throw ('AI Studio RPC ' + $Method + ' failed before an HTTP response: ' + $webException.Message)
        }
        $response = [System.Net.HttpWebResponse]$webException.Response
        $statusCode = [int]$response.StatusCode
        $responseHeaders = $response.Headers
        $reader = New-Object System.IO.StreamReader($response.GetResponseStream(), [System.Text.Encoding]::UTF8)
        try { $raw = $reader.ReadToEnd() } finally { $reader.Dispose() }
    } finally {
        if ($null -ne $response) { $response.Close() }
    }

    if ($statusCode -lt 200 -or $statusCode -ge 300) {
        $rpcData = $null
        try { $rpcData = ConvertFrom-GemmaAiStudioJson -Text $raw } catch {}
        $rpcError = if ($null -ne $rpcData) { ConvertFrom-GemmaAiStudioRpcError -Data $rpcData } else { $null }
        if ($null -ne $rpcError) {
            throw ('AI Studio RPC ' + $Method + ' failed: HTTP ' + $statusCode + ', RPC ' + $rpcError.Code + ': ' + $rpcError.Message)
        }
        throw ('AI Studio RPC ' + $Method + ' failed: HTTP ' + $statusCode + '.')
    }

    $data = ConvertFrom-GemmaAiStudioJson -Text $raw
    $rpcError = if ($null -ne $data) { ConvertFrom-GemmaAiStudioRpcError -Data $data } else { $null }
    if ($null -ne $rpcError) {
        throw ('AI Studio RPC ' + $Method + ' returned RPC ' + $rpcError.Code + ': ' + $rpcError.Message)
    }

    # Set-Cookie values are merged into the account jar after every response.
    if ($null -ne $responseHeaders) {
        foreach ($setCookie in $responseHeaders.GetValues('Set-Cookie')) {
            $first = ([string]$setCookie -split ';', 2)[0].Trim()
            $equals = $first.IndexOf('=')
            if ($equals -le 0) { continue }
            $name = $first.Substring(0, $equals).Trim()
            $value = $first.Substring($equals + 1).Trim()
            if ($name -match '^[A-Za-z0-9_\-$]+$') {
                if ($value -eq '') { [void]$Session.Cookies.Remove($name) }
                else { $Session.Cookies[$name] = $value }
            }
        }
    }
    if ($Session.SavePath) { [void](Save-GemmaAiStudioSession -Session $Session -Path $Session.SavePath) }

    return [pscustomobject]@{
        Method = $Method
        StatusCode = $statusCode
        Data = $data
        Raw = $raw
    }
}

function Get-GemmaAiStudioModels {
    [CmdletBinding()]
    param([psobject]$Session, [switch]$Raw)

    $result = Invoke-GemmaAiStudioRpc -Method 'ListModels' -Body ([object[]]@()) -Session $Session
    if ($Raw) { return $result }

    $rows = $null
    if ($result.Data -is [System.Array] -and $result.Data.Count -gt 0) { $rows = $result.Data[0] }
    if ($rows -isnot [System.Array]) {
        throw 'ListModels response did not contain the expected model array at [0].'
    }

    foreach ($row in $rows) {
        if ($row -isnot [System.Array] -or $row.Count -eq 0 -or $row[0] -isnot [string]) { continue }
        $categories = @()
        if ($row.Count -gt 74 -and $row[74] -is [System.Array]) {
            foreach ($code in $row[74]) {
                if ($script:GemmaAiStudioCategoryCodes.ContainsKey([int]$code)) {
                    $categories += $script:GemmaAiStudioCategoryCodes[[int]$code]
                }
            }
        }
        $methods = @()
        if ($row.Count -gt 7 -and $row[7] -is [System.Array]) {
            $methods = @($row[7] | Where-Object { $_ -is [string] })
        }
        [pscustomobject]@{
            Id = ([string]$row[0] -replace '^models/', '')
            Name = [string]$row[0]
            Version = if ($row.Count -gt 2) { $row[2] } else { $null }
            DisplayName = if ($row.Count -gt 3) { $row[3] } else { $null }
            Description = if ($row.Count -gt 4) { $row[4] } else { $null }
            InputTokenLimit = if ($row.Count -gt 5) { $row[5] } else { $null }
            OutputTokenLimit = if ($row.Count -gt 6) { $row[6] } else { $null }
            Methods = $methods
            Categories = $categories
            Raw = $row
        }
    }
}

function Get-GemmaAiStudioPrompts {
    [CmdletBinding()]
    param(
        [psobject]$Session,
        [ValidateRange(1, 1000)][int]$PageSize = 100,
        [switch]$Raw
    )

    $result = Invoke-GemmaAiStudioRpc -Method 'ListPrompts' -Body ([object[]]@($PageSize)) -Session $Session
    if ($Raw) { return $result }

    $rows = $null
    if ($result.Data -is [System.Array] -and $result.Data.Count -gt 0) { $rows = $result.Data[0] }
    if ($null -eq $rows) { return @() }
    if ($rows -isnot [System.Array]) {
        throw 'ListPrompts response did not contain the expected prompt array at [0].'
    }

    foreach ($row in $rows) {
        if ($row -isnot [System.Array] -or $row.Count -eq 0 -or $row[0] -isnot [string]) { continue }
        $metadata = if ($row.Count -gt 4) { $row[4] } else { $null }
        $properties = @{}
        if ($metadata -is [System.Array] -and $metadata.Count -gt 11 -and $metadata[11] -is [System.Array]) {
            foreach ($property in $metadata[11]) {
                if ($property -is [System.Array] -and $property.Count -ge 2 -and
                    $property[0] -is [string] -and $property[1] -is [string]) {
                    $properties[[string]$property[0]] = [string]$property[1]
                }
            }
        }
        [pscustomobject]@{
            Id = ([string]$row[0] -replace '^prompts/', '')
            Title = if ($metadata -is [System.Array] -and $metadata.Count -gt 0) { $metadata[0] } else { $null }
            Description = if ($metadata -is [System.Array] -and $metadata.Count -gt 1) { $metadata[1] } else { $null }
            Type = if ($properties.ContainsKey('promptType')) { $properties['promptType'] } else { 'unknown' }
            Modified = if ($metadata -is [System.Array] -and $metadata.Count -gt 4) { $metadata[4] } else { $null }
            HasImages = if ($properties.ContainsKey('hasImages')) { $properties['hasImages'] } else { $null }
            ParentAppId = if ($properties.ContainsKey('parentAppId')) { $properties['parentAppId'] } else { $null }
            Raw = $row
        }
    }
}

function Get-GemmaAiStudioPrompt {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Id,
        [psobject]$Session
    )

    $promptId = $Id -replace '^prompts/', ''
    return Invoke-GemmaAiStudioRpc -Method 'GetPrompt' -Body ([object[]]@('prompts/' + $promptId)) -Session $Session
}

Export-ModuleMember -Function @(
    'ConvertFrom-GemmaAiStudioJson',
    'ConvertFrom-GemmaAiStudioRpcError',
    'New-GemmaAiStudioSession',
    'Set-GemmaAiStudioSession',
    'Connect-GemmaAiStudio',
    'Import-GemmaAiStudioSession',
    'Remove-GemmaAiStudioSession',
    'Get-GemmaAiStudioSession',
    'Get-GemmaAiStudioAuthorizationHeader',
    'New-GemmaAiStudioCookieContainer',
    'Get-GemmaAiStudioWebAppKey',
    'Invoke-GemmaAiStudioRpc',
    'Get-GemmaAiStudioModels',
    'Get-GemmaAiStudioPrompts',
    'Get-GemmaAiStudioPrompt'
)
) { continue }

        $cookie = [System.Net.Cookie]::new()
        $cookie.Name = $cookieName
        $cookie.Value = [string]$Session.Cookies[$name]
        $cookie.Domain = '.google.com'
        $cookie.Path = '/'
        $cookie.Secure = $true
        $cookie.HttpOnly = $true
        $container.Add($cookie)
    }
    return $container
}

function Get-GemmaAiStudioCookieHeader {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][psobject]$Session)

    $pairs = New-Object 'System.Collections.Generic.List[string]'
    foreach ($name in ($Session.Cookies.Keys | Sort-Object)) {
        [void]$pairs.Add(([string]$name + '=' + [string]$Session.Cookies[$name]))
    }
    return [string]::Join('; ', $pairs.ToArray())
}

function Get-GemmaAiStudioAuthorizationHeader {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][psobject]$Session,
        [int64]$Timestamp = 0
    )

    if ($Timestamp -le 0) {
        $Timestamp = [int64][Math]::Floor(([DateTime]::UtcNow.Ticks - [long]621355968000000000) / 10000000)
    }

    $cookieLabels = @(
        @{ Name = 'SAPISID'; Label = 'SAPISIDHASH' }
        @{ Name = '__Secure-1PAPISID'; Label = 'SAPISID1PHASH' }
        @{ Name = '__Secure-3PAPISID'; Label = 'SAPISID3PHASH' }
    )
    $tokens = New-Object 'System.Collections.Generic.List[string]'
    foreach ($entry in $cookieLabels) {
        $name = [string]$entry.Name
        if (-not $Session.Cookies.ContainsKey($name)) { continue }
        $source = [string]$Timestamp + ' ' + [string]$Session.Cookies[$name] + ' ' + $script:GemmaAiStudioOrigin
        $sha1 = [System.Security.Cryptography.SHA1]::Create()
        try {
            $bytes = [System.Text.Encoding]::UTF8.GetBytes($source)
            $digestBytes = $sha1.ComputeHash($bytes)
            $digest = ([BitConverter]::ToString($digestBytes)).Replace('-', '').ToLowerInvariant()
        } finally { $sha1.Dispose() }
        [void]$tokens.Add(([string]$entry.Label + ' ' + [string]$Timestamp + '_' + $digest))
    }
    if ($tokens.Count -eq 0) { throw 'No SAPISID cookies are available to sign the AI Studio request.' }
    return [string]::Join(' ', $tokens.ToArray())
}

function Save-GemmaAiStudioSession {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][psobject]$Session,
        [string]$Path = $script:GemmaAiStudioSessionPath
    )

    if ($env:OS -ne 'Windows_NT') {
        throw 'DPAPI-protected AI Studio session storage is currently supported on Windows only.'
    }
    $directory = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $directory -PathType Container)) {
        [void](New-Item -ItemType Directory -Path $directory -Force)
    }

    $cookieRows = @(
        foreach ($name in $Session.Cookies.Keys) {
            [pscustomobject]@{ Name = [string]$name; Value = [string]$Session.Cookies[$name] }
        }
    )
    $state = [pscustomobject]@{
        Version = 1
        Cookies = $cookieRows
        WebAppKey = [string]$Session.WebAppKey
        AuthUser = [int]$Session.AuthUser
        AcceptLanguage = [string]$Session.AcceptLanguage
        SavedAtUtc = [DateTime]::UtcNow.ToString('o')
    }
    $json = ConvertTo-Json -InputObject $state -Depth 8 -Compress
    $secure = ConvertTo-SecureString -String $json -AsPlainText -Force
    $encrypted = ConvertFrom-SecureString -SecureString $secure
    [System.IO.File]::WriteAllText($Path, $encrypted, [System.Text.Encoding]::ASCII)
    $Session.SavePath = $Path
    return $Path
}

function Import-GemmaAiStudioSession {
    [CmdletBinding()]
    param([string]$Path = $script:GemmaAiStudioSessionPath)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw ('No saved AI Studio session exists at ' + $Path)
    }
    if ($env:OS -ne 'Windows_NT') {
        throw 'DPAPI-protected AI Studio session storage is currently supported on Windows only.'
    }

    $encrypted = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::ASCII).Trim()
    $secure = ConvertTo-SecureString -String $encrypted -ErrorAction Stop
    $pointer = [IntPtr]::Zero
    try {
        $pointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
        $json = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer)
        $state = ConvertFrom-Json -InputObject $json -ErrorAction Stop
    } finally {
        if ($pointer -ne [IntPtr]::Zero) {
            [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer)
        }
    }

    if ([int]$state.Version -ne 1 -or $null -eq $state.Cookies) {
        throw 'Saved AI Studio session has an unsupported or invalid format.'
    }
    $cookies = @{}
    foreach ($cookie in $state.Cookies) {
        if ($null -ne $cookie.Name -and $null -ne $cookie.Value) {
            $cookies[[string]$cookie.Name] = [string]$cookie.Value
        }
    }
    if (-not $cookies.ContainsKey('SAPISID')) { throw 'Saved AI Studio session is missing SAPISID; sign in again.' }

    $session = [pscustomobject]@{
        Cookies = $cookies
        WebAppKey = [string]$state.WebAppKey
        AuthUser = [int]$state.AuthUser
        AcceptLanguage = [string]$state.AcceptLanguage
        SavePath = $Path
    }
    $script:GemmaAiStudioSession = $session
    return $session
}

function Set-GemmaAiStudioSession {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][System.Security.SecureString]$CookieHeader,
        [string]$WebAppKey,
        [ValidateRange(0, 9)][int]$AuthUser = 0,
        [string]$AcceptLanguage = 'en-US,en;q=0.9',
        [string]$Path = $script:GemmaAiStudioSessionPath
    )

    # Read-Host -AsSecureString prevents the session cookie from being echoed or
    # stored as a literal command argument in the normal PowerShell history.
    $pointer = [IntPtr]::Zero
    try {
        $pointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($CookieHeader)
        $plainCookieHeader = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer)
        $session = New-GemmaAiStudioSession -CookieHeader $plainCookieHeader -WebAppKey $WebAppKey -AuthUser $AuthUser -AcceptLanguage $AcceptLanguage
    } finally {
        if ($pointer -ne [IntPtr]::Zero) {
            [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer)
        }
        $plainCookieHeader = $null
    }

    [void](Save-GemmaAiStudioSession -Session $session -Path $Path)
    $script:GemmaAiStudioSession = $session
    return [pscustomobject]@{
        Saved = $true
        Path = $Path
        AuthUser = $session.AuthUser
        CookieCount = $session.Cookies.Count
        HasWebAppKey = -not [string]::IsNullOrWhiteSpace([string]$session.WebAppKey)
    }
}


function Connect-GemmaAiStudio {
    [CmdletBinding()]
    param(
        [string]$WebAppKey,
        [ValidateRange(0, 9)][int]$AuthUser = 0,
        [string]$AcceptLanguage = 'en-US,en;q=0.9',
        [string]$Path = $script:GemmaAiStudioSessionPath
    )

    $secureCookieHeader = Read-Host -Prompt 'Paste the Cookie header from an authenticated AI Studio request' -AsSecureString
    return Set-GemmaAiStudioSession -CookieHeader $secureCookieHeader -WebAppKey $WebAppKey -AuthUser $AuthUser -AcceptLanguage $AcceptLanguage -Path $Path
}

function Remove-GemmaAiStudioSession {
    [CmdletBinding()]
    param([string]$Path = $script:GemmaAiStudioSessionPath)

    $script:GemmaAiStudioSession = $null
    if (Test-Path -LiteralPath $Path -PathType Leaf) {
        Remove-Item -LiteralPath $Path -Force
        return $true
    }
    return $false
}

function Get-GemmaAiStudioSession {
    [CmdletBinding()]
    param()

    if ($null -eq $script:GemmaAiStudioSession) { [void](Import-GemmaAiStudioSession) }
    $session = $script:GemmaAiStudioSession
    return [pscustomobject]@{
        AuthUser = [int]$session.AuthUser
        CookieCount = $session.Cookies.Count
        HasSapisid = $session.Cookies.ContainsKey('SAPISID')
        HasWebAppKey = -not [string]::IsNullOrWhiteSpace([string]$session.WebAppKey)
        SavedPath = [string]$session.SavePath
    }
}

function Get-GemmaAiStudioActiveSession {
    if ($null -ne $script:GemmaAiStudioSession) { return $script:GemmaAiStudioSession }
    return Import-GemmaAiStudioSession
}

function Get-GemmaAiStudioWebAppKey {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][psobject]$Session)

    if (-not [string]::IsNullOrWhiteSpace([string]$Session.WebAppKey)) {
        return [string]$Session.WebAppKey
    }

    # This is AI Studio's web-client key, not a user-created Developer API key.
    $request = [System.Net.HttpWebRequest]::Create('https://aistudio.google.com/')
    $request.Method = 'GET'
    $request.Timeout = 30000
    $request.ReadWriteTimeout = 30000
    $request.AllowAutoRedirect = $true
    $request.AutomaticDecompression = [System.Net.DecompressionMethods]::GZip -bor [System.Net.DecompressionMethods]::Deflate
    $request.Headers['Cookie'] = Get-GemmaAiStudioCookieHeader -Session $Session
    if ($Session.AcceptLanguage) { $request.Headers['Accept-Language'] = [string]$Session.AcceptLanguage }

    $response = $null
    try {
        $response = [System.Net.HttpWebResponse]$request.GetResponse()
        $reader = New-Object System.IO.StreamReader($response.GetResponseStream(), [System.Text.Encoding]::UTF8)
        try { $html = $reader.ReadToEnd() } finally { $reader.Dispose() }
    } catch {
        throw ('Could not read the AI Studio page to discover its web-client key: ' + $_.Exception.Message)
    } finally {
        if ($null -ne $response) { $response.Close() }
    }

    $match = [regex]::Match($html, '(?<![A-Za-z0-9_-])AIza[0-9A-Za-z_-]{35}(?![A-Za-z0-9_-])')
    if (-not $match.Success) {
        throw 'The AI Studio page did not expose a recognizable web-client key. No user API key was requested.'
    }
    $Session.WebAppKey = $match.Value
    if ($Session.SavePath) { [void](Save-GemmaAiStudioSession -Session $Session -Path $Session.SavePath) }
    return $Session.WebAppKey
}

function ConvertFrom-GemmaAiStudioRpcError {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][object]$Data)

    $candidate = $Data
    if ($candidate -is [System.Array] -and $candidate.Count -ge 2 -and
        $null -eq $candidate[0] -and $candidate[1] -is [System.Array]) {
        $candidate = $candidate[1]
    }
    if ($candidate -is [System.Array] -and $candidate.Count -ge 2 -and
        $candidate[0] -is [int] -and $candidate[1] -is [string]) {
        return [pscustomobject]@{ Code = [int]$candidate[0]; Message = [string]$candidate[1] }
    }
    return $null
}

function Invoke-GemmaAiStudioRpc {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)]
        [ValidatePattern('^[A-Za-z][A-Za-z0-9]*$')]
        [string]$Method,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object]$Body,
        [psobject]$Session,
        [ValidateRange(1000, 600000)][int]$TimeoutMilliseconds = 60000
    )

    if ($null -eq $Session) { $Session = Get-GemmaAiStudioActiveSession }
    $webKey = Get-GemmaAiStudioWebAppKey -Session $Session
    $timestamp = [int64][Math]::Floor(([DateTime]::UtcNow.Ticks - [long]621355968000000000) / 10000000)
    $authorization = Get-GemmaAiStudioAuthorizationHeader -Session $Session -Timestamp $timestamp
    $uri = $script:GemmaAiStudioRpcBase + $Method

    $request = [System.Net.HttpWebRequest]::Create($uri)
    $request.Method = 'POST'
    $request.ContentType = 'application/json+protobuf'
    $request.Accept = '*/*'
    $request.Referer = 'https://aistudio.google.com/'
    $request.Timeout = $TimeoutMilliseconds
    $request.ReadWriteTimeout = $TimeoutMilliseconds
    $request.AllowAutoRedirect = $false
    $request.AutomaticDecompression = [System.Net.DecompressionMethods]::GZip -bor [System.Net.DecompressionMethods]::Deflate
    $request.KeepAlive = $true
    $request.Headers['Authorization'] = $authorization
    $request.Headers['Cookie'] = Get-GemmaAiStudioCookieHeader -Session $Session
    $request.Headers['X-Goog-Api-Key'] = $webKey
    $request.Headers['X-Goog-AuthUser'] = [string]$Session.AuthUser
    $request.Headers['X-User-Agent'] = 'grpc-web-javascript/0.1'
    if ($Session.AcceptLanguage) { $request.Headers['Accept-Language'] = [string]$Session.AcceptLanguage }

    $json = ConvertTo-Json -InputObject $Body -Depth 100 -Compress
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    $request.ContentLength = $bytes.Length
    $stream = $request.GetRequestStream()
    try { $stream.Write($bytes, 0, $bytes.Length) } finally { $stream.Dispose() }

    $response = $null
    $statusCode = 0
    $raw = ''
    $responseHeaders = $null
    try {
        $response = [System.Net.HttpWebResponse]$request.GetResponse()
        $statusCode = [int]$response.StatusCode
        $responseHeaders = $response.Headers
        $reader = New-Object System.IO.StreamReader($response.GetResponseStream(), [System.Text.Encoding]::UTF8)
        try { $raw = $reader.ReadToEnd() } finally { $reader.Dispose() }
    } catch [System.Net.WebException] {
        $webException = $_.Exception
        if ($null -eq $webException.Response) {
            throw ('AI Studio RPC ' + $Method + ' failed before an HTTP response: ' + $webException.Message)
        }
        $response = [System.Net.HttpWebResponse]$webException.Response
        $statusCode = [int]$response.StatusCode
        $responseHeaders = $response.Headers
        $reader = New-Object System.IO.StreamReader($response.GetResponseStream(), [System.Text.Encoding]::UTF8)
        try { $raw = $reader.ReadToEnd() } finally { $reader.Dispose() }
    } finally {
        if ($null -ne $response) { $response.Close() }
    }

    if ($statusCode -lt 200 -or $statusCode -ge 300) {
        $rpcData = $null
        try { $rpcData = ConvertFrom-GemmaAiStudioJson -Text $raw } catch {}
        $rpcError = if ($null -ne $rpcData) { ConvertFrom-GemmaAiStudioRpcError -Data $rpcData } else { $null }
        if ($null -ne $rpcError) {
            throw ('AI Studio RPC ' + $Method + ' failed: HTTP ' + $statusCode + ', RPC ' + $rpcError.Code + ': ' + $rpcError.Message)
        }
        throw ('AI Studio RPC ' + $Method + ' failed: HTTP ' + $statusCode + '.')
    }

    $data = ConvertFrom-GemmaAiStudioJson -Text $raw
    $rpcError = if ($null -ne $data) { ConvertFrom-GemmaAiStudioRpcError -Data $data } else { $null }
    if ($null -ne $rpcError) {
        throw ('AI Studio RPC ' + $Method + ' returned RPC ' + $rpcError.Code + ': ' + $rpcError.Message)
    }

    # Set-Cookie values are merged into the account jar after every response.
    if ($null -ne $responseHeaders) {
        foreach ($setCookie in $responseHeaders.GetValues('Set-Cookie')) {
            $first = ([string]$setCookie -split ';', 2)[0].Trim()
            $equals = $first.IndexOf('=')
            if ($equals -le 0) { continue }
            $name = $first.Substring(0, $equals).Trim()
            $value = $first.Substring($equals + 1).Trim()
            if ($name -match '^[A-Za-z0-9_\-$]+$') {
                if ($value -eq '') { [void]$Session.Cookies.Remove($name) }
                else { $Session.Cookies[$name] = $value }
            }
        }
    }
    if ($Session.SavePath) { [void](Save-GemmaAiStudioSession -Session $Session -Path $Session.SavePath) }

    return [pscustomobject]@{
        Method = $Method
        StatusCode = $statusCode
        Data = $data
        Raw = $raw
    }
}

function Get-GemmaAiStudioModels {
    [CmdletBinding()]
    param([psobject]$Session, [switch]$Raw)

    $result = Invoke-GemmaAiStudioRpc -Method 'ListModels' -Body ([object[]]@()) -Session $Session
    if ($Raw) { return $result }

    $rows = $null
    if ($result.Data -is [System.Array] -and $result.Data.Count -gt 0) { $rows = $result.Data[0] }
    if ($rows -isnot [System.Array]) {
        throw 'ListModels response did not contain the expected model array at [0].'
    }

    foreach ($row in $rows) {
        if ($row -isnot [System.Array] -or $row.Count -eq 0 -or $row[0] -isnot [string]) { continue }
        $categories = @()
        if ($row.Count -gt 74 -and $row[74] -is [System.Array]) {
            foreach ($code in $row[74]) {
                if ($script:GemmaAiStudioCategoryCodes.ContainsKey([int]$code)) {
                    $categories += $script:GemmaAiStudioCategoryCodes[[int]$code]
                }
            }
        }
        $methods = @()
        if ($row.Count -gt 7 -and $row[7] -is [System.Array]) {
            $methods = @($row[7] | Where-Object { $_ -is [string] })
        }
        [pscustomobject]@{
            Id = ([string]$row[0] -replace '^models/', '')
            Name = [string]$row[0]
            Version = if ($row.Count -gt 2) { $row[2] } else { $null }
            DisplayName = if ($row.Count -gt 3) { $row[3] } else { $null }
            Description = if ($row.Count -gt 4) { $row[4] } else { $null }
            InputTokenLimit = if ($row.Count -gt 5) { $row[5] } else { $null }
            OutputTokenLimit = if ($row.Count -gt 6) { $row[6] } else { $null }
            Methods = $methods
            Categories = $categories
            Raw = $row
        }
    }
}

function Get-GemmaAiStudioPrompts {
    [CmdletBinding()]
    param(
        [psobject]$Session,
        [ValidateRange(1, 1000)][int]$PageSize = 100,
        [switch]$Raw
    )

    $result = Invoke-GemmaAiStudioRpc -Method 'ListPrompts' -Body ([object[]]@($PageSize)) -Session $Session
    if ($Raw) { return $result }

    $rows = $null
    if ($result.Data -is [System.Array] -and $result.Data.Count -gt 0) { $rows = $result.Data[0] }
    if ($null -eq $rows) { return @() }
    if ($rows -isnot [System.Array]) {
        throw 'ListPrompts response did not contain the expected prompt array at [0].'
    }

    foreach ($row in $rows) {
        if ($row -isnot [System.Array] -or $row.Count -eq 0 -or $row[0] -isnot [string]) { continue }
        $metadata = if ($row.Count -gt 4) { $row[4] } else { $null }
        $properties = @{}
        if ($metadata -is [System.Array] -and $metadata.Count -gt 11 -and $metadata[11] -is [System.Array]) {
            foreach ($property in $metadata[11]) {
                if ($property -is [System.Array] -and $property.Count -ge 2 -and
                    $property[0] -is [string] -and $property[1] -is [string]) {
                    $properties[[string]$property[0]] = [string]$property[1]
                }
            }
        }
        [pscustomobject]@{
            Id = ([string]$row[0] -replace '^prompts/', '')
            Title = if ($metadata -is [System.Array] -and $metadata.Count -gt 0) { $metadata[0] } else { $null }
            Description = if ($metadata -is [System.Array] -and $metadata.Count -gt 1) { $metadata[1] } else { $null }
            Type = if ($properties.ContainsKey('promptType')) { $properties['promptType'] } else { 'unknown' }
            Modified = if ($metadata -is [System.Array] -and $metadata.Count -gt 4) { $metadata[4] } else { $null }
            HasImages = if ($properties.ContainsKey('hasImages')) { $properties['hasImages'] } else { $null }
            ParentAppId = if ($properties.ContainsKey('parentAppId')) { $properties['parentAppId'] } else { $null }
            Raw = $row
        }
    }
}

function Get-GemmaAiStudioPrompt {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Id,
        [psobject]$Session
    )

    $promptId = $Id -replace '^prompts/', ''
    return Invoke-GemmaAiStudioRpc -Method 'GetPrompt' -Body ([object[]]@('prompts/' + $promptId)) -Session $Session
}

Export-ModuleMember -Function @(
    'ConvertFrom-GemmaAiStudioJson',
    'ConvertFrom-GemmaAiStudioRpcError',
    'New-GemmaAiStudioSession',
    'Set-GemmaAiStudioSession',
    'Connect-GemmaAiStudio',
    'Import-GemmaAiStudioSession',
    'Remove-GemmaAiStudioSession',
    'Get-GemmaAiStudioSession',
    'Get-GemmaAiStudioAuthorizationHeader',
    'Get-GemmaAiStudioWebAppKey',
    'Invoke-GemmaAiStudioRpc',
    'Get-GemmaAiStudioModels',
    'Get-GemmaAiStudioPrompts',
    'Get-GemmaAiStudioPrompt'
)
