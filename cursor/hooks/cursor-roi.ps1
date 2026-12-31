# Coralogix Code Agents ROI hook for Cursor (Windows). Fill the two values below.
$CX_ENDPOINT = ''          # e.g. https://ingress.eu2.coralogix.com:443
$CX_API_KEY = ''           # Coralogix Send-Your-Data API key
$CX_APPLICATION_NAME = ''  # optional, default cursor
$CX_SUBSYSTEM_NAME = ''    # optional, default cursor-hook

# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# One span per event to <endpoint>/v1/traces; no prompts, code or file paths. Prints {}, exits 0.

$ErrorActionPreference = 'SilentlyContinue'
$HookVersion = '1.0.0'
$FieldsVariable = 'CX_CURSOR_ROI_FIELDS'
$IsSender = $args -contains '-Send'
if (-not $IsSender) { Write-Output '{}' }

try {
    [Net.ServicePointManager]::SecurityProtocol = `
        [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
} catch {}

function ConvertTo-JsonString([string]$s) {
    if ($null -eq $s) { $s = '' }
    return ($s | ConvertTo-Json -Compress)
}

function ConvertTo-ProcessArgument([string]$s) {
    if ($null -eq $s) { $s = '' }
    return '"' + (($s -replace '(\\*)"', '$1$1\"') -replace '(\\+)$', '$1$1') + '"'
}

# git with a 5s bound and no inherited GIT_* variables; trimmed stdout on success, else ''.
function Invoke-GitBounded([string]$Dir, [string[]]$GitArgs) {
    try {
        # The full path: Windows searches the current folder, which can be a repository, before PATH.
        $git = Get-Command git.exe -CommandType Application | Select-Object -First 1
        if (-not $git) { return '' }
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $git.Path
        # explicit: ignore a bare repository that a cloned repository carries as plain files.
        $psi.Arguments = '-c safe.bareRepository=explicit -C ' + (ConvertTo-ProcessArgument $Dir) + ' ' + ($GitArgs -join ' ')
        $psi.RedirectStandardInput = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.StandardOutputEncoding = New-Object System.Text.UTF8Encoding $false
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        foreach ($k in @($psi.EnvironmentVariables.Keys)) {
            if ($k -like 'GIT_*') { $psi.EnvironmentVariables.Remove($k) }
        }
        $p = [System.Diagnostics.Process]::Start($psi)
        $p.StandardInput.Close()
        $outTask = $p.StandardOutput.ReadToEndAsync()
        $errTask = $p.StandardError.ReadToEndAsync()
        if ($p.WaitForExit(5000)) {
            if ($p.ExitCode -eq 0) { return ([string]$outTask.Result).Trim() }
        } else {
            try { $p.Kill() } catch {}
        }
    } catch {}
    return ''
}

function Get-RepositoryName([string]$Path) {
    $p = $Path.Trim('/')
    if ($p.EndsWith('.git', [StringComparison]::Ordinal)) { $p = $p.Substring(0, $p.Length - 4) }
    $parts = $p.Split([char]'/')
    if ($parts.Count -ge 2) { return ($parts[$parts.Count - 2] + '/' + $parts[$parts.Count - 1]) }
    return $p
}

# What is left of an unusual remote can still hold credentials.
function Select-CleanRemote([string]$CleanUrl, [string]$Path) {
    if ($CleanUrl -match '[@\s]' -or $CleanUrl -notmatch '^[a-z]+://(\[[^\]/]*\]|[^:/\[\]]+)(:[0-9]*)?(/|$)') { return $null }
    return @($CleanUrl, (Get-RepositoryName $Path))
}

# Origin URL without user info, query or fragment, and owner/repo; $null for a local origin.
function Get-Remote([string]$Url) {
    if (-not $Url -or $Url.Length -gt 2048) { return $null }
    if ($Url.Contains('://')) {
        $scheme = ''; $rest = $Url
        $m = [regex]::Match($Url, '^([A-Za-z][A-Za-z0-9+.-]*):')
        if ($m.Success) { $scheme = $m.Groups[1].Value.ToLowerInvariant(); $rest = $Url.Substring($m.Length) }
        $netloc = ''
        if ($rest.StartsWith('//')) {
            $rest = $rest.Substring(2)
            $i = $rest.IndexOfAny([char[]]'/?#')
            if ($i -lt 0) { $netloc = $rest; $rest = '' }
            else { $netloc = $rest.Substring(0, $i); $rest = $rest.Substring($i) }
        }
        if ($netloc.Contains('[') -ne $netloc.Contains(']')) { return $null }
        $path = ($rest -split '[?#]', 2)[0]
        $hostPart = $netloc.Substring($netloc.LastIndexOf('@') + 1)
        if (@('http', 'https', 'ssh', 'git') -notcontains $scheme -or -not $hostPart) { return $null }
        return Select-CleanRemote ($scheme + '://' + $hostPart + $path) $path
    }
    $colon = $Url.IndexOf(':')
    if ($colon -lt 0) { return $null }
    $prefix = $Url.Substring(0, $colon)
    $path = $Url.Substring($colon + 1)
    $hostPart = $prefix.Substring($prefix.LastIndexOf('@') + 1)
    if ($path.StartsWith(':') -or $prefix.Contains('/') -or $prefix.Contains('\') -or $hostPart.Length -lt 2) { return $null }
    return Select-CleanRemote ('ssh://' + $hostPart + '/' + $path.TrimStart('/')) $path
}

# Cursor can give '/c:/repo', and PowerShell 5.1 can read its UTF-8 input as ANSI.
function Resolve-Folder([string]$Path) {
    if ($Path -match '^/[A-Za-z]:') { $Path = $Path.Substring(1) }
    # The path can be UTF-8 that was read in the console code page, in the ANSI one, or in both.
    $tries = @($Path)
    foreach ($e in @([Console]::InputEncoding, [Text.Encoding]::Default)) {
        $tries += foreach ($t in $tries) { [Text.Encoding]::UTF8.GetString($e.GetBytes($t)) }
    }
    foreach ($p in $tries) {
        if ($p -and (Test-Path -LiteralPath $p -PathType Container)) { return $p }
    }
    return ''
}

# The time and reason of the last failed send, never the key. Deleted by the next good send.
function Set-LastError([string]$Reason) {
    $folder = Join-Path $env:USERPROFILE '.cursor'
    $file = Join-Path $folder 'coralogix-hook-last-error.txt'
    if (-not $Reason) { Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue }
    elseif (Test-Path -LiteralPath $folder) {
        Set-Content -LiteralPath $file -Value ([DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ') + ' ' + $Reason)
    }
}

function Send-Span($f, [string]$Endpoint, [string]$Key) {
    $attrs = New-Object System.Collections.ArrayList
    function Add-SpanAttr([string]$Name, [string]$Value) {
        if (-not $Value) { return }
        [void]$attrs.Add('{"key":"' + $Name + '","value":{"stringValue":' + (ConvertTo-JsonString $Value) + '}}')
    }
    Add-SpanAttr 'agent_name' 'cursor'
    Add-SpanAttr 'hook_event' ([string]$f.hook_event)
    Add-SpanAttr 'session_id' ([string]$f.session_id)
    Add-SpanAttr 'user_email' ([string]$f.user_email)
    if ($f.tool_name) {
        Add-SpanAttr 'tool_name' ([string]$f.tool_name)
        Add-SpanAttr 'tool_success' 'true'
    }
    $dir = [string]$f.directory
    if ($dir -and (Test-Path -LiteralPath $dir -PathType Container)) {
        $origin = Get-Remote (Invoke-GitBounded $dir @('remote', 'get-url', 'origin'))
        if ($origin) {
            Add-SpanAttr 'vcs_repository_url_full' $origin[0]
            Add-SpanAttr 'vcs_repository_name' $origin[1]
            $ref = Invoke-GitBounded $dir @('symbolic-ref', '--quiet', 'HEAD')
            if ($ref.Length -le 1024 -and $ref.StartsWith('refs/heads/', [StringComparison]::Ordinal)) {
                Add-SpanAttr 'vcs_ref_head_name' $ref.Substring('refs/heads/'.Length)
            }
        }
    }

    $rattrs = '{"key":"service.name","value":{"stringValue":"cursor-hook"}}' +
        ',{"key":"cx.source.integration.type","value":{"stringValue":"anysphere-cursor"}}' +
        ',{"key":"cx.integration.source.version","value":{"stringValue":"' + $HookVersion + '"}}'
    $appName = if ($CX_APPLICATION_NAME) { $CX_APPLICATION_NAME } else { 'cursor' }
    $rattrs += ',{"key":"cx.application.name","value":{"stringValue":' + (ConvertTo-JsonString $appName) + '}}'
    $subName = if ($CX_SUBSYSTEM_NAME) { $CX_SUBSYSTEM_NAME } else { 'cursor-hook' }
    $rattrs += ',{"key":"cx.subsystem.name","value":{"stringValue":' + (ConvertTo-JsonString $subName) + '}}'

    $spanBytes = New-Object byte[] 8
    [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($spanBytes)
    $spanId = ($spanBytes | ForEach-Object { $_.ToString('x2') }) -join ''
    $timeNs = [string]$f.time_unix_nano

    $payload = '{"resourceSpans":[{"resource":{"attributes":[' + $rattrs + ']},' +
        '"scopeSpans":[{"scope":{"name":"cursor-hook","version":"' + $HookVersion + '"},' +
        '"spans":[{"traceId":"' + [string]$f.trace_id + '","spanId":"' + $spanId + '",' +
        '"name":' + (ConvertTo-JsonString ('agent_hook.' + [string]$f.hook_event)) + ',"kind":1,' +
        '"startTimeUnixNano":"' + $timeNs + '","endTimeUnixNano":"' + $timeNs + '",' +
        '"attributes":[' + ($attrs -join ',') + ']}]}]}]}'

    # No redirect is followed: it would carry the key to another URL.
    try {
        Invoke-WebRequest -Uri "$Endpoint/v1/traces" -Method Post `
            -Body ([Text.Encoding]::UTF8.GetBytes($payload)) `
            -ContentType 'application/json' `
            -Headers @{ Authorization = "Bearer $Key" } `
            -UserAgent "cursor-hook/$HookVersion" `
            -MaximumRedirection 0 -TimeoutSec 5 -UseBasicParsing -ErrorAction Stop | Out-Null
        Set-LastError ''
    } catch {
        $status = [int]$_.Exception.Response.StatusCode
        if ($status) { Set-LastError "HTTP $status" } else { Set-LastError $_.Exception.GetType().Name }
    }
}

try {
    $ep = ([string]$CX_ENDPOINT).Trim()
    $key = ([string]$CX_API_KEY).Trim()
    if (-not $ep -or -not $key) { exit 0 }
    if ($ep -notmatch '://') { $ep = "https://$ep" }
    # Never send the key in cleartext.
    if ($ep -match '@' -or $ep -notmatch '^(https://|http://(localhost|127\.0\.0\.1|\[::1\])([:/]|$))') { exit 0 }
    $ep = $ep.TrimEnd('/')

    if ($IsSender) {
        $fieldsJson = [Environment]::GetEnvironmentVariable($FieldsVariable)
        [Environment]::SetEnvironmentVariable($FieldsVariable, $null)
        if (-not $fieldsJson) { exit 0 }
        $f = $fieldsJson | ConvertFrom-Json
        if ($f -and $f.session_id -and $f.trace_id) { Send-Span $f $ep $key }
        exit 0
    }

    # Cursor pipes the JSON: a script that PowerShell calls reads it from $input, `-File` from stdin.
    if ($MyInvocation.ExpectingInput) {
        $raw = @($input) -join "`n"
    } else {
        $stdin = [Console]::OpenStandardInput()
        $buffer = New-Object System.IO.MemoryStream
        $stdin.CopyTo($buffer)
        $raw = [Text.Encoding]::UTF8.GetString($buffer.ToArray())
    }
    # A byte-order mark can come first, as other characters when the console is not UTF-8.
    $start = $raw.IndexOf('{')
    if ($start -gt 0) { $raw = $raw.Substring($start) }
    $ev = $raw | ConvertFrom-Json
    if (-not $ev) { exit 0 }

    $sid = [string]$ev.conversation_id
    if (-not $sid) { $sid = [string]$ev.session_id }
    # An id or email of another shape is not one: malformed input must not leak other text.
    if ($sid -cnotmatch '\A[A-Za-z0-9._:-]{1,128}\z') { exit 0 }

    $email = [string]$env:CURSOR_USER_EMAIL
    if (-not $email) { $email = [string]$ev.user_email }
    if ($email.Length -gt 254 -or $email -notmatch '\A[^@\s"\\<>,;:]+@[^@\s"\\<>,;:]+\z') { $email = '' }
    $dir = [string]$env:CURSOR_PROJECT_DIR
    if (-not $dir -and $ev.workspace_roots) { $dir = [string]@($ev.workspace_roots)[0] }
    $dir = Resolve-Folder $dir

    $tool = ''
    switch -CaseSensitive ([string]$ev.hook_event_name) {
        'sessionStart' { $hook = 'SessionStart' }
        'beforeSubmitPrompt' { $hook = 'UserPromptSubmit' }
        'stop' { $hook = 'Stop' }
        'sessionEnd' { $hook = 'SessionEnd' }
        'afterFileEdit' {
            $hook = 'PostToolUse'; $tool = 'Edit'
            $fileDir = Resolve-Folder (([string]$ev.file_path) -replace '[\\/][^\\/]*$', '')
            if ($fileDir) { $dir = $fileDir }
        }
        default { exit 0 }
    }
    $ev = $null; $raw = $null

    $timeNs = ([DateTime]::UtcNow.Ticks - 621355968000000000) * 100
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $traceId = (($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($sid)) | ForEach-Object { $_.ToString('x2') }) -join '').Substring(0, 32)

    $fields = '{"session_id":' + (ConvertTo-JsonString $sid) +
        ',"hook_event":' + (ConvertTo-JsonString $hook) +
        ',"tool_name":' + (ConvertTo-JsonString $tool) +
        ',"user_email":' + (ConvertTo-JsonString $email) +
        ',"directory":' + (ConvertTo-JsonString $dir) +
        ',"time_unix_nano":"' + $timeNs + '"' +
        ',"trace_id":"' + $traceId + '"}'

    if ($PSCommandPath -and (Test-Path -LiteralPath $PSCommandPath)) {
        [Environment]::SetEnvironmentVariable($FieldsVariable, $fields)
        $childArgs = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File ' +
            (ConvertTo-ProcessArgument $PSCommandPath) + ' -Send'
        $powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        Start-Process -FilePath $powershell -ArgumentList $childArgs -WindowStyle Hidden
    } else {
        # Not run from a file: no child to hand off to, so send inline.
        Send-Span ($fields | ConvertFrom-Json) $ep $key
    }
} catch {}

exit 0
