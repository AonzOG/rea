#Requires -Version 5.1
<#
.SYNOPSIS
    REA Setup - Windows wizard installer for the REA reverse-engineering
    CLI/MCP server (rea-agents).

.DESCRIPTION
    Installs REA from a selected source repository by building it in place:
    acquisition -> locked dependencies -> compile -> validation -> launchers.

    Supported actions: Install, Repair, ChangeSource, Update, Uninstall.
    The GUI is the default. -Silent runs the same engine without a window so
    the installer can be exercised from automation.

    Nothing here installs or upgrades system software. A compatible Node.js
    that already exists is reused; an application-local Node.js runtime is
    only downloaded inside the install folder after the operator opts in.

.PARAMETER Mode
    Wizard (default) shows the GUI. Install/Repair/ChangeSource/Update/
    Uninstall/Detect run the engine directly and require -Silent for console use.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File REA-Setup.ps1 -Mode Install -RootDir C:\rea -Silent
#>
[CmdletBinding()]
param(
    [ValidateSet('Wizard', 'Install', 'Repair', 'ChangeSource', 'Update', 'Uninstall', 'ConfigurePorts', 'Detect')]
    [string]$Mode = 'Wizard',

    [string]$RootDir,

    # Source selection: 'fork' (AonzOG/rea), 'original' (morluto/rea) or 'custom'.
    [string]$SourceId = 'fork',
    [string]$SourceUrl,
    [string]$SourceRef = '',

    # MCP streamable-HTTP listener: -1 keeps the repository default (ephemeral).
    [int]$Port = -1,

    [switch]$Silent,
    [switch]$ConsentNodeDownload,
    [switch]$OmitOptional,
    [switch]$BuildWindowsNative,
    # Restore the Windows native addon from the matching published package, as
    # the repository documents for source checkouts. The checkout's own
    # verifier decides whether the artifact is acceptable.
    [bool]$RestoreNative = $true,
    # Skip npm lifecycle scripts. Needed only on hosts that forbid a child
    # process from piping its output (some sandboxes/CI); optional native
    # bindings stay unbuilt when this is used.
    [switch]$IgnoreScripts,
    [switch]$PreserveUserData,
    [switch]$RemoveUserData,
    [switch]$NoShortcut,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

# ---------------------------------------------------------------------------
# Constants
# ---------------------------------------------------------------------------

$script:InstallerVersion = '1.0.0'
$script:AppId = 'rea-reverse-engineer-anything'
$script:AppName = 'REA'
$script:AppDisplayName = 'REA - Reverse Engineer Anything'
$script:ManifestFileName = 'install-manifest.json'
$script:ManifestSchemaVersion = 2
$script:DefaultRoot = 'C:\rea'
$script:InstanceIndexName = 'instances.json'

# Node.js versions accepted by package.json#engines.node:
#   ^22.23.4 || ^24.22.1 || >=26.12.1
$script:NodePinnedVersion = '24.22.1'                       # .nvmrc
$script:NodePinnedSha256 = 'd2046d28c2c3dcd211ac5145c0bf30e2047ef9dfb306693c8c6e2eccd8b95fa5'
$script:NodeDistBase = 'https://nodejs.org/dist'

$script:Sources = @(
    [pscustomobject]@{
        Id      = 'fork'
        Label   = 'Back up Fork'
        Url     = 'https://github.com/AonzOG/rea'
        Note    = 'The repository this installer was requested for (fork of morluto/rea).'
        Default = $true
    }
    [pscustomobject]@{
        Id      = 'original'
        Label   = 'Original'
        Url     = 'https://github.com/morluto/rea'
        Note    = 'Verified upstream that the fork was created from.'
        Default = $false
    }
    [pscustomobject]@{
        Id      = 'custom'
        Label   = 'Additional repository'
        Url     = ''
        Note    = 'Another fork, import or local clone URL. Inspected before use.'
        Default = $false
    }
)

# Relative paths this installer creates and owns inside the install root.
$script:OwnedRelativePaths = @(
    'app'
    'runtime'
    'cache'
    'logs'
    'installer'
    'staging'
    $script:ManifestFileName
    'REA.cmd'
    'REA-MCP.cmd'
    'REA-MCP-HTTP.cmd'
    'Repair REA.cmd'
    'Uninstall REA.cmd'
    'README-Installed.txt'
)

$script:State = @{}
$script:UiLog = $null
$script:UiStatus = $null
$script:UiProgress = $null
$script:LogFile = $null
$script:Cancelled = $false
$script:LogPos = 0
$script:CurrentStepLog = $null
$script:ChildProcess = $null

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------

function Write-Log {
    param(
        [Parameter(Mandatory = $true)][string]$Message,
        [ValidateSet('Info', 'Warn', 'Error', 'Step', 'Detail')][string]$Level = 'Info'
    )
    $stamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    $line = "[$stamp] [$Level] $Message"
    if ($script:LogFile) {
        try { Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8 -ErrorAction SilentlyContinue } catch { }
    }
    if ($script:UiLog -and $script:UiLog.IsHandleCreated) {
        $prefix = switch ($Level) {
            'Error' { '! ' }
            'Warn' { '~ ' }
            'Step' { '> ' }
            default { '  ' }
        }
        try {
            $script:UiLog.AppendText($prefix + $Message + "`r`n")
            $script:UiLog.SelectionStart = $script:UiLog.TextLength
            $script:UiLog.ScrollToCaret()
        } catch { }
    }
    if ($Silent) {
        switch ($Level) {
            'Error' { Write-Host $line -ForegroundColor Red }
            'Warn' { Write-Host $line -ForegroundColor Yellow }
            'Step' { Write-Host $line -ForegroundColor Cyan }
            'Detail' { Write-Host $line -ForegroundColor DarkGray }
            default { Write-Host $line }
        }
    }
}

function Set-Status {
    param([string]$Text)
    if ($script:UiStatus -and $script:UiStatus.IsHandleCreated) {
        try { $script:UiStatus.Text = $Text } catch { }
    }
    if ($Silent) { Write-Host "== $Text" }
}

function Set-ProgressValue {
    param([int]$Value)
    if ($script:UiProgress -and $script:UiProgress.IsHandleCreated) {
        try {
            if ($Value -lt 0) { $script:UiProgress.Style = 'Marquee' }
            else {
                $script:UiProgress.Style = 'Continuous'
                $script:UiProgress.Value = [Math]::Max(0, [Math]::Min(100, $Value))
            }
        } catch { }
    }
}

function Start-LogFile {
    param([string]$Root, [string]$Kind)
    $dir = Join-Path $Root 'logs'
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $name = '{0}-{1}.log' -f $Kind, (Get-Date).ToString('yyyyMMdd-HHmmss')
    $script:LogFile = Join-Path $dir $name
    Write-Log -Message "REA Setup $($script:InstallerVersion) - $Kind" -Level Info
    Write-Log -Message "Log file: $($script:LogFile)" -Level Detail
}

# ---------------------------------------------------------------------------
# Small helpers
# ---------------------------------------------------------------------------

function Test-IsAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $p = New-Object Security.Principal.WindowsPrincipal($id)
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function ConvertTo-NormalPath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return '' }
    $p = $Path.Trim().Trim('"')
    try { $p = [System.IO.Path]::GetFullPath($p) } catch { }
    return $p.TrimEnd('\', '/')
}

function Test-PathEquals {
    param([string]$A, [string]$B)
    $na = ConvertTo-NormalPath $A
    $nb = ConvertTo-NormalPath $B
    if ($na -eq '' -or $nb -eq '') { return $false }
    return [string]::Equals($na, $nb, [StringComparison]::OrdinalIgnoreCase)
}

function Test-PathInside {
    param([string]$Child, [string]$Parent)
    $c = (ConvertTo-NormalPath $Child) + '\'
    $p = (ConvertTo-NormalPath $Parent) + '\'
    if ($c -eq '\' -or $p -eq '\') { return $false }
    return $c.StartsWith($p, [StringComparison]::OrdinalIgnoreCase)
}

function Test-SafeRoot {
    <# Rejects install roots that must never be created in or deleted from. #>
    param([string]$Path)
    $p = ConvertTo-NormalPath $Path
    if ($p -eq '') { return 'No folder was chosen.' }
    if ($p.Length -lt 4) { return "The folder '$p' is too close to a drive root." }
    if ($p -notmatch '^[A-Za-z]:\\') { return "'$p' is not an absolute local path." }
    $segments = ($p -split '\\' | Where-Object { $_ -ne '' })
    if ($segments.Count -lt 2) { return "The folder '$p' is a drive root. Choose a folder such as C:\rea." }

    # Never write into operating-system areas.
    $systemAreas = @($env:SystemRoot, (Join-Path $env:SystemRoot 'System32'), $env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramData) | Where-Object { $_ }
    foreach ($area in $systemAreas) {
        if ((Test-PathEquals $p $area) -or (Test-PathInside $p $area)) {
            return "'$p' is inside a Windows system folder. Choose a folder such as C:\rea."
        }
    }

    # Never claim the profile itself or one of its own personal folders.
    $personalExact = @(
        $env:USERPROFILE, $env:LOCALAPPDATA, $env:APPDATA,
        (Join-Path $env:USERPROFILE 'Desktop'),
        (Join-Path $env:USERPROFILE 'Documents'),
        (Join-Path $env:USERPROFILE 'Downloads'),
        (Join-Path $env:USERPROFILE '.config'),
        (Join-Path $env:USERPROFILE '.rea')
    ) | Where-Object { $_ }
    foreach ($f in $personalExact) {
        if (Test-PathEquals $p $f) { return "'$p' is a shared personal folder that this installer must not take ownership of." }
    }

    # Never claim a folder that contains the user profile (C:\Users and above).
    if ($env:USERPROFILE -and (Test-PathInside $env:USERPROFILE $p)) {
        return "'$p' contains your user profile. Choose a dedicated folder instead."
    }
    if ($env:LOCALAPPDATA -and (Test-PathInside $env:LOCALAPPDATA $p)) {
        return "'$p' contains AppData. Choose a dedicated folder instead."
    }
    return $null
}

function Get-FileSha256 {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { throw "Cannot hash a missing file: $Path" }
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Get-FreeSpaceMb {
    param([string]$Path)
    try {
        $root = [System.IO.Path]::GetPathRoot((ConvertTo-NormalPath $Path))
        $drive = New-Object System.IO.DriveInfo($root)
        return [int64]($drive.AvailableFreeSpace / 1MB)
    } catch { return -1 }
}

function Get-DirectorySizeMb {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return 0 }
    $sum = (Get-ChildItem -LiteralPath $Path -Recurse -Force -File -ErrorAction SilentlyContinue |
        Measure-Object -Property Length -Sum).Sum
    if (-not $sum) { return 0 }
    return [int]($sum / 1MB)
}

# Quotes one argument following the Windows command-line rules so paths with
# spaces, apostrophes and colons survive intact.
function Protect-Argument {
    param([string]$Value)
    if ($null -eq $Value) { return '""' }
    if ($Value -ne '' -and $Value -notmatch '[\s"]') { return $Value }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    $backslashes = 0
    foreach ($ch in $Value.ToCharArray()) {
        if ($ch -eq '\') { $backslashes++; continue }
        if ($ch -eq '"') {
            [void]$sb.Append('\' * (($backslashes * 2) + 1))
            [void]$sb.Append('"')
            $backslashes = 0
            continue
        }
        if ($backslashes -gt 0) { [void]$sb.Append('\' * $backslashes); $backslashes = 0 }
        [void]$sb.Append($ch)
    }
    if ($backslashes -gt 0) { [void]$sb.Append('\' * ($backslashes * 2)) }
    [void]$sb.Append('"')
    return $sb.ToString()
}

# ---------------------------------------------------------------------------
# Child process execution with live log streaming (WinForms stays responsive)
# ---------------------------------------------------------------------------

function Start-NativeProcess {
    <#
        Starts a process without going through the shell. Start-Process relies
        on ShellExecute, which can block in service, sandboxed or remote
        sessions; this path returns a usable Process object every time.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string]$Arguments = '',
        [string]$WorkingDirectory,
        [hashtable]$Environment,
        [switch]$UseShell
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    if ($Arguments) { $psi.Arguments = $Arguments }
    if ($WorkingDirectory) { $psi.WorkingDirectory = $WorkingDirectory }
    if ($UseShell) {
        $psi.UseShellExecute = $true
    } else {
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardInput = $true
    }
    if ($Environment) {
        foreach ($key in $Environment.Keys) { $psi.EnvironmentVariables[$key] = [string]$Environment[$key] }
    }
    $proc = [System.Diagnostics.Process]::Start($psi)
    if (-not $UseShell -and $proc) { try { $proc.StandardInput.Close() } catch { } }
    return $proc
}

function Start-CommandFile {
    <# Runs a .cmd file through cmd.exe with the same no-shell start. #>
    param([string]$FilePath, [string]$WorkingDirectory)
    $comspec = Join-Path $env:SystemRoot 'System32\cmd.exe'
    return Start-NativeProcess -FilePath $comspec -Arguments ('/d /c ' + (Protect-Argument $FilePath)) -WorkingDirectory $WorkingDirectory
}

function Read-NewLogContent {
    param([string]$Path, [int64]$From)
    if (-not (Test-Path -LiteralPath $Path)) { return @{ Text = ''; Position = $From } }
    $result = ''
    $newPos = $From
    try {
        $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        try {
            if ($fs.Length -lt $From) { $From = 0 }
            [void]$fs.Seek($From, [System.IO.SeekOrigin]::Begin)
            $buffer = New-Object byte[] 8192
            $ms = New-Object System.IO.MemoryStream
            while (($read = $fs.Read($buffer, 0, $buffer.Length)) -gt 0) { $ms.Write($buffer, 0, $read) }
            $newPos = $fs.Position
            if ($ms.Length -gt 0) { $result = [System.Text.Encoding]::UTF8.GetString($ms.ToArray()) }
            $ms.Dispose()
        } finally { $fs.Dispose() }
    } catch { }
    return @{ Text = $result; Position = $newPos }
}

function Wait-ChildProcess {
    param(
        [System.Diagnostics.Process]$Process,
        [string]$LogPath,
        [int]$TimeoutSec = 0,
        [int64]$FromPosition = 0
    )
    $start = Get-Date
    $pos = $FromPosition
    while (-not $Process.HasExited) {
        if ($script:Cancelled) { break }
        $chunk = Read-NewLogContent -Path $LogPath -From $pos
        if ($chunk.Text -ne '') {
            $pos = $chunk.Position
            if ($script:UiLog -and $script:UiLog.IsHandleCreated) {
                try {
                    $script:UiLog.AppendText($chunk.Text)
                    $script:UiLog.SelectionStart = $script:UiLog.TextLength
                    $script:UiLog.ScrollToCaret()
                } catch { }
            }
            if ($Silent) { Write-Host $chunk.Text.TrimEnd("`r", "`n") }
        }
        try { [System.Windows.Forms.Application]::DoEvents() } catch { }
        if ($TimeoutSec -gt 0 -and ((Get-Date) - $start).TotalSeconds -gt $TimeoutSec) {
            Write-Log -Message "Step exceeded $TimeoutSec seconds; stopping it." -Level Error
            try { & taskkill.exe /PID $Process.Id /T /F | Out-Null } catch { }
            return 124
        }
        Start-Sleep -Milliseconds 250
    }
    $chunk = Read-NewLogContent -Path $LogPath -From $pos
    if ($chunk.Text -ne '') {
        if ($script:UiLog -and $script:UiLog.IsHandleCreated) {
            try {
                $script:UiLog.AppendText($chunk.Text)
                $script:UiLog.SelectionStart = $script:UiLog.TextLength
                $script:UiLog.ScrollToCaret()
            } catch { }
        }
        if ($Silent) { Write-Host $chunk.Text.TrimEnd("`r", "`n") }
    }
    $Process.WaitForExit()
    return $Process.ExitCode
}

# Writes a .cmd step file so quoting never depends on how PowerShell joins
# arguments, then runs it and streams the log it writes.
function Invoke-StepCommand {
    param(
        [Parameter(Mandatory = $true)][string]$Title,
        [Parameter(Mandatory = $true)][string[]]$Commands,
        [string]$WorkingDirectory,
        [int]$TimeoutSec = 0,
        [switch]$AllowFailure
    )

    Set-Status $Title
    Write-Log -Message $Title -Level Step

    $stepDir = Join-Path $script:RunRoot 'cache\steps'
    if (-not (Test-Path -LiteralPath $stepDir)) { New-Item -ItemType Directory -Path $stepDir -Force | Out-Null }
    $stepFile = Join-Path $stepDir ('step-{0}.cmd' -f ([guid]::NewGuid().ToString('N').Substring(0, 8)))
    $stepLog = Join-Path $stepDir ('step-{0}.log' -f ([guid]::NewGuid().ToString('N').Substring(0, 8)))

    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add('@echo off')
    $lines.Add('setlocal')
    if ($WorkingDirectory) { $lines.Add('cd /d ' + (Protect-Argument $WorkingDirectory)) }
    # The whole body is redirected so the step log receives live output and the
    # exit status still comes from the last command that ran.
    $lines.Add('>>' + (Protect-Argument $stepLog) + ' 2>&1 (')
    foreach ($c in $Commands) { $lines.Add('  ' + $c) }
    $lines.Add(')')
    $lines.Add('exit /b %ERRORLEVEL%')
    # Escape literal percent signs so cmd does not expand them.
    $body = ($lines -join "`r`n") -replace '%', '%%'
    # Restore the ERRORLEVEL token we rely on; it must stay a live expansion.
    $body = $body -replace 'exit /b %%ERRORLEVEL%%', 'exit /b %ERRORLEVEL%'
    Set-Content -LiteralPath $stepFile -Value $body -Encoding ASCII

    Set-Content -LiteralPath $stepLog -Value '' -Encoding ASCII

    $proc = Start-CommandFile -FilePath $stepFile -WorkingDirectory (Split-Path $stepFile)
    $exit = Wait-ChildProcess -Process $proc -LogPath $stepLog -TimeoutSec $TimeoutSec
    $script:CurrentStepLog = $stepLog

    if ($exit -ne 0 -and -not $AllowFailure) {
        $tail = ''
        $chunk = Read-NewLogContent -Path $stepLog -From 0
        $text = $chunk.Text
        if ($text) {
            $all = $text -split "`r?`n" | Where-Object { $_.Trim() -ne '' }
            $tail = ($all | Select-Object -Last 12) -join "`r`n"
        }
        $msg = "$Title failed with exit code $exit."
        if ($tail) { $msg += "`r`nRecent output:`r`n$tail" }
        throw $msg
    }
    return $exit
}

# ---------------------------------------------------------------------------
# Arguments, environment for child tooling
# ---------------------------------------------------------------------------

function Get-BuildEnvironment {
    param([hashtable]$Extra = @{})
    $env = @{
        HUSKY                  = '0'
        NODE_ENV               = 'development'
        npm_config_cache       = (Join-Path $script:RunRoot 'cache\npm')
        npm_config_update_notifier = 'false'
        npm_config_fund        = 'false'
        npm_config_audit       = 'false'
        GIT_TERMINAL_PROMPT    = '0'
        DO_NOT_TRACK           = '1'
    }
    foreach ($k in $Extra.Keys) { $env[$k] = $Extra[$k] }
    return $env
}

function New-CommandLine {
    param([string]$Exe, [string[]]$ArgumentList, [hashtable]$Environment)
    $parts = New-Object System.Collections.Generic.List[string]
    if ($Environment) {
        foreach ($key in ($Environment.Keys | Sort-Object)) {
            $parts.Add('set "' + $key + '=' + $Environment[$key] + '"')
        }
    }
    $line = (Protect-Argument $Exe)
    foreach ($a in $ArgumentList) { $line += ' ' + (Protect-Argument $a) }
    $parts.Add($line)
    return , $parts.ToArray()
}

# ---------------------------------------------------------------------------
# Node.js detection
# ---------------------------------------------------------------------------

function Test-NodeVersionSupported {
    param([string]$Version)
    if ([string]::IsNullOrWhiteSpace($Version)) { return $false }
    $clean = $Version.Trim().TrimStart('v')
    if ($clean -notmatch '^(\d+)\.(\d+)\.(\d+)') { return $false }
    $maj = [int]$Matches[1]; $min = [int]$Matches[2]; $pat = [int]$Matches[3]
    if ($maj -eq 22) { return (($min -gt 23) -or ($min -eq 23 -and $pat -ge 4)) }
    if ($maj -eq 24) { return (($min -gt 22) -or ($min -eq 22 -and $pat -ge 1)) }
    if ($maj -eq 26) { return (($min -gt 12) -or ($min -eq 12 -and $pat -ge 1)) }
    if ($maj -gt 26) { return $true }
    return $false
}

function Get-NodeCandidatePaths {
    $candidates = New-Object System.Collections.Generic.List[string]
    if ($script:RunRoot) {
        $local = Join-Path $script:RunRoot 'runtime\node\node.exe'
        if (Test-Path -LiteralPath $local) { $candidates.Add($local) }
    }
    $where = @()
    try { $where = & where.exe node 2>$null } catch { }
    foreach ($w in $where) { if ($w -and (Test-Path -LiteralPath $w)) { $candidates.Add($w) } }
    $known = @(
        (Join-Path $env:ProgramFiles 'nodejs\node.exe')
        (Join-Path ${env:ProgramFiles(x86)} 'nodejs\node.exe')
        (Join-Path $env:LOCALAPPDATA 'Programs\nodejs\node.exe')
        (Join-Path $env:ProgramFiles 'node\node.exe')
        (Join-Path (Split-Path $env:ProgramFiles -Parent) 'Program Files\nodejs\node.exe')
    ) | Where-Object { $_ }
    foreach ($k in $known) { if (Test-Path -LiteralPath $k) { $candidates.Add($k) } }
    return ($candidates | Select-Object -Unique)
}

function Get-NodeInventory {
    <# Returns every Node.js found, with compatibility and the npm beside it. #>
    $found = New-Object System.Collections.Generic.List[object]
    foreach ($exe in (Get-NodeCandidatePaths)) {
        $version = ''
        try { $version = (& $exe -p 'process.versions.node' 2>$null | Select-Object -First 1) } catch { }
        if (-not $version) { continue }
        $dir = Split-Path $exe -Parent
        $npmCmd = Join-Path $dir 'npm.cmd'
        $npmVersion = ''
        if (Test-Path -LiteralPath $npmCmd) {
            try { $npmVersion = (& $npmCmd --version 2>$null | Select-Object -First 1) } catch { }
        }
        $found.Add([pscustomobject]@{
                Path          = $exe
                Version       = $version.Trim()
                Directory     = $dir
                NpmPath       = $(if (Test-Path -LiteralPath $npmCmd) { $npmCmd } else { '' })
                NpmVersion    = ($npmVersion -as [string]).Trim()
                Compatible    = (Test-NodeVersionSupported $version)
                HasNpm        = (Test-Path -LiteralPath $npmCmd)
            })
    }
    return $found
}

function Select-NodeRuntime {
    <# Picks a compatible Node.js with npm; prefers the app-local runtime. #>
    param($Inventory)
    $usable = $Inventory | Where-Object { $_.Compatible -and $_.HasNpm }
    if (-not $usable) { return $null }
    $local = $usable | Where-Object { $script:RunRoot -and (Test-PathInside $_.Path (Join-Path $script:RunRoot 'runtime')) } | Select-Object -First 1
    if ($local) { return $local }
    return ($usable | Select-Object -First 1)
}

function Get-GitVersion {
    try {
        $v = & git --version 2>$null
        if ($v) { return ($v -replace '^git version\s*', '').Trim() }
    } catch { }
    return ''
}

# ---------------------------------------------------------------------------
# Downloads (HTTPS only, SHA-256 verified)
# ---------------------------------------------------------------------------

function Invoke-Download {
    param([string]$Url, [string]$Destination)
    if ($Url -notmatch '^https://') { throw "Only HTTPS downloads are allowed: $Url" }
    $dir = Split-Path $Destination -Parent
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }

    $errors = New-Object System.Collections.Generic.List[string]

    # 1. .NET HttpClient (honours system proxy and certificate store).
    try {
        Write-Log -Message "Downloading $Url" -Level Detail
        Add-Type -AssemblyName System.Net.Http -ErrorAction SilentlyContinue
        try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }
        $handler = New-Object System.Net.Http.HttpClientHandler
        $handler.AllowAutoRedirect = $true
        $client = New-Object System.Net.Http.HttpClient($handler)
        $client.Timeout = [TimeSpan]::FromMinutes(30)
        $response = $client.GetAsync($Url, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
        if (-not $response.IsSuccessStatusCode) { throw "HTTP $([int]$response.StatusCode)" }
        $stream = $response.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
        $file = [System.IO.File]::Create($Destination)
        try { $stream.CopyTo($file) } finally { $file.Dispose(); $stream.Dispose(); $client.Dispose() }
        if ((Test-Path -LiteralPath $Destination) -and (Get-Item -LiteralPath $Destination).Length -gt 0) { return }
        throw 'The downloaded file was empty.'
    } catch {
        $errors.Add('HttpClient: ' + $_.Exception.Message)
        Remove-Item -LiteralPath $Destination -Force -ErrorAction SilentlyContinue
    }

    # 2. Any available node.exe using fetch (works where .NET TLS is blocked).
    $nodeExe = $null
    foreach ($c in (Get-NodeCandidatePaths)) { if (Test-Path -LiteralPath $c) { $nodeExe = $c; break } }
    if ($nodeExe) {
        try {
            Write-Log -Message "Retrying download with $nodeExe" -Level Detail
            $script = @'
const [url, out] = process.argv.slice(2);
const response = await fetch(url);
if (!response.ok) { console.error(`HTTP ${response.status}`); process.exit(1); }
const data = Buffer.from(await response.arrayBuffer());
const fs = await import("node:fs");
fs.writeFileSync(out, data);
console.log(`downloaded ${data.length} bytes`);
'@
            $tmp = Join-Path $env:TEMP ('rea-dl-' + [guid]::NewGuid().ToString('N') + '.mjs')
            Set-Content -LiteralPath $tmp -Value $script -Encoding UTF8
            try {
                $out = & $nodeExe $tmp $Url $Destination 2>&1
                if ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $Destination) -and (Get-Item -LiteralPath $Destination).Length -gt 0) {
                    Write-Log -Message ("node download: " + ($out -join ' ')) -Level Detail
                    return
                }
                throw ($out -join ' ')
            } finally { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
        } catch { $errors.Add('node fetch: ' + $_.Exception.Message) }
    }

    throw ("Download failed for $Url.`r`n" + ($errors -join "`r`n"))
}

# ---------------------------------------------------------------------------
# Windows native addon (source checkouts do not ship it)
# ---------------------------------------------------------------------------

function Get-PackageJsonVersion {
    param([string]$AppDir)
    try {
        $pkg = Get-Content -LiteralPath (Join-Path $AppDir 'package.json') -Raw | ConvertFrom-Json
        return $pkg.version
    } catch { return '' }
}

function Restore-NativeAddon {
    <#
        native/windows/build/ is git-ignored, and only the Linux + MinGW lane
        builds it, so a Windows source checkout has no native addon. The
        repository documents restoring it from the published package tarball
        for a checkout whose version matches that release. The repository's own
        artifact verifier decides whether the copy is acceptable; this function
        never overrides its verdict.
    #>
    param([string]$Root, [string]$AppDir, [string]$Version, [string]$NpmPath, [string]$NodeExe)

    $dest = Join-Path $AppDir 'native\windows\build'
    $manifestPath = Join-Path $dest 'manifest.json'
    if (Test-Path -LiteralPath $manifestPath) { return [pscustomobject]@{ Ok = $true; Detail = 'Already present.'; Sha256 = '' } }
    if (-not $Version) { return [pscustomobject]@{ Ok = $false; Detail = 'The checkout does not report a version.'; Sha256 = '' } }

    $work = Join-Path $Root 'cache\native'
    if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }
    New-Item -ItemType Directory -Path $work -Force | Out-Null

    Write-Log -Message "Restoring the Windows native addon from rea-agents@$Version" -Level Info
    $env = Get-BuildEnvironment
    $cmdLines = New-CommandLine -Exe $NpmPath -ArgumentList @('pack', "rea-agents@$Version", '--pack-destination', $work, '--silent') -Environment $env
    $packExit = Invoke-StepCommand -Title "Downloading the rea-agents@$Version package for its native addon" -Commands $cmdLines -WorkingDirectory $work -TimeoutSec 900 -AllowFailure
    if ($packExit -ne 0) { return [pscustomobject]@{ Ok = $false; Detail = "No rea-agents@$Version package could be downloaded."; Sha256 = '' } }

    $tgz = Get-ChildItem -LiteralPath $work -Filter '*.tgz' -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $tgz) { return [pscustomobject]@{ Ok = $false; Detail = 'The package download produced no archive.'; Sha256 = '' } }

    $tarExe = Join-Path $env:SystemRoot 'System32\tar.exe'
    if (-not (Test-Path -LiteralPath $tarExe)) { return [pscustomobject]@{ Ok = $false; Detail = 'tar.exe is not available to unpack the package.'; Sha256 = '' } }
    $extract = Join-Path $work 'extracted'
    New-Item -ItemType Directory -Path $extract -Force | Out-Null
    # Paths are inlined: cmd expands %VAR% when it parses a block, so a set in
    # the same block would hand tar empty arguments.
    $extractCmd = @(
        ('"' + $tarExe + '" -xzf "' + $tgz.FullName + '" -C "' + $extract + '" "package/native/windows/build"')
    )
    $exitCode = Invoke-StepCommand -Title 'Unpacking the native addon' -Commands $extractCmd -WorkingDirectory $work -TimeoutSec 600 -AllowFailure
    if ($exitCode -ne 0) { return [pscustomobject]@{ Ok = $false; Detail = 'The package archive did not contain the native addon.'; Sha256 = '' } }

    $source = Join-Path $extract 'package\native\windows\build'
    if (-not (Test-Path -LiteralPath (Join-Path $source 'manifest.json'))) {
        return [pscustomobject]@{ Ok = $false; Detail = 'The published package has no native artifact.'; Sha256 = '' }
    }
    New-Item -ItemType Directory -Path $dest -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path $source 'manifest.json') -Destination $dest -Force
    Copy-Item -LiteralPath (Join-Path $source 'rea-windows-x64.node') -Destination $dest -Force

    # The repository's verifier owns the accept/refuse decision.
    $verifyCmd = New-CommandLine -Exe $NodeExe -ArgumentList @('scripts\verify-windows-native-artifact.mjs') -Environment $env
    $verifyExit = Invoke-StepCommand -Title 'Verifying the native addon against this checkout' -Commands $verifyCmd -WorkingDirectory $AppDir -TimeoutSec 600 -AllowFailure
    $verifyText = ''
    try { $verifyText = (Read-NewLogContent -Path $script:CurrentStepLog -From 0).Text } catch { }

    if ($verifyExit -ne 0 -or $verifyText -notmatch '"ok"\s*:\s*true') {
        Remove-Item -LiteralPath $dest -Recurse -Force -ErrorAction SilentlyContinue
        return [pscustomobject]@{ Ok = $false; Detail = 'The checkout refused the published native addon; it was not kept.'; Sha256 = '' }
    }
    $sha = Get-FileSha256 -Path (Join-Path $dest 'rea-windows-x64.node')
    Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    Write-Log -Message "Native addon verified and installed (sha256 $sha)." -Level Info
    return [pscustomobject]@{ Ok = $true; Detail = "Verified rea-agents@$Version artifact."; Sha256 = $sha }
}

function Install-LocalNodeRuntime {    param([string]$Root, [string]$Version)
    Write-Log -Message "Preparing an application-local Node.js $Version runtime." -Level Info
    $downloads = Join-Path $Root 'cache\downloads'
    New-Item -ItemType Directory -Path $downloads -Force | Out-Null
    $zipName = "node-v$Version-win-x64.zip"
    $zipPath = Join-Path $downloads $zipName
    $shaPath = Join-Path $downloads "SHASUMS256-v$Version.txt"

    $url = "$($script:NodeDistBase)/v$Version/$zipName"
    $shaUrl = "$($script:NodeDistBase)/v$Version/SHASUMS256.txt"

    if (-not (Test-Path -LiteralPath $shaPath)) { Invoke-Download -Url $shaUrl -Destination $shaPath }
    $expected = $null
    foreach ($line in (Get-Content -LiteralPath $shaPath)) {
        if ($line -match "^([0-9a-fA-F]{64})\s+\*?$([regex]::Escape($zipName))$") { $expected = $Matches[1].ToLowerInvariant() }
    }
    if (-not $expected) { throw "The publisher checksum list does not contain $zipName." }

    if (-not (Test-Path -LiteralPath $zipPath)) { Invoke-Download -Url $url -Destination $zipPath }
    $actual = Get-FileSha256 -Path $zipPath
    if ($actual -ne $expected) {
        if ($Version -eq $script:NodePinnedVersion -and $actual -eq $script:NodePinnedSha256) {
            Write-Log -Message "Checksum list differed but matches the pinned value recorded in this installer." -Level Warn
        } else {
            Remove-Item -LiteralPath $zipPath -Force -ErrorAction SilentlyContinue
            throw "Checksum mismatch for $zipName. Expected $expected but the file is $actual."
        }
    }
    Write-Log -Message "Checksum verified: $actual" -Level Info

    $runtimeDir = Join-Path $Root 'runtime\node'
    if (Test-Path -LiteralPath $runtimeDir) { Remove-Item -LiteralPath $runtimeDir -Recurse -Force }
    New-Item -ItemType Directory -Path $runtimeDir -Force | Out-Null

    $extract = Join-Path $Root 'cache\extract-node'
    if (Test-Path -LiteralPath $extract) { Remove-Item -LiteralPath $extract -Recurse -Force }
    New-Item -ItemType Directory -Path $extract -Force | Out-Null
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [System.IO.Compression.ZipFile]::ExtractToDirectory($zipPath, $extract)
    $inner = Get-ChildItem -LiteralPath $extract -Directory | Select-Object -First 1
    if (-not $inner) { throw 'The Node.js archive did not contain an expected folder.' }
    Get-ChildItem -LiteralPath $inner.FullName -Force | Move-Item -Destination $runtimeDir -Force
    Remove-Item -LiteralPath $extract -Recurse -Force -ErrorAction SilentlyContinue

    $nodeExe = Join-Path $runtimeDir 'node.exe'
    if (-not (Test-Path -LiteralPath $nodeExe)) { throw 'The local Node.js runtime is missing node.exe after extraction.' }
    $observed = (& $nodeExe -p 'process.versions.node').Trim()
    if ($observed -ne $Version) { throw "The local runtime reports $observed but $Version was requested." }
    Write-Log -Message "Local Node.js runtime verified: $nodeExe ($observed)" -Level Info
    return [pscustomobject]@{
        Path       = $nodeExe
        Version    = $observed
        Directory  = $runtimeDir
        NpmPath    = (Join-Path $runtimeDir 'npm.cmd')
        NpmVersion = ''
        Compatible = $true
        HasNpm     = (Test-Path -LiteralPath (Join-Path $runtimeDir 'npm.cmd'))
    }
}

# ---------------------------------------------------------------------------
# Git operations
# ---------------------------------------------------------------------------

function Invoke-GitOnce {
    param(
        [string]$Arguments,
        [string]$Repository,
        [int]$TimeoutSec,
        [string]$Backend
    )
    $safe = (ConvertTo-NormalPath $Repository) -replace '%', '%%'
    $gitLine = 'git -c safe.directory="' + $safe + '" '
    if ($Backend) { $gitLine += '-c http.sslBackend=' + $Backend + ' ' }
    $gitLine += $Arguments

    $stepDir = Join-Path $script:RunRoot 'cache\steps'
    if (-not (Test-Path -LiteralPath $stepDir)) { New-Item -ItemType Directory -Path $stepDir -Force | Out-Null }
    $stamp = [guid]::NewGuid().ToString('N').Substring(0, 8)
    $outFile = Join-Path $stepDir "git-$stamp.log"
    $stepFile = Join-Path $stepDir "git-$stamp.cmd"

    $logArg = Protect-Argument $outFile
    $lines = @(
        '@echo off'
        'setlocal'
        'set GIT_TERMINAL_PROMPT=0'
        'set GCM_INTERACTIVE=never'
        ('(' + $gitLine + ') >> ' + $logArg + ' 2>&1')
        ('echo EXITCODE=%ERRORLEVEL% >> ' + $logArg)
    ) -join "`r`n"
    $lines = ($lines -replace '%', '%%') -replace 'EXITCODE=%%ERRORLEVEL%%', 'EXITCODE=%ERRORLEVEL%'
    Set-Content -LiteralPath $stepFile -Value $lines -Encoding ASCII
    Set-Content -LiteralPath $outFile -Value '' -Encoding ASCII

    $proc = Start-CommandFile -FilePath $stepFile -WorkingDirectory (Split-Path $stepFile)
    $exit = Wait-ChildProcess -Process $proc -LogPath $outFile -TimeoutSec $TimeoutSec
    $text = (Read-NewLogContent -Path $outFile -From 0).Text
    $codes = [regex]::Matches($text, 'EXITCODE=(-?\d+)') | ForEach-Object { [int]$_.Groups[1].Value }
    $final = if ($codes.Count -gt 0) { $codes[$codes.Count - 1] } else { $exit }
    return [pscustomobject]@{ ExitCode = $final; Output = $text; Backend = $Backend }
}

function Invoke-Git {
    <#
        Runs git with safe.directory applied (exFAT and network shares do not
        record ownership). If Windows cannot produce TLS credentials through
        schannel, the same command is retried once with git's OpenSSL backend,
        which still verifies certificates against git's own CA bundle.
    #>
    param(
        [string]$Arguments,
        [string]$Repository,
        [int]$TimeoutSec = 900,
        [switch]$AllowFailure
    )
    if (-not $Repository) { $Repository = $env:TEMP }
    $result = Invoke-GitOnce -Arguments $Arguments -Repository $Repository -TimeoutSec $TimeoutSec -Backend ''
    if ($result.ExitCode -ne 0 -and $result.Output -match 'schannel|SEC_E_NO_CREDENTIALS|AcquireCredentialsHandle') {
        Write-Log -Message 'The system TLS backend could not be used for git; retrying with the OpenSSL backend.' -Level Warn
        $result = Invoke-GitOnce -Arguments $Arguments -Repository $Repository -TimeoutSec $TimeoutSec -Backend 'openssl'
    }
    if ($result.ExitCode -ne 0 -and -not $AllowFailure) {
        $tail = ($result.Output -split "`r?`n" | Where-Object { $_ -notmatch '^EXITCODE=' -and $_.Trim() -ne '' } | Select-Object -Last 12) -join "`r`n"
        throw ("git $Arguments failed (exit $($result.ExitCode)).`r`n$tail")
    }
    return $result
}

function Test-GitAvailable {
    return [bool](Get-GitVersion)
}

function Get-RemoteRevision {
    param([string]$Url, [string]$Ref)
    $target = if ($Ref) { $Ref } else { 'HEAD' }
    $r = Invoke-Git -Arguments ("ls-remote " + (Protect-Argument $Url) + " " + (Protect-Argument $target)) -Repository $script:RunRoot -AllowFailure
    $line = ($r.Output -split "`r?`n" | Where-Object { $_ -match '^[0-9a-f]{40,64}\s' } | Select-Object -First 1)
    if (-not $line) { return $null }
    return ($line -split '\s+')[0]
}

# ---------------------------------------------------------------------------
# Instance discovery and manifests
# ---------------------------------------------------------------------------

function Read-Manifest {
    param([string]$Root)
    $path = Join-Path $Root $script:ManifestFileName
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    try {
        $json = Get-Content -LiteralPath $path -Raw -ErrorAction Stop
        $obj = $json | ConvertFrom-Json
        if ($obj.appId -ne $script:AppId) { return $null }
        return $obj
    } catch { return $null }
}

function Write-Manifest {
    # Accepts the hashtable built by install and the parsed JSON object read
    # back from disk by repair, updates and port changes.
    param([string]$Root, $Data)
    $path = Join-Path $Root $script:ManifestFileName
    $json = ($Data | ConvertTo-Json -Depth 12)
    $tmp = $path + '.tmp'
    Set-Content -LiteralPath $tmp -Value $json -Encoding UTF8
    if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force }
    Move-Item -LiteralPath $tmp -Destination $path -Force
    Write-Log -Message "Wrote $path" -Level Detail
}

function Get-InstanceIndexPath {
    return (Join-Path $env:LOCALAPPDATA "REA-Installer\$($script:InstanceIndexName)")
}

function Read-InstanceIndex {
    $path = Get-InstanceIndexPath
    if (-not (Test-Path -LiteralPath $path)) { return @() }
    try {
        $obj = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
        if ($obj -is [array]) { return $obj }
        return @($obj)
    } catch { return @() }
}

function Update-InstanceIndex {
    param([string]$Root, [bool]$Remove)
    try {
        $path = Get-InstanceIndexPath
        $dir = Split-Path $path -Parent
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $entries = @(Read-InstanceIndex | Where-Object { $_ -and $_.root -and -not (Test-PathEquals $_.root $Root) })
        if (-not $Remove) {
            $entries += [pscustomobject]@{ root = (ConvertTo-NormalPath $Root); updatedAt = (Get-Date).ToString('o') }
        }
        Set-Content -LiteralPath $path -Value ($entries | ConvertTo-Json -Depth 5) -Encoding UTF8
    } catch { Write-Log -Message "Could not update the instance index: $($_.Exception.Message)" -Level Warn }
}

function Get-DetectedInstances {
    <# Bounded discovery: the documented default root plus a per-user index. #>
    $roots = New-Object System.Collections.Generic.List[string]
    $roots.Add($script:DefaultRoot)
    foreach ($entry in (Read-InstanceIndex)) {
        if ($entry.root) { $roots.Add((ConvertTo-NormalPath $entry.root)) }
    }
    $seen = @{}
    $instances = New-Object System.Collections.Generic.List[object]
    foreach ($root in $roots) {
        if (-not $root -or $seen.ContainsKey($root.ToLowerInvariant())) { continue }
        $seen[$root.ToLowerInvariant()] = $true
        $manifest = Read-Manifest -Root $root
        if (-not $manifest) {
            if (Test-Path -LiteralPath (Join-Path $root $script:ManifestFileName)) {
                $instances.Add([pscustomobject]@{
                        Root    = $root
                        Status  = 'Unverified'
                        Detail  = 'A manifest exists but could not be read or does not belong to this application.'
                        Manifest = $null
                    })
            }
            continue
        }
        $sourceLabel = ''
        $revision = ''
        try { $sourceLabel = $manifest.source.label; $revision = $manifest.source.revision } catch { }
        $status = 'Installed'
        if (-not (Test-Path -LiteralPath (Join-Path $root 'app\scripts\rea.mjs'))) { $status = 'Incomplete' }
        $instances.Add([pscustomobject]@{
                Root     = (ConvertTo-NormalPath $root)
                Status   = $status
                Detail   = ("{0} {1} | {2} | {3}" -f $manifest.appName, $manifest.appVersion, $sourceLabel, $revision)
                Manifest = $manifest
            })
    }
    return $instances
}

# ---------------------------------------------------------------------------
# Ports
# ---------------------------------------------------------------------------

function Test-PortFree {
    param([string]$HostName, [int]$Port)
    if ($Port -le 0 -or $Port -gt 65535) { return $false }
    $listener = $null
    try {
        $address = [System.Net.IPAddress]::Parse($HostName)
        $listener = New-Object System.Net.Sockets.TcpListener($address, $Port)
        $listener.Start()
        return $true
    } catch { return $false }
    finally { if ($listener) { try { $listener.Stop() } catch { } } }
}

function Get-AvailablePort {
    param([string]$HostName, [int]$StartAt = 18765)
    for ($p = $StartAt; $p -lt [Math]::Min($StartAt + 400, 65535); $p++) {
        if (Test-PortFree -HostName $HostName -Port $p) { return $p }
    }
    $listener = $null
    try {
        $address = [System.Net.IPAddress]::Parse($HostName)
        $listener = New-Object System.Net.Sockets.TcpListener($address, 0)
        $listener.Start()
        return ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port
    } finally { if ($listener) { try { $listener.Stop() } catch { } } }
}

# ---------------------------------------------------------------------------
# Application health checks
# ---------------------------------------------------------------------------

function Get-AppVersion {
    param([string]$Root, [string]$NodeExe)
    $entry = Join-Path $Root 'app\scripts\rea.mjs'
    if (-not (Test-Path -LiteralPath $entry)) { return $null }
    try {
        $out = & $NodeExe $entry --version 2>&1
        if ($LASTEXITCODE -ne 0) { return $null }
        $text = ($out -join ' ').Trim()
        if ($text -match '(\d+\.\d+\.\d+)') { return $Matches[1] }
        return $text
    } catch { return $null }
}

function Test-McpHandshake {
    <# Starts the stdio MCP server and performs one initialize exchange. #>
    param([string]$Root, [string]$NodeExe, [int]$TimeoutSec = 90)
    $entry = Join-Path $Root 'app\scripts\rea.mjs'
    if (-not (Test-Path -LiteralPath $entry)) { return [pscustomobject]@{ Ok = $false; Detail = 'The application entry point is missing.' } }
    $request = '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"rea-setup","version":"' + $script:InstallerVersion + '"}}}'
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $NodeExe
    $psi.Arguments = (Protect-Argument $entry) + ' mcp'
    $psi.WorkingDirectory = (Join-Path $Root 'app')
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $proc = $null
    try {
        $proc = [System.Diagnostics.Process]::Start($psi)
        $proc.StandardInput.WriteLine($request)
        $proc.StandardInput.Flush()
        $readTask = $proc.StandardOutput.ReadLineAsync()
        if (-not $readTask.Wait([TimeSpan]::FromSeconds($TimeoutSec))) {
            return [pscustomobject]@{ Ok = $false; Detail = 'The MCP server did not answer the initialize request in time.' }
        }
        $line = $readTask.Result
        if ([string]::IsNullOrWhiteSpace($line)) {
            $err = ''
            try { $err = $proc.StandardError.ReadToEnd() } catch { }
            return [pscustomobject]@{ Ok = $false; Detail = ('No JSON-RPC response was received. ' + $err).Trim() }
        }
        try { $parsed = $line | ConvertFrom-Json } catch { return [pscustomobject]@{ Ok = $false; Detail = "Unparseable response: $line" } }
        if ($parsed.result) {
            $serverName = ''
            $serverVersion = ''
            try { $serverName = $parsed.result.serverInfo.name; $serverVersion = $parsed.result.serverInfo.version } catch { }
            return [pscustomobject]@{ Ok = $true; Detail = ("initialize answered by {0} {1} (protocol {2})" -f $serverName, $serverVersion, $parsed.result.protocolVersion) }
        }
        return [pscustomobject]@{ Ok = $false; Detail = ("The server answered with an error: " + $line) }
    } catch {
        return [pscustomobject]@{ Ok = $false; Detail = $_.Exception.Message }
    } finally {
        if ($proc) { try { if (-not $proc.HasExited) { & taskkill.exe /PID $proc.Id /T /F | Out-Null } } catch { } }
    }
}

# ---------------------------------------------------------------------------
# Launchers, shortcuts, ownership
# ---------------------------------------------------------------------------

function Write-Launchers {
    param([string]$Root, $Manifest, [bool]$HasLocalNode)
    $enc = New-Object System.Text.UTF8Encoding($false)

    $nodeLine = if ($HasLocalNode) {
        'set "REA_NODE=%~dp0runtime\node\node.exe"'
    } else {
        'set "REA_NODE=node"'
    }
    $pathLine = if ($HasLocalNode) {
        'set "PATH=%~dp0runtime\node;%PATH%"'
    } else {
        'rem Using the system Node.js found during installation.'
    }

    $common = @(
        '@echo off'
        'setlocal'
        'set "REA_HOME=%~dp0"'
        'if "%REA_HOME:~-1%"=="\" set "REA_HOME=%REA_HOME:~0,-1%"'
        $pathLine
        $nodeLine
        'if not exist "%REA_HOME%\app\scripts\rea.mjs" ('
        '  echo REA is damaged: "%REA_HOME%\app\scripts\rea.mjs" is missing.'
        '  echo Run "Repair REA.cmd" in "%REA_HOME%", or reinstall.'
        '  pause'
        '  exit /b 1'
        ')'
    )

    $cli = $common + @(
        '"%REA_NODE%" "%REA_HOME%\app\scripts\rea.mjs" %*'
        'exit /b %ERRORLEVEL%'
    )
    [System.IO.File]::WriteAllLines((Join-Path $Root 'REA.cmd'), $cli, $enc)

    $mcp = $common + @(
        '"%REA_NODE%" "%REA_HOME%\app\scripts\rea.mjs" mcp %*'
        'exit /b %ERRORLEVEL%'
    )
    [System.IO.File]::WriteAllLines((Join-Path $Root 'REA-MCP.cmd'), $mcp, $enc)

    # Fixed-port launcher consumes the saved port control.
    $service = $null
    try { $service = $Manifest.services | Where-Object { $_.id -eq 'mcp-http' } | Select-Object -First 1 } catch { }
    $port = 0
    if ($service) { $port = [int]$service.port }
    $httpArgs = 'mcp --http'
    if ($port -gt 0) { $httpArgs = "mcp --http --port $port" }
    $http = $common + @(
        'echo Starting REA MCP over streamable HTTP on 127.0.0.1 (path /mcp).'
        'echo The bound URL is printed below as one JSON line. Press Ctrl+C to stop.'
        ('"%REA_NODE%" "%REA_HOME%\app\scripts\rea.mjs" ' + $httpArgs + ' %*')
        'exit /b %ERRORLEVEL%'
    )
    [System.IO.File]::WriteAllLines((Join-Path $Root 'REA-MCP-HTTP.cmd'), $http, $enc)

    $repair = @(
        '@echo off'
        'setlocal'
        'set "REA_HOME=%~dp0"'
        'if "%REA_HOME:~-1%"=="\" set "REA_HOME=%REA_HOME:~0,-1%"'
        'if not exist "%REA_HOME%\installer\REA-Setup.ps1" ('
        '  echo The installer copy is missing: "%REA_HOME%\installer\REA-Setup.ps1"'
        '  echo Reinstall REA to restore it.'
        '  pause'
        '  exit /b 1'
        ')'
        'powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%REA_HOME%\installer\REA-Setup.ps1" -Mode Wizard'
        'exit /b %ERRORLEVEL%'
    )
    [System.IO.File]::WriteAllLines((Join-Path $Root 'Repair REA.cmd'), $repair, $enc)

    $uninstall = @(
        '@echo off'
        'setlocal'
        'set "REA_HOME=%~dp0"'
        'if "%REA_HOME:~-1%"=="\" set "REA_HOME=%REA_HOME:~0,-1%"'
        'if not exist "%REA_HOME%\installer\REA-Setup.ps1" ('
        '  echo The installer copy is missing: "%REA_HOME%\installer\REA-Setup.ps1"'
        '  echo Remove the folder manually after checking it holds nothing you need.'
        '  pause'
        '  exit /b 1'
        ')'
        'powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%REA_HOME%\installer\REA-Setup.ps1" -Mode Wizard'
        'exit /b %ERRORLEVEL%'
    )
    [System.IO.File]::WriteAllLines((Join-Path $Root 'Uninstall REA.cmd'), $uninstall, $enc)

    Write-Log -Message 'Launchers written: REA.cmd, REA-MCP.cmd, REA-MCP-HTTP.cmd, Repair REA.cmd, Uninstall REA.cmd' -Level Info
}

function Write-StartMenuShortcut {
    param([string]$Root, [string]$Name = 'REA')
    try {
        $programs = [Environment]::GetFolderPath('Programs')
        if (-not $programs) { return $null }
        $dir = Join-Path $programs 'REA'
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $lnk = Join-Path $dir "$Name.lnk"
        $shell = New-Object -ComObject WScript.Shell
        $shortcut = $shell.CreateShortcut($lnk)
        $shortcut.TargetPath = $env:ComSpec
        $shortcut.Arguments = '/k "' + (Join-Path $Root 'REA.cmd') + '" --help'
        $shortcut.WorkingDirectory = $Root
        $shortcut.IconLocation = "$env:SystemRoot\System32\cmd.exe,0"
        $shortcut.Description = 'Open the REA command line'
        $shortcut.Save()
        return $lnk
    } catch {
        Write-Log -Message "Start Menu shortcut could not be created: $($_.Exception.Message)" -Level Warn
        return $null
    }
}

function Remove-StartMenuShortcut {
    $programs = [Environment]::GetFolderPath('Programs')
    if (-not $programs) { return }
    $dir = Join-Path $programs 'REA'
    if (Test-Path -LiteralPath $dir) {
        try { Remove-Item -LiteralPath $dir -Recurse -Force; Write-Log -Message "Removed shortcut folder $dir" -Level Detail } catch { }
    }
}

function Copy-InstallerInto {
    param([string]$Root)
    $target = Join-Path $Root 'installer'
    if (-not (Test-Path -LiteralPath $target)) { New-Item -ItemType Directory -Path $target -Force | Out-Null }
    $self = $PSCommandPath
    if (-not $self) { $self = $MyInvocation.MyCommand.Path }
    if ($self -and (Test-Path -LiteralPath $self)) {
        # Repair and Uninstall run from this very folder, so a copy onto
        # itself must be skipped rather than attempted.
        $dest = Join-Path $target 'REA-Setup.ps1'
        if (-not (Test-PathEquals $self $dest)) { Copy-Item -LiteralPath $self -Destination $dest -Force }
        $bat = Join-Path (Split-Path $self -Parent) 'REA-Setup.cmd'
        $batDest = Join-Path $target 'REA-Setup.cmd'
        if ((Test-Path -LiteralPath $bat) -and -not (Test-PathEquals $bat $batDest)) { Copy-Item -LiteralPath $bat -Destination $batDest -Force }
        Write-Log -Message "Installer copy placed in $target" -Level Detail
    }
}

# ---------------------------------------------------------------------------
# Engine: install
# ---------------------------------------------------------------------------

function New-ManifestObject {
    param(
        [string]$Root,
        [string]$InstanceId,
        $Source,
        [string]$AppVersion,
        $Node,
        $Service,
        [bool]$WindowsNative,
        [string]$LogPath,
        $Build
    )
    $owned = New-Object System.Collections.Generic.List[string]
    foreach ($rel in $script:OwnedRelativePaths) { $owned.Add((Join-Path $Root $rel)) }
    $shortcut = Join-Path ([Environment]::GetFolderPath('Programs')) 'REA\REA.lnk'
    return @{
        schemaVersion  = $script:ManifestSchemaVersion
        appId          = $script:AppId
        appName        = $script:AppName
        displayName    = $script:AppDisplayName
        packageName    = 'rea-agents'
        instanceId     = $InstanceId
        installedAt    = (Get-Date).ToString('o')
        installedBy    = "REA-Setup $($script:InstallerVersion)"
        root           = $Root
        appVersion     = $AppVersion
        source         = @{
            id          = $Source.Id
            label       = $Source.Label
            url         = $Source.Url
            ref         = $Source.Ref
            refType     = $Source.RefType
            revision    = $Source.Revision
            acquisition = $Source.Acquisition
            dirty       = $false
        }
        runtime        = @{
            mode       = $Node.Mode
            nodePath   = $Node.Path
            nodeVersion = $Node.Version
            npmPath    = $Node.NpmPath
            npmVersion = $Node.NpmVersion
            download   = $Node.Download
            sha256     = $Node.Sha256
        }
        services       = @($Service)
        build          = @{
            mode           = $Build.Mode
            nativeControls = $Build.Native
            nativeAddon    = $Build.NativeDetail
            nativeSha256   = $Build.NativeSha256
        }
        features       = @{
            fridaBindings = $(if ($script:State.OmitOptional) { 'skipped-by-operator' } else { 'included-if-the-package-supported-it' })
            windowsNative = $WindowsNative
        }
        owned          = @{
            paths     = @($owned)
            shortcuts = @($shortcut)
            installer = (Join-Path $Root 'installer')
        }
        userData       = @{
            shared       = $true
            settingsFile = (Join-Path $env:USERPROFILE '.config\rea\rea.json')
            stateRoot    = (Join-Path $env:USERPROFILE '.rea')
            note         = 'REA keeps per-user settings and state outside the install folder; every installed copy on this account shares them.'
        }
        logs           = $LogPath
    }
}

function Invoke-InstallEngine {
    param([hashtable]$Options)

    $root = ConvertTo-NormalPath $Options.Root
    $script:RunRoot = $root

    $existing = Read-Manifest -Root $root
    if ($existing -and -not $Options.Force) {
        throw "An installation already exists at $root. Use Repair, Update, Change source or Uninstall, or choose another folder."
    }

    $guard = Test-SafeRoot $root
    if ($guard) { throw $guard }

    $parent = Split-Path $root -Parent
    if (-not (Test-Path -LiteralPath $parent)) { throw "The parent folder '$parent' does not exist." }

    foreach ($inst in (Get-DetectedInstances)) {
        if ($inst.Manifest -and -not (Test-PathEquals $inst.Root $root)) {
            if ((Test-PathInside $root $inst.Root) -or (Test-PathInside $inst.Root $root)) {
                throw "The chosen folder overlaps the existing installation at $($inst.Root). Choose a folder outside another installation."
            }
        }
    }

    $free = Get-FreeSpaceMb $root
    if ($free -ge 0 -and $free -lt 5000) {
        throw "Only $free MB is free on that drive. A source build needs roughly 5 GB."
    }

    if (-not (Test-Path -LiteralPath $root)) { New-Item -ItemType Directory -Path $root -Force | Out-Null }
    Start-LogFile -Root $root -Kind 'install'
    Write-Log -Message "Install root: $root" -Level Info
    Set-ProgressValue 2

    # -- prerequisites -----------------------------------------------------
    if (-not (Test-GitAvailable)) { throw 'Git is required to download the selected source, and no working git was found on PATH.' }
    $gitVersion = Get-GitVersion
    Write-Log -Message "git: $gitVersion" -Level Info

    $inventory = Get-NodeInventory
    $node = Select-NodeRuntime -Inventory $inventory
    if (-not $node) {
        $described = if ($inventory.Count -eq 0) { 'none found' } else { ($inventory | ForEach-Object { "$($_.Version) at $($_.Path)" }) -join '; ' }
        Write-Log -Message "No compatible Node.js was found ($described)." -Level Warn
        if ($Options.ConsentNodeDownload) {
            $node = Install-LocalNodeRuntime -Root $root -Version $script:NodePinnedVersion
            $node | Add-Member -NotePropertyName Mode -NotePropertyValue 'local' -Force
            $node | Add-Member -NotePropertyName Download -NotePropertyValue ("$($script:NodeDistBase)/v$($script:NodePinnedVersion)/node-v$($script:NodePinnedVersion)-win-x64.zip") -Force
            $node | Add-Member -NotePropertyName Sha256 -NotePropertyValue $script:NodePinnedSha256 -Force
        } else {
            throw "No compatible Node.js with npm was found. REA needs Node.js 22.23.4+, 24.22.1+ or 26.12.1+. Install one from https://nodejs.org and run setup again, or choose the application-local Node.js runtime."
        }
    } else {
        $node | Add-Member -NotePropertyName Mode -NotePropertyValue 'system' -Force
        $node | Add-Member -NotePropertyName Download -NotePropertyValue '' -Force
        $node | Add-Member -NotePropertyName Sha256 -NotePropertyValue '' -Force
        Write-Log -Message "Using Node.js $($node.Version) at $($node.Path) with npm $($node.NpmVersion)" -Level Info
    }
    Set-ProgressValue 8

    # -- acquisition -------------------------------------------------------
    $instanceId = if ($Options.InstanceId) { $Options.InstanceId } else { [guid]::NewGuid().ToString() }
    $source = Resolve-Source -Options $Options -Root $root
    Set-ProgressValue 12

    $appDir = Join-Path $root 'app'
    if (Test-Path -LiteralPath $appDir) { Remove-Item -LiteralPath $appDir -Recurse -Force }

    $cloneArgs = 'clone --progress'
    if ($source.Ref) { $cloneArgs += ' --branch ' + (Protect-Argument $source.Ref) }
    $cloneArgs += ' -- ' + (Protect-Argument $source.Url) + ' ' + (Protect-Argument $appDir)

    Set-Status "Downloading $($source.Label) from $($source.Url)"
    Write-Log -Message "Downloading $($source.Label) from $($source.Url) into $appDir" -Level Step
    $cloneResult = Invoke-Git -Arguments $cloneArgs -Repository $root -TimeoutSec 3600
    if ($script:UiLog -and $script:UiLog.IsHandleCreated) {
        try { $script:UiLog.AppendText((($cloneResult.Output -split "`r?`n" | Where-Object { $_ -notmatch '^EXITCODE=' }) -join "`r`n")) } catch { }
    }
    Set-ProgressValue 22

    $revision = (Invoke-Git -Arguments ('-C ' + (Protect-Argument $appDir) + ' rev-parse HEAD') -Repository $appDir).Output
    $revision = (($revision -split "`r?`n") | Where-Object { $_ -match '^[0-9a-f]{40,64}$' } | Select-Object -First 1)
    if (-not $revision) { throw "The downloaded source does not report a revision; refusing to continue." }
    $source.Revision = $revision.Trim()
    $source.Acquisition = 'git-clone'
    Write-Log -Message "Installed revision: $($source.Revision)" -Level Info

    # The installer copy lives inside the checkout it just replaced; restore it.
    Copy-InstallerInto -Root $root

    # -- dependencies ------------------------------------------------------
    $npmArgs = @('ci', '--cache', (Join-Path $root 'cache\npm'), '--no-audit', '--no-fund', '--loglevel', 'warn')
    if ($Options.OmitOptional) { $npmArgs += '--omit=optional' }
    if ($Options.IgnoreScripts) { $npmArgs += '--ignore-scripts' }
    $env = Get-BuildEnvironment
    $cmdLines = New-CommandLine -Exe $node.NpmPath -ArgumentList $npmArgs -Environment $env
    $exit = Invoke-StepCommand -Title 'Installing locked dependencies with npm ci' -Commands $cmdLines -WorkingDirectory $appDir -TimeoutSec 5400
    Set-ProgressValue 55

    # -- Windows native addon ---------------------------------------------
    $checkoutVersion = Get-PackageJsonVersion -AppDir $appDir
    $nativeRestore = [pscustomobject]@{ Ok = $false; Detail = 'Not requested.'; Sha256 = '' }
    if ($Options.RestoreNative) {
        Set-Status 'Restoring the Windows native addon'
        $nativeRestore = Restore-NativeAddon -Root $root -AppDir $appDir -Version $checkoutVersion -NpmPath $node.NpmPath -NodeExe $node.Path
        if ($nativeRestore.Ok) {
            Write-Log -Message ("Native controls: " + $nativeRestore.Detail) -Level Info
        } else {
            Write-Log -Message ("Continuing without Windows native controls: " + $nativeRestore.Detail) -Level Warn
        }
    }

    # -- build -------------------------------------------------------------
    # On Windows a source checkout has no native/windows/build artifact (it is
    # git-ignored and only the Linux + MinGW lane produces it). npm run
    # build:cached wraps the build in run-exclusive, which needs that artifact,
    # so it fails on a Windows checkout. Fall back to the same pipeline without
    # the native-dependent lock and say so plainly.
    $nativeManifest = Join-Path $appDir 'native\windows\build\manifest.json'
    $buildArgs = @('run', 'build:cached')
    $cmdLines = New-CommandLine -Exe $node.NpmPath -ArgumentList $buildArgs -Environment $env
    $buildMode = 'build:cached'
    $nativeState = if (Test-Path -LiteralPath $nativeManifest) { 'present' } else { 'unavailable' }
    try {
        Invoke-StepCommand -Title 'Building the runtime (npm run build:cached)' -Commands $cmdLines -WorkingDirectory $appDir -TimeoutSec 7200 | Out-Null
    } catch {
        if (Test-Path -LiteralPath $nativeManifest) {
            throw
        }
        Write-Log -Message 'npm run build:cached needs the Windows native addon that a source checkout cannot build. Using the same build pipeline without that lock.' -Level Warn
        $fallbackCommands = New-CommandLine -Exe $node.Path -ArgumentList @('scripts\check-dependency-install.mjs') -Environment $env
        Invoke-StepCommand -Title 'Checking the dependency install' -Commands $fallbackCommands -WorkingDirectory $appDir -TimeoutSec 900 | Out-Null
        $fallbackCommands = New-CommandLine -Exe $node.Path -ArgumentList @('scripts\run-turbo.mjs', 'run', 'artifacts:skills') -Environment $env
        Invoke-StepCommand -Title 'Building the runtime (turbo: artifacts:skills)' -Commands $fallbackCommands -WorkingDirectory $appDir -TimeoutSec 7200 | Out-Null
        $buildMode = 'turbo-artifacts'
    }
    Set-ProgressValue 80

    if ($Options.BuildWindowsNative) {
        $cmdLines = New-CommandLine -Exe $node.NpmPath -ArgumentList @('run', 'build:windows-native') -Environment $env
        Invoke-StepCommand -Title 'Building the optional Windows native addon' -Commands $cmdLines -WorkingDirectory $appDir -TimeoutSec 3600 -AllowFailure | Out-Null
    }

    # -- validation --------------------------------------------------------
    Set-Status 'Checking the installed application'
    $appVersion = Get-AppVersion -Root $root -NodeExe $node.Path
    if (-not $appVersion) { throw 'The build finished but the REA command did not report a version. See the log for details.' }
    Write-Log -Message "REA reports version $appVersion" -Level Info

    $handshake = Test-McpHandshake -Root $root -NodeExe $node.Path
    if ($handshake.Ok) { Write-Log -Message "MCP readiness: $($handshake.Detail)" -Level Info }
    else { Write-Log -Message "MCP readiness check failed: $($handshake.Detail)" -Level Warn }
    Set-ProgressValue 88

    # -- state, launchers --------------------------------------------------
    $service = New-ServiceRecord -port $(if ($Options.Port -ge 0) { $Options.Port } else { 0 })
    $buildInfo = [pscustomobject]@{
        Mode           = $buildMode
        Native         = $(if (Test-Path -LiteralPath $nativeManifest) { 'available' } else { 'unavailable' })
        NativeDetail   = $nativeRestore.Detail
        NativeSha256   = $nativeRestore.Sha256
    }
    $manifest = New-ManifestObject -Root $root -InstanceId $instanceId -Source $source -AppVersion $appVersion -Node $node -Service $service -WindowsNative $Options.BuildWindowsNative -LogPath $script:LogFile -Build $buildInfo
    Write-Manifest -Root $root -Data $manifest

    Write-Launchers -Root $root -Manifest $manifest -HasLocalNode ($node.Mode -eq 'local')
    if (-not $Options.NoShortcut) { Write-StartMenuShortcut -Root $root | Out-Null }
    Write-ReadmeFile -Root $root -Manifest $manifest
    Update-InstanceIndex -Root $root -Remove $false
    Set-ProgressValue 96

    # -- completion --------------------------------------------------------
    $verify = Invoke-VerifyEngine -Options @{ Root = $root }
    if (-not $verify.Ok) { throw ("The installation was written but verification failed: " + ($verify.Problems -join '; ')) }
    Set-Status "REA $appVersion is installed"
    Set-ProgressValue 100
    Write-Log -Message "Installation complete. REA $appVersion at $root" -Level Step
    return [pscustomobject]@{
        Ok          = $true
        Root        = $root
        AppVersion  = $appVersion
        Revision    = $source.Revision
        SourceLabel = $source.Label
        SourceUrl   = $source.Url
        NodeVersion = $node.Version
        NodePath    = $node.Path
        NodeMode    = $node.Mode
        Handshake   = $handshake.Detail
        LogFile     = $script:LogFile
    }
}

function New-ServiceRecord {
    param([int]$port)
    $mode = if ($port -gt 0) { 'manual' } else { 'ephemeral' }
    $url = if ($port -gt 0) { "http://127.0.0.1:$port/mcp" } else { 'http://127.0.0.1:<assigned at launch>/mcp' }
    return @{
        id         = 'mcp-http'
        name       = 'REA MCP server (streamable HTTP)'
        protocol   = 'tcp/http'
        host       = '127.0.0.1'
        port       = $port
        portMode   = $mode
        path       = '/mcp'
        url        = $url
        configKey  = '--port'
        note       = 'Used by REA-MCP-HTTP.cmd only. Port 0 asks Windows for a free port when the server starts.'
    }
}

function Resolve-Source {
    param([hashtable]$Options, [string]$Root)
    $id = if ($Options.SourceId) { $Options.SourceId } else { 'fork' }
    $entry = $script:Sources | Where-Object { $_.Id -eq $id } | Select-Object -First 1
    $url = $Options.SourceUrl
    if (-not $url) { $url = $entry.Url }
    if (-not $url) { throw 'No source repository was selected.' }
    if ($url -notmatch '^https?://') {
        if ($url -match '^[\w.-]+@[\w.-]+:') { throw 'SSH URLs are not supported by this installer. Use the HTTPS URL and let git use your credential helper.' }
        throw "The source '$url' is not an http(s) URL."
    }
    if ($url -match '^http://') { throw "Only HTTPS source URLs are allowed: $url" }
    if ($url -match '://[^/]*@') { throw 'The source URL contains credentials. Remove them; git will use your credential helper instead.' }

    $ref = $Options.SourceRef
    $refType = 'default'
    if ($ref) { $refType = 'ref' }
    $label = if ($entry) { $entry.Label } else { 'Additional repository' }
    return [pscustomobject]@{
        Id          = $id
        Label       = $label
        Url         = $url.TrimEnd('/')
        Ref         = $ref
        RefType     = $refType
        Revision    = ''
        Acquisition = 'git-clone'
    }
}

function Write-ReadmeFile {
    param([string]$Root, $Manifest)
    $lines = @(
        'REA - installed by REA-Setup ' + $script:InstallerVersion
        ''
        'Version   : ' + $Manifest.appVersion
        'Source    : ' + $Manifest.source.label + ' (' + $Manifest.source.url + ')'
        'Revision  : ' + $Manifest.source.revision
        'Installed : ' + $Manifest.installedAt
        ''
        'Start the command line:  REA.cmd'
        'MCP over stdio:          REA-MCP.cmd        (what agent clients launch)'
        'MCP over HTTP:           REA-MCP-HTTP.cmd   (streamable HTTP at /mcp)'
        'Repair:                  Repair REA.cmd'
        'Uninstall:               Uninstall REA.cmd'
        ''
        'First steps'
        '  1. Open REA.cmd and run:  rea doctor'
        '     (or: REA.cmd doctor --json)'
        '  2. Connect your agent with:  rea setup'
        '     Setup shows the files it will change and asks before writing them.'
        ''
        'Notes'
        '  - Analysis engines (Hopper, Ghidra, IDA, Kuna) are not installed by this'
        '    installer. REA uses the ones you already have; rea doctor reports what'
        '    it can see.'
        '  - Per-user settings live in %USERPROFILE%\.config\rea and state in'
        '    %USERPROFILE%\.rea. They are shared by every copy installed on this'
        '    account and are not removed by Uninstall.'
        '  - Every installer action writes a log under logs\ in this folder.'
    )
    Set-Content -LiteralPath (Join-Path $Root 'README-Installed.txt') -Value $lines -Encoding UTF8
}

# ---------------------------------------------------------------------------
# Engine: verify
# ---------------------------------------------------------------------------

function Invoke-VerifyEngine {
    param([hashtable]$Options)
    $root = ConvertTo-NormalPath $Options.Root
    $script:RunRoot = $root
    $problems = New-Object System.Collections.Generic.List[string]
    $manifest = Read-Manifest -Root $root
    if (-not $manifest) {
        return [pscustomobject]@{ Ok = $false; Problems = @("No valid installation manifest was found at $root."); Manifest = $null }
    }
    foreach ($rel in @('app\scripts\rea.mjs', 'app\package.json', 'app\node_modules', 'REA.cmd', 'installer\REA-Setup.ps1')) {
        $p = Join-Path $root $rel
        if (-not (Test-Path -LiteralPath $p)) { $problems.Add("Missing: $p") }
    }
    $nodeExe = $null
    if ($manifest.runtime.nodePath -and (Test-Path -LiteralPath $manifest.runtime.nodePath)) {
        $nodeExe = $manifest.runtime.nodePath
    } else {
        $node = Select-NodeRuntime -Inventory (Get-NodeInventory)
        if ($node) { $nodeExe = $node.Path } else { $problems.Add('No compatible Node.js runtime is available.') }
    }
    $version = $null
    if ($nodeExe) {
        $version = Get-AppVersion -Root $root -NodeExe $nodeExe
        if (-not $version) { $problems.Add('The REA command did not report a version.') }
        elseif ($manifest.appVersion -and $version -ne $manifest.appVersion) {
            $problems.Add("The manifest records $($manifest.appVersion) but the installed code reports $version.")
        }
    }
    return [pscustomobject]@{
        Ok       = ($problems.Count -eq 0)
        Problems = $problems.ToArray()
        Manifest = $manifest
        Version  = $version
        Root     = $root
    }
}

# ---------------------------------------------------------------------------
# Engine: repair
# ---------------------------------------------------------------------------

function Invoke-RepairEngine {
    param([hashtable]$Options)
    $root = ConvertTo-NormalPath $Options.Root
    $script:RunRoot = $root
    $guard = Test-SafeRoot $root
    if ($guard) { throw $guard }
    $manifest = Read-Manifest -Root $root
    if (-not $manifest) { throw "No installation manifest was found at $root. Repair needs one; use a normal install instead." }

    if (-not (Test-Path -LiteralPath (Join-Path $root 'logs'))) { New-Item -ItemType Directory -Path (Join-Path $root 'logs') -Force | Out-Null }
    Start-LogFile -Root $root -Kind 'repair'
    Write-Log -Message "Repairing $root (source: $($manifest.source.label) $($manifest.source.url) @ $($manifest.source.ref))" -Level Info
    Set-ProgressValue 4

    $inventory = Get-NodeInventory
    $node = Select-NodeRuntime -Inventory $inventory
    if (-not $node) {
        if ($Options.ConsentNodeDownload) {
            $node = Install-LocalNodeRuntime -Root $root -Version $script:NodePinnedVersion
            $node | Add-Member -NotePropertyName Mode -NotePropertyValue 'local' -Force
            $node | Add-Member -NotePropertyName Download -NotePropertyValue '' -Force
            $node | Add-Member -NotePropertyName Sha256 -NotePropertyValue '' -Force
        } else { throw 'No compatible Node.js runtime is available. Install Node.js or allow the application-local runtime.' }
    } else {
        $node | Add-Member -NotePropertyName Mode -NotePropertyValue 'system' -Force
        $node | Add-Member -NotePropertyName Download -NotePropertyValue '' -Force
        $node | Add-Member -NotePropertyName Sha256 -NotePropertyValue '' -Force
    }
    Set-ProgressValue 10

    $appDir = Join-Path $root 'app'
    $needsAcquire = -not (Test-Path -LiteralPath (Join-Path $appDir 'package.json'))
    if ($needsAcquire) {
        Write-Log -Message 'The source checkout is missing; reacquiring the recorded source.' -Level Warn
        if (Test-Path -LiteralPath $appDir) { Remove-Item -LiteralPath $appDir -Recurse -Force }
        $cloneCmd = 'git -c safe.directory="' + ($root -replace '%', '%%') + '" -c http.sslBackend=openssl clone --progress ' +
        (Protect-Argument $manifest.source.url) + ' ' + (Protect-Argument $appDir)
        if ($manifest.source.ref) { $cloneCmd += ' --branch ' + (Protect-Argument $manifest.source.ref) }
        Invoke-StepCommand -Title "Reacquiring $($manifest.source.url)" -Commands @('set GIT_TERMINAL_PROMPT=0', $cloneCmd) -WorkingDirectory $root -TimeoutSec 3600 | Out-Null
        if ($manifest.source.revision) {
            Invoke-Git -Arguments ("-C " + (Protect-Argument $appDir) + " checkout --detach " + (Protect-Argument $manifest.source.revision)) -Repository $appDir -AllowFailure | Out-Null
        }
        Copy-InstallerInto -Root $root
    }
    Set-ProgressValue 25

    $env = Get-BuildEnvironment
    $npmArgs = @('ci', '--cache', (Join-Path $root 'cache\npm'), '--no-audit', '--no-fund', '--loglevel', 'warn')
    if ($Options.OmitOptional) { $npmArgs += '--omit=optional' }
    if ($Options.IgnoreScripts) { $npmArgs += '--ignore-scripts' }
    $cmdLines = New-CommandLine -Exe $node.NpmPath -ArgumentList $npmArgs -Environment $env
    Invoke-StepCommand -Title 'Reinstalling locked dependencies' -Commands $cmdLines -WorkingDirectory $appDir -TimeoutSec 5400 | Out-Null
    Set-ProgressValue 60

    $nativeRestore = [pscustomobject]@{ Ok = $false; Detail = 'Not requested.'; Sha256 = '' }
    if ($Options.RestoreNative) {
        $nativeRestore = Restore-NativeAddon -Root $root -AppDir $appDir -Version (Get-PackageJsonVersion -AppDir $appDir) -NpmPath $node.NpmPath -NodeExe $node.Path
        if ($nativeRestore.Ok) { Write-Log -Message ("Native controls: " + $nativeRestore.Detail) -Level Info }
        else { Write-Log -Message ("Continuing without Windows native controls: " + $nativeRestore.Detail) -Level Warn }
    }

    $nativeManifest = Join-Path $appDir 'native\windows\build\manifest.json'
    $buildMode = 'build:cached'
    $cmdLines = New-CommandLine -Exe $node.NpmPath -ArgumentList @('run', 'build:cached') -Environment $env
    try {
        Invoke-StepCommand -Title 'Rebuilding the runtime (npm run build:cached)' -Commands $cmdLines -WorkingDirectory $appDir -TimeoutSec 7200 | Out-Null
    } catch {
        if (Test-Path -LiteralPath $nativeManifest) { throw }
        Write-Log -Message 'build:cached needs the Windows native addon; using the same pipeline without that lock.' -Level Warn
        $cmdLines = New-CommandLine -Exe $node.Path -ArgumentList @('scripts\check-dependency-install.mjs') -Environment $env
        Invoke-StepCommand -Title 'Checking the dependency install' -Commands $cmdLines -WorkingDirectory $appDir -TimeoutSec 900 | Out-Null
        $cmdLines = New-CommandLine -Exe $node.Path -ArgumentList @('scripts\run-turbo.mjs', 'run', 'artifacts:skills') -Environment $env
        Invoke-StepCommand -Title 'Rebuilding the runtime (turbo: artifacts:skills)' -Commands $cmdLines -WorkingDirectory $appDir -TimeoutSec 7200 | Out-Null
        $buildMode = 'turbo-artifacts'
    }
    Set-ProgressValue 85

    $appVersion = Get-AppVersion -Root $root -NodeExe $node.Path
    if (-not $appVersion) { throw 'Repair finished but the REA command did not report a version.' }

    Copy-InstallerInto -Root $root
    Write-Launchers -Root $root -Manifest $manifest -HasLocalNode ($node.Mode -eq 'local')
    if (-not $Options.NoShortcut) { Write-StartMenuShortcut -Root $root | Out-Null }

    $manifest.appVersion = $appVersion
    $manifest.build = @{
        mode           = $buildMode
        nativeControls = $(if (Test-Path -LiteralPath (Join-Path $appDir 'native\windows\build\manifest.json')) { 'available' } else { 'unavailable' })
        nativeAddon    = $nativeRestore.Detail
        nativeSha256   = $nativeRestore.Sha256
    }
    $manifest.runtime = @{
        mode = $node.Mode; nodePath = $node.Path; nodeVersion = $node.Version
        npmPath = $node.NpmPath; npmVersion = $node.NpmVersion; download = ''; sha256 = ''
    }
    $manifest | Add-Member -NotePropertyName repairedAt -NotePropertyValue ((Get-Date).ToString('o')) -Force
    Write-Manifest -Root $root -Data $manifest

    $handshake = Test-McpHandshake -Root $root -NodeExe $node.Path
    if (-not $handshake.Ok) { Write-Log -Message "MCP readiness check failed: $($handshake.Detail)" -Level Warn }

    $verify = Invoke-VerifyEngine -Options @{ Root = $root }
    if (-not $verify.Ok) { throw ('Repair completed with problems: ' + ($verify.Problems -join '; ')) }
    Set-ProgressValue 100
    Set-Status "Repair finished - REA $appVersion"
    return [pscustomobject]@{ Ok = $true; Root = $root; AppVersion = $appVersion; Handshake = $handshake.Detail; LogFile = $script:LogFile }
}

# ---------------------------------------------------------------------------
# Engine: update
# ---------------------------------------------------------------------------

function Invoke-UpdateEngine {
    param([hashtable]$Options)
    $root = ConvertTo-NormalPath $Options.Root
    $script:RunRoot = $root
    $manifest = Read-Manifest -Root $root
    if (-not $manifest) { throw "No installation manifest was found at $root." }
    Start-LogFile -Root $root -Kind 'update'
    $appDir = Join-Path $root 'app'
    $previous = $manifest.source.revision
    Write-Log -Message "Updating from $($manifest.source.url) ref '$($manifest.source.ref)', currently $previous" -Level Info

    $target = if ($manifest.source.ref) { $manifest.source.ref } else { 'HEAD' }
    Invoke-Git -Arguments ("-C " + (Protect-Argument $appDir) + " fetch --prune origin") -Repository $appDir -TimeoutSec 1800 | Out-Null
    $remoteLine = (Invoke-Git -Arguments ("-C " + (Protect-Argument $appDir) + " rev-parse FETCH_HEAD") -Repository $appDir).Output
    $newRevision = (($remoteLine -split "`r?`n") | Where-Object { $_ -match '^[0-9a-f]{40,64}$' } | Select-Object -First 1)
    if (-not $newRevision) { throw 'The update could not resolve a revision from the selected source.' }
    $newRevision = $newRevision.Trim()

    if ($newRevision -eq $previous -and -not $Options.Force) {
        Write-Log -Message "Already at $newRevision; nothing to update." -Level Info
        Set-Status 'Already up to date'
        return [pscustomobject]@{ Ok = $true; Changed = $false; Revision = $newRevision; AppVersion = $manifest.appVersion; LogFile = $script:LogFile }
    }

    Set-ProgressValue 10
    Invoke-Git -Arguments ("-C " + (Protect-Argument $appDir) + " checkout --detach " + (Protect-Argument $newRevision)) -Repository $appDir | Out-Null

    $inventory = Get-NodeInventory
    $node = Select-NodeRuntime -Inventory $inventory
    if (-not $node) { throw 'No compatible Node.js runtime is available for the rebuild.' }

    try {
        $env = Get-BuildEnvironment
        $npmArgs = @('ci', '--cache', (Join-Path $root 'cache\npm'), '--no-audit', '--no-fund', '--loglevel', 'warn')
        if ($Options.OmitOptional) { $npmArgs += '--omit=optional' }
    if ($Options.IgnoreScripts) { $npmArgs += '--ignore-scripts' }
        $cmdLines = New-CommandLine -Exe $node.NpmPath -ArgumentList $npmArgs -Environment $env
        Invoke-StepCommand -Title 'Installing dependencies for the new revision' -Commands $cmdLines -WorkingDirectory $appDir -TimeoutSec 5400 | Out-Null
        Set-ProgressValue 50
        $cmdLines = New-CommandLine -Exe $node.NpmPath -ArgumentList @('run', 'build:cached') -Environment $env
        Invoke-StepCommand -Title 'Building the new revision' -Commands $cmdLines -WorkingDirectory $appDir -TimeoutSec 7200 | Out-Null
        Set-ProgressValue 85
        $appVersion = Get-AppVersion -Root $root -NodeExe $node.Path
        if (-not $appVersion) { throw 'The updated revision does not report a version.' }
    } catch {
        Write-Log -Message "Update failed: $($_.Exception.Message)" -Level Error
        if ($previous) {
            Write-Log -Message "Rolling the source back to $previous." -Level Warn
            Invoke-Git -Arguments ("-C " + (Protect-Argument $appDir) + " checkout --detach " + (Protect-Argument $previous)) -Repository $appDir -AllowFailure | Out-Null
            $env2 = Get-BuildEnvironment
            $cmdLines = New-CommandLine -Exe $node.NpmPath -ArgumentList @('ci', '--cache', (Join-Path $root 'cache\npm'), '--no-audit', '--no-fund', '--loglevel', 'warn') -Environment $env2
            Invoke-StepCommand -Title 'Restoring dependencies for the previous revision' -Commands $cmdLines -WorkingDirectory $appDir -TimeoutSec 5400 -AllowFailure | Out-Null
            $cmdLines = New-CommandLine -Exe $node.NpmPath -ArgumentList @('run', 'build:cached') -Environment $env2
            Invoke-StepCommand -Title 'Rebuilding the previous revision' -Commands $cmdLines -WorkingDirectory $appDir -TimeoutSec 7200 -AllowFailure | Out-Null
        }
        throw
    }

    $manifest.appVersion = $appVersion
    $manifest.source.revision = $newRevision
    $manifest | Add-Member -NotePropertyName updatedAt -NotePropertyValue ((Get-Date).ToString('o')) -Force
    Write-Manifest -Root $root -Data $manifest
    Write-Launchers -Root $root -Manifest $manifest -HasLocalNode ($node.Mode -eq 'local')
    Set-ProgressValue 100
    Set-Status "Updated to $appVersion ($newRevision.Substring(0, 8))"
    return [pscustomobject]@{ Ok = $true; Changed = $true; Revision = $newRevision; AppVersion = $appVersion; LogFile = $script:LogFile }
}

# ---------------------------------------------------------------------------
# Engine: change source
# ---------------------------------------------------------------------------

function Invoke-ChangeSourceEngine {
    param([hashtable]$Options)
    $root = ConvertTo-NormalPath $Options.Root
    $script:RunRoot = $root
    $manifest = Read-Manifest -Root $root
    if (-not $manifest) { throw "No installation manifest was found at $root." }
    Start-LogFile -Root $root -Kind 'change-source'

    $source = Resolve-Source -Options $Options -Root $root
    if ($source.Url -eq $manifest.source.url -and -not $Options.Force) {
        throw "The selected source ($($source.Url)) is already the installed source. Choose another repository."
    }
    Write-Log -Message "Changing source from $($manifest.source.url) to $($source.Url)" -Level Info

    $inventory = Get-NodeInventory
    $node = Select-NodeRuntime -Inventory $inventory
    if (-not $node) { throw 'No compatible Node.js runtime is available.' }

    # Stage beside the live installation; keep the working copy untouched.
    $staging = Join-Path $root ('staging\' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Path $staging -Force | Out-Null
    $stagedApp = Join-Path $staging 'app'

    try {
        $cloneCmd = 'git -c safe.directory="' + ($root -replace '%', '%%') + '" -c http.sslBackend=openssl clone --progress ' +
        (Protect-Argument $source.Url) + ' ' + (Protect-Argument $stagedApp)
        if ($source.Ref) { $cloneCmd += ' --branch ' + (Protect-Argument $source.Ref) }
        Invoke-StepCommand -Title "Staging $($source.Url)" -Commands @('set GIT_TERMINAL_PROMPT=0', $cloneCmd) -WorkingDirectory $staging -TimeoutSec 3600 | Out-Null

        $revision = (Invoke-Git -Arguments ("-C " + (Protect-Argument $stagedApp) + " rev-parse HEAD") -Repository $stagedApp).Output
        $revision = (($revision -split "`r?`n") | Where-Object { $_ -match '^[0-9a-f]{40,64}$' } | Select-Object -First 1)
        if (-not $revision) { throw 'The staged source does not report a revision.' }
        $source.Revision = $revision.Trim()
        Set-ProgressValue 20

        $env = Get-BuildEnvironment
        $npmArgs = @('ci', '--cache', (Join-Path $root 'cache\npm'), '--no-audit', '--no-fund', '--loglevel', 'warn')
        if ($Options.OmitOptional) { $npmArgs += '--omit=optional' }
    if ($Options.IgnoreScripts) { $npmArgs += '--ignore-scripts' }
        $cmdLines = New-CommandLine -Exe $node.NpmPath -ArgumentList $npmArgs -Environment $env
        Invoke-StepCommand -Title 'Installing dependencies for the new source' -Commands $cmdLines -WorkingDirectory $stagedApp -TimeoutSec 5400 | Out-Null
        Set-ProgressValue 55

        $cmdLines = New-CommandLine -Exe $node.NpmPath -ArgumentList @('run', 'build:cached') -Environment $env
        Invoke-StepCommand -Title 'Building the new source' -Commands $cmdLines -WorkingDirectory $stagedApp -TimeoutSec 7200 | Out-Null
        Set-ProgressValue 80

        $stagedVersion = Get-AppVersion -Root $staging -NodeExe $node.Path
        if (-not $stagedVersion) { throw 'The staged build did not report a version; the switch was not applied.' }
        Write-Log -Message "Staged build reports $stagedVersion" -Level Info

        # Commit the switch: keep the previous checkout for rollback.
        $appDir = Join-Path $root 'app'
        $backup = Join-Path $root ('staging\previous-' + (Get-Date).ToString('yyyyMMdd-HHmmss'))
        New-Item -ItemType Directory -Path $backup -Force | Out-Null
        if (Test-Path -LiteralPath $appDir) { Move-Item -LiteralPath $appDir -Destination (Join-Path $backup 'app') -Force }
        Move-Item -LiteralPath $stagedApp -Destination $appDir -Force

        $manifest.source = @{
            id = $source.Id; label = $source.Label; url = $source.Url; ref = $source.Ref
            refType = $source.RefType; revision = $source.Revision; acquisition = 'git-clone'; dirty = $false
        }
        $manifest.appVersion = $stagedVersion
        $manifest | Add-Member -NotePropertyName sourceChangedAt -NotePropertyValue ((Get-Date).ToString('o')) -Force
        Write-Manifest -Root $root -Data $manifest
        Write-Launchers -Root $root -Manifest $manifest -HasLocalNode ($node.Mode -eq 'local')

        $verify = Invoke-VerifyEngine -Options @{ Root = $root }
        if (-not $verify.Ok) { throw ('The switched installation failed verification: ' + ($verify.Problems -join '; ')) }

        Write-Log -Message "Source switched to $($source.Url) at $($source.Revision). Previous checkout kept at $backup" -Level Info
        Set-ProgressValue 100
        Set-Status "Source switched to $($source.Label)"
        return [pscustomobject]@{ Ok = $true; Root = $root; AppVersion = $stagedVersion; Revision = $source.Revision; Backup = $backup; LogFile = $script:LogFile }
    } catch {
        Write-Log -Message "Source change failed: $($_.Exception.Message)" -Level Error
        if (Test-Path -LiteralPath $staging) {
            Write-Log -Message "The live installation was not replaced. Staged material remains at $staging" -Level Warn
        }
        throw
    }
}

# ---------------------------------------------------------------------------
# Engine: configure ports
# ---------------------------------------------------------------------------

function Invoke-ConfigurePortsEngine {
    param([hashtable]$Options)
    $root = ConvertTo-NormalPath $Options.Root
    $script:RunRoot = $root
    $manifest = Read-Manifest -Root $root
    if (-not $manifest) { throw "No installation manifest was found at $root." }
    Start-LogFile -Root $root -Kind 'ports'

    $port = [int]$Options.Port
    if ($port -lt 0 -or $port -gt 65535) { throw "The port must be between 0 and 65535 (0 means an automatic port)." }
    if ($port -gt 0 -and -not (Test-PortFree -HostName '127.0.0.1' -Port $port)) {
        $suggestion = Get-AvailablePort -HostName '127.0.0.1' -StartAt 18765
        throw "Port $port is already in use on 127.0.0.1. Choose another port, for example $suggestion."
    }

    $previous = 0
    try { $previous = [int]($manifest.services | Where-Object { $_.id -eq 'mcp-http' } | Select-Object -First 1).port } catch { }

    $service = New-ServiceRecord -port $port
    $manifest.services = @($service)
    $manifest | Add-Member -NotePropertyName portsUpdatedAt -NotePropertyValue ((Get-Date).ToString('o')) -Force
    Write-Manifest -Root $root -Data $manifest
    Write-Launchers -Root $root -Manifest $manifest -HasLocalNode (Test-Path -LiteralPath (Join-Path $root 'runtime\node\node.exe'))
    Write-Log -Message "MCP HTTP port changed from $previous to $port ($($service.portMode))." -Level Info
    Set-Status "Port saved: $($service.url)"
    return [pscustomobject]@{ Ok = $true; Root = $root; Port = $port; Url = $service.url; Mode = $service.portMode; Previous = $previous; LogFile = $script:LogFile }
}
# ---------------------------------------------------------------------------
# Engine: uninstall
# ---------------------------------------------------------------------------

function Invoke-UninstallEngine {
    param([hashtable]$Options)
    $root = ConvertTo-NormalPath $Options.Root
    $script:RunRoot = $root
    $guard = Test-SafeRoot $root
    if ($guard) { throw "Refusing to remove '$root': $guard" }
    $manifest = Read-Manifest -Root $root
    if (-not $manifest) {
        throw "Refusing to remove '$root': no REA installation manifest was found, so ownership cannot be verified."
    }
    if (-not (Test-PathEquals $manifest.root $root)) {
        throw "Refusing to remove '$root': the manifest records $($manifest.root)."
    }
    Start-LogFile -Root $root -Kind 'uninstall'
    Write-Log -Message "Uninstalling REA $($manifest.appVersion) from $root" -Level Info
    Set-ProgressValue 5

    $removed = New-Object System.Collections.Generic.List[string]
    $kept = New-Object System.Collections.Generic.List[string]
    $failed = New-Object System.Collections.Generic.List[string]

    # Only the recorded owned paths are removed, and only while they remain
    # inside the verified root.
    foreach ($ownedPath in $manifest.owned.paths) {
        if ([string]::IsNullOrWhiteSpace($ownedPath)) { continue }
        $p = ConvertTo-NormalPath $ownedPath
        if (-not (Test-PathInside $p $root)) {
            Write-Log -Message "Skipping recorded path outside the install root: $p" -Level Warn
            $kept.Add($p)
            continue
        }
        if (-not (Test-Path -LiteralPath $p)) { continue }
        $installerDir = Join-Path $root 'installer'
        if ((Test-PathEquals $p $installerDir) -or (Test-PathInside $p $installerDir)) {
            # The running installer's own folder is removed last, from a
            # detached process, because PowerShell holds these files open.
            continue
        }
        try {
            Remove-Item -LiteralPath $p -Recurse -Force -ErrorAction Stop
            $removed.Add($p)
        } catch {
            $failed.Add("$p ($($_.Exception.Message))")
            Write-Log -Message "Could not remove $p : $($_.Exception.Message)" -Level Warn
        }
    }
    Set-ProgressValue 45

    Remove-StartMenuShortcut
    Update-InstanceIndex -Root $root -Remove $true

    $userDataPaths = @(
        (Join-Path $env:USERPROFILE '.config\rea')
        (Join-Path $env:USERPROFILE '.rea')
    )
    if ($Options.RemoveUserData) {
        foreach ($u in $userDataPaths) {
            if (Test-Path -LiteralPath $u) {
                try { Remove-Item -LiteralPath $u -Recurse -Force -ErrorAction Stop; $removed.Add($u) }
                catch { $failed.Add("$u ($($_.Exception.Message))") }
            }
        }
    } else {
        foreach ($u in $userDataPaths) { if (Test-Path -LiteralPath $u) { $kept.Add($u) } }
    }
    Set-ProgressValue 70

    Write-Log -Message ("Removed: " + $(if ($removed.Count) { $removed -join '; ' } else { 'nothing' })) -Level Info
    if ($kept.Count) { Write-Log -Message ("Kept: " + ($kept -join '; ')) -Level Info }
    if ($failed.Count) { Write-Log -Message ("Could not remove: " + ($failed -join '; ')) -Level Warn }

    # Anything the operator put in the folder that this installer does not own
    # keeps the folder alive: a recursive delete of unmanaged files is not ours
    # to make.
    $leftover = @()
    if (Test-Path -LiteralPath $root) {
        foreach ($item in (Get-ChildItem -LiteralPath $root -Force -ErrorAction SilentlyContinue)) {
            if (Test-PathEquals $item.FullName (Join-Path $root 'installer')) { continue }
            $leftover += $item.FullName
        }
    }
    if ($leftover.Count -gt 0) {
        Write-Log -Message ("Files this installer did not create remain in $root and were kept: " + ($leftover -join '; ')) -Level Warn
        $kept.AddRange([string[]]$leftover)
    }

    # Remove the installer folder and any empty root from a detached process.
    $cleanup = Join-Path $env:TEMP ('rea-uninstall-' + [guid]::NewGuid().ToString('N') + '.cmd')
    $lines = @(
        '@echo off'
        'timeout /t 2 /nobreak >nul'
        ('rmdir /s /q "' + (Join-Path $root 'installer') + '" 2>nul')
        ('rmdir "' + $root + '" 2>nul')
        ('del /f /q "' + $cleanup + '" 2>nul')
    )
    Set-Content -LiteralPath $cleanup -Value ($lines -join "`r`n") -Encoding ASCII
    try { Start-NativeProcess -FilePath (Join-Path $env:SystemRoot 'System32\cmd.exe') -Arguments ('/d /c ' + (Protect-Argument $cleanup)) | Out-Null }
    catch { Write-Log -Message "The final cleanup step could not be scheduled: $($_.Exception.Message)" -Level Warn }

    Set-ProgressValue 100
    Set-Status 'REA uninstalled'
    return [pscustomobject]@{
        Ok      = ($failed.Count -eq 0)
        Root    = $root
        Removed = $removed.ToArray()
        Kept    = $kept.ToArray()
        Failed  = $failed.ToArray()
        LogFile = $script:LogFile
    }
}

# ---------------------------------------------------------------------------
# Console entry point (used for automation and for our own tests)
# ---------------------------------------------------------------------------

function Invoke-ConsoleMode {
    $options = @{
        Root              = $(if ($RootDir) { $RootDir } else { $script:DefaultRoot })
        SourceId          = $SourceId
        SourceUrl         = $SourceUrl
        SourceRef         = $(if ($SourceRef -eq '') { '' } else { $SourceRef })
        Port              = $Port
        ConsentNodeDownload = [bool]$ConsentNodeDownload
        OmitOptional      = [bool]$OmitOptional
        IgnoreScripts     = [bool]$IgnoreScripts
        RestoreNative     = [bool]$RestoreNative
        BuildWindowsNative = [bool]$BuildWindowsNative
        NoShortcut        = [bool]$NoShortcut
        RemoveUserData    = [bool]$RemoveUserData
        Force             = [bool]$Force
        InstanceId        = ''
    }

    switch ($Mode) {
        'Detect' {
            $instances = Get-DetectedInstances
            if (-not $instances) { Write-Host 'No REA installations were detected.' }
            foreach ($i in $instances) {
                Write-Host ("{0,-12} {1,-45} {2}" -f $i.Status, $i.Root, $i.Detail)
            }
            Write-Host ''
            Write-Host 'Node.js:'
            foreach ($n in (Get-NodeInventory)) {
                Write-Host ("  {0,-12} {1,-45} {2} npm={3}" -f $n.Version, $n.Path, $n.Compatible, $n.NpmVersion)
            }
            return 0
        }
        'Install' {
            $result = Invoke-InstallEngine -Options $options
            Write-Host ''
            Write-Host "Installed REA $($result.AppVersion) at $($result.Root)"
            Write-Host "Source: $($result.SourceLabel) $($result.SourceUrl) @ $($result.Revision)"
            Write-Host "Runtime: Node.js $($result.NodeVersion) ($($result.NodeMode)) at $($result.NodePath)"
            Write-Host "MCP: $($result.Handshake)"
            Write-Host "Log: $($result.LogFile)"
            return 0
        }
        'Repair' {
            $result = Invoke-RepairEngine -Options $options
            Write-Host "Repaired REA $($result.AppVersion) at $($result.Root)"
            return 0
        }
        'Update' {
            $result = Invoke-UpdateEngine -Options $options
            if ($result.Changed) { Write-Host "Updated to $($result.AppVersion) at $($result.Revision)" }
            else { Write-Host "Already up to date at $($result.Revision) ($($result.AppVersion))" }
            return 0
        }
        'ChangeSource' {
            $result = Invoke-ChangeSourceEngine -Options $options
            Write-Host "Source changed: REA $($result.AppVersion) at $($result.Revision)"
            Write-Host "Previous checkout: $($result.Backup)"
            return 0
        }
        'ConfigurePorts' {
            $result = Invoke-ConfigurePortsEngine -Options $options
            Write-Host "Port saved: $($result.Url) (was $($result.Previous))"
            return 0
        }
        'Uninstall' {
            $result = Invoke-UninstallEngine -Options $options
            Write-Host "Uninstalled REA from $($result.Root)"
            if ($result.Kept.Count) { Write-Host ("Kept: " + ($result.Kept -join '; ')) }
            if ($result.Failed.Count) { Write-Host ("Could not remove: " + ($result.Failed -join '; ')); return 2 }
            return 0
        }
        default {
            throw "Mode '$Mode' has no console implementation. Use -Mode Wizard for the GUI."
        }
    }
}

# ---------------------------------------------------------------------------
# GUI
# ---------------------------------------------------------------------------

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$script:Pages = @()
$script:PageIndex = 0

function Show-Wizard {
    [System.Windows.Forms.Application]::EnableVisualStyles()

    $form = New-Object System.Windows.Forms.Form
    $form.Text = "REA Setup $($script:InstallerVersion)"
    $form.StartPosition = 'CenterScreen'
    $form.ClientSize = New-Object System.Drawing.Size(1000, 700)
    $form.MinimumSize = New-Object System.Drawing.Size(900, 640)
    $form.Font = New-Object System.Drawing.Font('Segoe UI', 9)
    $form.BackColor = [System.Drawing.Color]::FromArgb(248, 248, 250)

    $header = New-Object System.Windows.Forms.Panel
    $header.Dock = 'Top'
    $header.Height = 76
    $header.BackColor = [System.Drawing.Color]::FromArgb(24, 28, 38)
    $form.Controls.Add($header)

    $title = New-Object System.Windows.Forms.Label
    $title.Text = 'REA Setup'
    $title.ForeColor = [System.Drawing.Color]::White
    $title.BackColor = $header.BackColor
    $title.Font = New-Object System.Drawing.Font('Segoe UI', 16, [System.Drawing.FontStyle]::Bold)
    $title.AutoSize = $true
    $title.Location = New-Object System.Drawing.Point(22, 14)
    $header.Controls.Add($title)

    $subtitle = New-Object System.Windows.Forms.Label
    $subtitle.Text = 'Installs the REA reverse-engineering tool from the selected source repository.'
    $subtitle.ForeColor = [System.Drawing.Color]::FromArgb(178, 186, 200)
    $subtitle.BackColor = $header.BackColor
    $subtitle.AutoSize = $true
    $subtitle.Location = New-Object System.Drawing.Point(24, 44)
    $header.Controls.Add($subtitle)

    $footer = New-Object System.Windows.Forms.Panel
    $footer.Dock = 'Bottom'
    $footer.Height = 64
    $footer.BackColor = [System.Drawing.Color]::White
    $form.Controls.Add($footer)

    $status = New-Object System.Windows.Forms.Label
    $status.Text = 'Choose an action.'
    $status.AutoEllipsis = $true
    $status.ForeColor = [System.Drawing.Color]::FromArgb(70, 76, 90)
    $status.Location = New-Object System.Drawing.Point(22, 22)
    $status.Size = New-Object System.Drawing.Size(620, 20)
    $footer.Controls.Add($status)
    $script:UiStatus = $status

    $btnBack = New-Object System.Windows.Forms.Button
    $btnBack.Text = '< Back'
    $btnBack.Size = New-Object System.Drawing.Size(96, 30)
    $btnBack.Location = New-Object System.Drawing.Point(672, 17)
    $footer.Controls.Add($btnBack)

    $btnNext = New-Object System.Windows.Forms.Button
    $btnNext.Text = 'Next >'
    $btnNext.Size = New-Object System.Drawing.Size(108, 30)
    $btnNext.Location = New-Object System.Drawing.Point(776, 17)
    $btnNext.BackColor = [System.Drawing.Color]::FromArgb(56, 120, 235)
    $btnNext.ForeColor = [System.Drawing.Color]::White
    $btnNext.FlatStyle = 'Flat'
    $footer.Controls.Add($btnNext)

    $btnCancel = New-Object System.Windows.Forms.Button
    $btnCancel.Text = 'Cancel'
    $btnCancel.Size = New-Object System.Drawing.Size(96, 30)
    $btnCancel.Location = New-Object System.Drawing.Point(892, 17)
    $footer.Controls.Add($btnCancel)

    $body = New-Object System.Windows.Forms.Panel
    $body.Dock = 'Fill'
    $body.Padding = New-Object System.Windows.Forms.Padding(18)
    $form.Controls.Add($body)
    $body.BringToFront()

    function New-Page {
        param([string]$Heading, [string]$Caption)
        $panel = New-Object System.Windows.Forms.Panel
        $panel.Dock = 'Fill'
        $panel.Visible = $false
        $h = New-Object System.Windows.Forms.Label
        $h.Text = $Heading
        $h.Font = New-Object System.Drawing.Font('Segoe UI Semibold', 13)
        $h.AutoSize = $true
        $h.Location = New-Object System.Drawing.Point(6, 4)
        $panel.Controls.Add($h)
        $c = New-Object System.Windows.Forms.Label
        $c.Text = $Caption
        $c.ForeColor = [System.Drawing.Color]::FromArgb(96, 102, 116)
        $c.AutoSize = $false
        $c.Size = New-Object System.Drawing.Size(930, 38)
        $c.Location = New-Object System.Drawing.Point(8, 36)
        $panel.Controls.Add($c)
        $body.Controls.Add($panel)
        $script:Pages += $panel
        return $panel
    }

    # --- Page 0: action -------------------------------------------------
    $p0 = New-Page 'What would you like to do?' 'REA is installed for the current user only; no administrator rights are needed.'

    $grpAction = New-Object System.Windows.Forms.GroupBox
    $grpAction.Text = 'Action'
    $grpAction.Location = New-Object System.Drawing.Point(8, 78)
    $grpAction.Size = New-Object System.Drawing.Size(430, 330)
    $p0.Controls.Add($grpAction)

    $actions = @(
        @{ Text = 'Install REA'; Value = 'install' }
        @{ Text = 'Repair an installed copy'; Value = 'repair' }
        @{ Text = 'Change source repository'; Value = 'changesource' }
        @{ Text = 'Update to the selected branch'; Value = 'update' }
        @{ Text = 'Change the MCP HTTP port of an installed copy'; Value = 'configureports' }
        @{ Text = 'Uninstall'; Value = 'uninstall' }
    )
    $y = 26
    $script:ActionRadios = @()
    foreach ($a in $actions) {
        $rb = New-Object System.Windows.Forms.RadioButton
        $rb.Text = $a.Text
        $rb.Tag = $a.Value
        $rb.Location = New-Object System.Drawing.Point(16, $y)
        $rb.Size = New-Object System.Drawing.Size(360, 24)
        $grpAction.Controls.Add($rb)
        $script:ActionRadios += $rb
        $y += 34
    }
    $script:ActionRadios[0].Checked = $true

    $lblHint = New-Object System.Windows.Forms.Label
    $lblHint.Location = New-Object System.Drawing.Point(16, 218)
    $lblHint.Size = New-Object System.Drawing.Size(396, 100)
    $lblHint.ForeColor = [System.Drawing.Color]::FromArgb(96, 102, 116)
    $lblHint.Text = "Install builds the selected source repository in the folder you choose.`r`nRepair rebuilds an existing copy without touching your data.`r`nUninstall removes only what this installer created."
    $grpAction.Controls.Add($lblHint)

    $grpInstances = New-Object System.Windows.Forms.GroupBox
    $grpInstances.Text = 'Installed copies found on this account'
    $grpInstances.Location = New-Object System.Drawing.Point(452, 78)
    $grpInstances.Size = New-Object System.Drawing.Size(520, 330)
    $p0.Controls.Add($grpInstances)

    $lstInstances = New-Object System.Windows.Forms.ListBox
    $lstInstances.Location = New-Object System.Drawing.Point(14, 24)
    $lstInstances.Size = New-Object System.Drawing.Size(492, 250)
    $lstInstances.IntegralHeight = $false
    $grpInstances.Controls.Add($lstInstances)

    $btnRefresh = New-Object System.Windows.Forms.Button
    $btnRefresh.Text = 'Refresh'
    $btnRefresh.Location = New-Object System.Drawing.Point(14, 284)
    $btnRefresh.Size = New-Object System.Drawing.Size(96, 28)
    $grpInstances.Controls.Add($btnRefresh)

    $script:InstanceList = $lstInstances
    $script:InstanceData = @()

    $refreshInstances = {
        $script:InstanceList.Items.Clear()
        $script:InstanceData = @(Get-DetectedInstances)
        if ($script:InstanceData.Count -eq 0) {
            [void]$script:InstanceList.Items.Add('No installed copy was found.')
        } else {
            foreach ($i in $script:InstanceData) {
                [void]$script:InstanceList.Items.Add(('{0}  |  {1}  |  {2}' -f $i.Root, $i.Status, $i.Detail))
            }
        }
    }
    $btnRefresh.Add_Click($refreshInstances)
    & $refreshInstances

    # --- Page 1: source -------------------------------------------------
    $p1 = New-Page 'Source repository' 'REA is built from the source you choose. The fork you asked for is selected first.'

    $grpSource = New-Object System.Windows.Forms.GroupBox
    $grpSource.Text = 'Repository'
    $grpSource.Location = New-Object System.Drawing.Point(8, 78)
    $grpSource.Size = New-Object System.Drawing.Size(964, 210)
    $p1.Controls.Add($grpSource)

    $script:SourceRadios = @()
    $y = 26
    foreach ($s in $script:Sources) {
        $rb = New-Object System.Windows.Forms.RadioButton
        $rb.Tag = $s.Id
        $rb.Text = if ($s.Url) { '{0}: {1}' -f $s.Label, $s.Url } else { '{0} (enter a URL below)' -f $s.Label }
        $rb.Location = New-Object System.Drawing.Point(16, $y)
        $rb.Size = New-Object System.Drawing.Size(700, 22)
        if ($s.Default) { $rb.Checked = $true }
        $grpSource.Controls.Add($rb)
        $script:SourceRadios += $rb
        $note = New-Object System.Windows.Forms.Label
        $note.Text = $s.Note
        $note.ForeColor = [System.Drawing.Color]::FromArgb(120, 126, 140)
        $note.Location = New-Object System.Drawing.Point(36, ($y + 20))
        $note.Size = New-Object System.Drawing.Size(880, 18)
        $grpSource.Controls.Add($note)
        $y += 52
    }

    $lblUrl = New-Object System.Windows.Forms.Label
    $lblUrl.Text = 'URL'
    $lblUrl.Location = New-Object System.Drawing.Point(16, 176)
    $lblUrl.Size = New-Object System.Drawing.Size(40, 20)
    $grpSource.Controls.Add($lblUrl)

    $txtUrl = New-Object System.Windows.Forms.TextBox
    $txtUrl.Location = New-Object System.Drawing.Point(60, 174)
    $txtUrl.Size = New-Object System.Drawing.Size(560, 24)
    $grpSource.Controls.Add($txtUrl)

    $lblRef = New-Object System.Windows.Forms.Label
    $lblRef.Text = 'Branch or tag'
    $lblRef.Location = New-Object System.Drawing.Point(636, 176)
    $lblRef.Size = New-Object System.Drawing.Size(90, 20)
    $grpSource.Controls.Add($lblRef)

    $txtRef = New-Object System.Windows.Forms.TextBox
    $txtRef.Location = New-Object System.Drawing.Point(730, 174)
    $txtRef.Size = New-Object System.Drawing.Size(120, 24)
    $txtRef.Text = 'main'
    $grpSource.Controls.Add($txtRef)

    $btnRecheck = New-Object System.Windows.Forms.Button
    $btnRecheck.Text = 'Check source'
    $btnRecheck.Location = New-Object System.Drawing.Point(860, 172)
    $btnRecheck.Size = New-Object System.Drawing.Size(88, 28)
    $grpSource.Controls.Add($btnRecheck)

    $lblSourceStatus = New-Object System.Windows.Forms.Label
    $lblSourceStatus.Location = New-Object System.Drawing.Point(16, 300)
    $lblSourceStatus.Size = New-Object System.Drawing.Size(940, 60)
    $lblSourceStatus.ForeColor = [System.Drawing.Color]::FromArgb(60, 66, 80)
    $lblSourceStatus.Text = 'Not checked yet.'
    $p1.Controls.Add($lblSourceStatus)

    $lblCred = New-Object System.Windows.Forms.Label
    $lblCred.Location = New-Object System.Drawing.Point(16, 366)
    $lblCred.Size = New-Object System.Drawing.Size(940, 90)
    $lblCred.ForeColor = [System.Drawing.Color]::FromArgb(96, 102, 116)
    $lblCred.Text = "Private repositories work through the credentials git already uses on this account (Git Credential Manager, gh, or SSH). This installer never asks for, stores or logs a token. If access fails, sign in with your usual git tool and choose Check source again."
    $p1.Controls.Add($lblCred)

    $syncSource = {
        $selected = $script:SourceRadios | Where-Object { $_.Checked } | Select-Object -First 1
        if (-not $selected) { return }
        $id = $selected.Tag
        $entry = $script:Sources | Where-Object { $_.Id -eq $id } | Select-Object -First 1
        if ($entry -and $entry.Url -and $txtUrl.Text.Trim() -eq '') { $txtUrl.Text = $entry.Url }
        elseif ($entry -and $entry.Url) { $txtUrl.Text = $entry.Url }
        if ($id -eq 'custom') { $txtUrl.ReadOnly = $false; $txtUrl.Focus() } else { $txtUrl.ReadOnly = $true }
    }
    foreach ($rb in $script:SourceRadios) { $rb.Add_CheckedChanged($syncSource) }
    & $syncSource

    $btnRecheck.Add_Click({
            $url = $txtUrl.Text.Trim()
            if ($url -notmatch '^https://') { $lblSourceStatus.Text = 'Enter an https:// repository URL.'; return }
            $lblSourceStatus.Text = 'Checking...'
            [System.Windows.Forms.Application]::DoEvents()
            try {
                $ref = $txtRef.Text.Trim()
                $sha = Get-RemoteRevision -Url $url -Ref $ref
                if ($sha) {
                    $lblSourceStatus.Text = "Reachable. $url ref '$ref' resolves to $sha"
                } else {
                    $lblSourceStatus.Text = "The repository answered but '$ref' did not resolve. Check the branch or tag name, or your access to a private repository."
                }
            } catch {
                $lblSourceStatus.Text = "Could not reach the repository: $($_.Exception.Message)"
            }
        })

    # --- Page 2: location ----------------------------------------------
    $p2 = New-Page 'Installation folder' 'A dedicated folder is recommended. The default is C:\rea.'

    $lblPath = New-Object System.Windows.Forms.Label
    $lblPath.Text = 'Install in'
    $lblPath.Location = New-Object System.Drawing.Point(8, 86)
    $lblPath.Size = New-Object System.Drawing.Size(60, 20)
    $p2.Controls.Add($lblPath)

    $txtPath = New-Object System.Windows.Forms.TextBox
    $txtPath.Location = New-Object System.Drawing.Point(72, 84)
    $txtPath.Size = New-Object System.Drawing.Size(660, 24)
    $txtPath.Text = $script:DefaultRoot
    $p2.Controls.Add($txtPath)

    $btnBrowse = New-Object System.Windows.Forms.Button
    $btnBrowse.Text = 'Browse...'
    $btnBrowse.Location = New-Object System.Drawing.Point(744, 82)
    $btnBrowse.Size = New-Object System.Drawing.Size(96, 28)
    $p2.Controls.Add($btnBrowse)

    $btnBrowse.Add_Click({
            $dialog = New-Object System.Windows.Forms.FolderBrowserDialog
            $dialog.Description = 'Choose the folder that will hold this REA installation.'
            $dialog.ShowNewFolderButton = $true
            if ($dialog.ShowDialog() -eq 'OK') { $txtPath.Text = $dialog.SelectedPath }
        })

    $lblPathInfo = New-Object System.Windows.Forms.Label
    $lblPathInfo.Location = New-Object System.Drawing.Point(8, 122)
    $lblPathInfo.Size = New-Object System.Drawing.Size(940, 120)
    $lblPathInfo.ForeColor = [System.Drawing.Color]::FromArgb(96, 102, 116)
    $lblPathInfo.Text = "The installer owns everything inside this folder. Choose an empty or new folder; an existing REA installation is never overwritten.`r`n`r`nRoughly 5 GB of free space is needed for the source checkout, locked dependencies, build output and the local npm cache."
    $p2.Controls.Add($lblPathInfo)

    $lblPathWarn = New-Object System.Windows.Forms.Label
    $lblPathWarn.Location = New-Object System.Drawing.Point(8, 246)
    $lblPathWarn.Size = New-Object System.Drawing.Size(940, 60)
    $lblPathWarn.ForeColor = [System.Drawing.Color]::FromArgb(170, 70, 60)
    $lblPathWarn.Text = ''
    $p2.Controls.Add($lblPathWarn)

    # --- Page 3: requirements ------------------------------------------
    $p3 = New-Page 'Requirements and optional components' 'Only what REA needs is installed. Nothing system-wide is changed.'

    $lstRequirements = New-Object System.Windows.Forms.ListView
    $lstRequirements.Location = New-Object System.Drawing.Point(8, 80)
    $lstRequirements.Size = New-Object System.Drawing.Size(964, 250)
    $lstRequirements.View = 'Details'
    $lstRequirements.FullRowSelect = $true
    $lstRequirements.GridLines = $true
    $lstRequirements.Columns.Add('Component', 210) | Out-Null
    $lstRequirements.Columns.Add('Status', 330) | Out-Null
    $lstRequirements.Columns.Add('Handled by', 410) | Out-Null
    $p3.Controls.Add($lstRequirements)
    $script:RequirementsList = $lstRequirements

    $chkLocalNode = New-Object System.Windows.Forms.CheckBox
    $chkLocalNode.Text = 'If no compatible Node.js is found, download an application-local Node.js 24.22.1 runtime (inside this install folder, HTTPS + SHA-256 verified)'
    $chkLocalNode.Location = New-Object System.Drawing.Point(10, 342)
    $chkLocalNode.Size = New-Object System.Drawing.Size(950, 24)
    $p3.Controls.Add($chkLocalNode)
    $script:ChkLocalNode = $chkLocalNode

    $chkOmitOptional = New-Object System.Windows.Forms.CheckBox
    $chkOmitOptional.Text = 'Skip optional native dependencies (Frida instrumentation bindings). Core analysis still works without them.'
    $chkOmitOptional.Location = New-Object System.Drawing.Point(10, 372)
    $chkOmitOptional.Size = New-Object System.Drawing.Size(950, 24)
    $p3.Controls.Add($chkOmitOptional)
    $script:ChkOmitOptional = $chkOmitOptional

    $chkNative = New-Object System.Windows.Forms.CheckBox
    $chkNative.Text = 'Restore the Windows native addon from the matching published rea-agents package (verified by the repository''s own artifact check; needed for Windows-native controls and for npm run build:cached)'
    $chkNative.Location = New-Object System.Drawing.Point(10, 402)
    $chkNative.Size = New-Object System.Drawing.Size(950, 44)
    $chkNative.Checked = $true
    $p3.Controls.Add($chkNative)
    $script:ChkNative = $chkNative

    $btnRescan = New-Object System.Windows.Forms.Button
    $btnRescan.Text = 'Scan again'
    $btnRescan.Location = New-Object System.Drawing.Point(10, 454)
    $btnRescan.Size = New-Object System.Drawing.Size(110, 30)
    $p3.Controls.Add($btnRescan)

    $lblReqNote = New-Object System.Windows.Forms.Label
    $lblReqNote.Location = New-Object System.Drawing.Point(10, 496)
    $lblReqNote.Size = New-Object System.Drawing.Size(940, 110)
    $lblReqNote.ForeColor = [System.Drawing.Color]::FromArgb(96, 102, 116)
    $lblReqNote.Text = "Analysis engines (Hopper, Ghidra, IDA, Kuna) are bring-your-own: this installer only reports what it can see and never installs or upgrades them. Java, Python and other engines keep their own licences and their own updates."
    $p3.Controls.Add($lblReqNote)

    $scanRequirements = {
        $script:RequirementsList.Items.Clear()
        $nodeInv = Get-NodeInventory
        $compatible = $nodeInv | Where-Object { $_.Compatible -and $_.HasNpm } | Select-Object -First 1
        $nodeRow = New-Object System.Windows.Forms.ListViewItem('Node.js')
        if ($nodeInv.Count -eq 0) {
            [void]$nodeRow.SubItems.Add('Not found (REA needs 22.23.4+, 24.22.1+ or 26.12.1+)')
            [void]$nodeRow.SubItems.Add($(if ($chkLocalNode.Checked) { 'Downloaded into this folder' } else { 'Tick the local runtime option, or install Node.js' }))
        } else {
            $summary = ($nodeInv | ForEach-Object { "$($_.Version)$(if ($_.Compatible) { '' } else { ' (unsupported)' })" }) -join ', '
            [void]$nodeRow.SubItems.Add($summary)
            if ($compatible) {
                [void]$nodeRow.SubItems.Add("Reused: $($compatible.Path)")
            } else {
                [void]$nodeRow.SubItems.Add('No compatible version; install Node.js or use the local runtime')
            }
        }
        [void]$script:RequirementsList.Items.Add($nodeRow)

        $gitRow = New-Object System.Windows.Forms.ListViewItem('Git')
        $git = Get-GitVersion
        [void]$gitRow.SubItems.Add($(if ($git) { $git } else { 'Not found' }))
        [void]$gitRow.SubItems.Add($(if ($git) { 'Reused (needed to download the source)' } else { 'Required: install Git for Windows first' }))
        [void]$script:RequirementsList.Items.Add($gitRow)

        $diskRow = New-Object System.Windows.Forms.ListViewItem('Disk space')
        $free = Get-FreeSpaceMb $txtPath.Text
        [void]$diskRow.SubItems.Add($(if ($free -ge 0) { "$([math]::Round($free / 1024, 1)) GB free on that drive" } else { 'Unknown' }))
        [void]$diskRow.SubItems.Add('About 5 GB is used by the source, dependencies and build output')
        [void]$script:RequirementsList.Items.Add($diskRow)

        $nativeRow = New-Object System.Windows.Forms.ListViewItem('Windows native addon')
        [void]$nativeRow.SubItems.Add('Not in a source checkout (native/windows/build is ignored by Git)')
        [void]$nativeRow.SubItems.Add($(if ($chkNative.Checked) { 'Restored from the matching published package and verified' } else { 'Skipped - native controls unavailable' }))
        [void]$script:RequirementsList.Items.Add($nativeRow)

        foreach ($engine in @(
                @{ Name = 'Hopper'; Test = { Test-Path (Join-Path $env:LOCALAPPDATA 'Programs\Hopper Disassembler.app') -or (Test-Path (Join-Path $env:ProgramFiles 'Hopper Disassembler v4')) } }
                @{ Name = 'Ghidra'; Test = { (Test-Path (Join-Path $env:USERPROFILE 'ghidra')) -or (Test-Path 'C:\ghidra') -or [bool]$env:GHIDRA_INSTALL_DIR } }
                @{ Name = 'IDA Pro'; Test = { (Test-Path (Join-Path $env:ProgramFiles 'IDA*')) -or [bool]$env:REA_IDA_MCP_CONFIG } }
                @{ Name = 'Kuna'; Test = { (Test-Path (Join-Path $env:LOCALAPPDATA 'kuna')) } }
            )) {
            $found = $false
            try { $found = [bool](& $engine.Test) } catch { }
            $row = New-Object System.Windows.Forms.ListViewItem(('Analysis engine: ' + $engine.Name))
            [void]$row.SubItems.Add($(if ($found) { 'Detected' } else { 'Not detected (optional)' }))
            [void]$row.SubItems.Add('Bring your own; never installed or upgraded here')
            [void]$script:RequirementsList.Items.Add($row)
        }

        $chkLocalNode.Enabled = -not [bool]$compatible
        if ($compatible) { $chkLocalNode.Checked = $false }
    }
    $btnRescan.Add_Click($scanRequirements)
    $chkLocalNode.Add_CheckedChanged({ })

    # --- Page 4: ports --------------------------------------------------
    $p4 = New-Page 'Ports / network' 'REA runs as a stdio MCP server by default. One optional listener can be given a fixed port.'

    $grpPort = New-Object System.Windows.Forms.GroupBox
    $grpPort.Text = 'REA MCP server over streamable HTTP (rea mcp --http)'
    $grpPort.Location = New-Object System.Drawing.Point(8, 78)
    $grpPort.Size = New-Object System.Drawing.Size(964, 250)
    $p4.Controls.Add($grpPort)

    $lblService = New-Object System.Windows.Forms.Label
    $lblService.Location = New-Object System.Drawing.Point(16, 26)
    $lblService.Size = New-Object System.Drawing.Size(920, 60)
    $lblService.Text = "Service: REA MCP (streamable HTTP), path /mcp, TCP.`r`nBind address: 127.0.0.1 - loopback only. A non-loopback bind also needs --allowed-hosts and is not offered here."
    $grpPort.Controls.Add($lblService)

    $lblMode = New-Object System.Windows.Forms.Label
    $lblMode.Text = 'Port mode'
    $lblMode.Location = New-Object System.Drawing.Point(16, 96)
    $lblMode.Size = New-Object System.Drawing.Size(70, 20)
    $grpPort.Controls.Add($lblMode)

    $cmbMode = New-Object System.Windows.Forms.ComboBox
    $cmbMode.DropDownStyle = 'DropDownList'
    $cmbMode.Location = New-Object System.Drawing.Point(92, 94)
    $cmbMode.Size = New-Object System.Drawing.Size(300, 24)
    [void]$cmbMode.Items.Add('Automatic (free port chosen at launch)')
    [void]$cmbMode.Items.Add('Fixed port')
    $cmbMode.SelectedIndex = 0
    $grpPort.Controls.Add($cmbMode)

    $lblPort = New-Object System.Windows.Forms.Label
    $lblPort.Text = 'Port'
    $lblPort.Location = New-Object System.Drawing.Point(410, 96)
    $lblPort.Size = New-Object System.Drawing.Size(40, 20)
    $grpPort.Controls.Add($lblPort)

    $numPort = New-Object System.Windows.Forms.NumericUpDown
    $numPort.Minimum = 1
    $numPort.Maximum = 65535
    $numPort.Value = 18765
    $numPort.Location = New-Object System.Drawing.Point(452, 94)
    $numPort.Size = New-Object System.Drawing.Size(90, 24)
    $numPort.Enabled = $false
    $grpPort.Controls.Add($numPort)

    $btnPortDefault = New-Object System.Windows.Forms.Button
    $btnPortDefault.Text = 'Use default'
    $btnPortDefault.Location = New-Object System.Drawing.Point(556, 92)
    $btnPortDefault.Size = New-Object System.Drawing.Size(96, 28)
    $grpPort.Controls.Add($btnPortDefault)

    $btnPortAuto = New-Object System.Windows.Forms.Button
    $btnPortAuto.Text = 'Auto-select'
    $btnPortAuto.Location = New-Object System.Drawing.Point(660, 92)
    $btnPortAuto.Size = New-Object System.Drawing.Size(96, 28)
    $grpPort.Controls.Add($btnPortAuto)

    $btnPortCheck = New-Object System.Windows.Forms.Button
    $btnPortCheck.Text = 'Recheck'
    $btnPortCheck.Location = New-Object System.Drawing.Point(764, 92)
    $btnPortCheck.Size = New-Object System.Drawing.Size(96, 28)
    $grpPort.Controls.Add($btnPortCheck)

    $lblPortStatus = New-Object System.Windows.Forms.Label
    $lblPortStatus.Location = New-Object System.Drawing.Point(16, 136)
    $lblPortStatus.Size = New-Object System.Drawing.Size(930, 80)
    $lblPortStatus.ForeColor = [System.Drawing.Color]::FromArgb(60, 66, 80)
    $lblPortStatus.Text = 'Automatic: the server asks Windows for a free port when it starts and prints the URL.'
    $grpPort.Controls.Add($lblPortStatus)

    $lblPortNote = New-Object System.Windows.Forms.Label
    $lblPortNote.Location = New-Object System.Drawing.Point(8, 340)
    $lblPortNote.Size = New-Object System.Drawing.Size(950, 120)
    $lblPortNote.ForeColor = [System.Drawing.Color]::FromArgb(96, 102, 116)
    $lblPortNote.Text = "The saved value is written to the installation manifest and used by REA-MCP-HTTP.cmd through --port. A preflight check cannot reserve the port; if it is taken when the server starts, REA reports the bind error and you can change the port and try again. Nothing here stops another program or binds a public interface."
    $p4.Controls.Add($lblPortNote)

    $updatePortStatus = {
        if ($cmbMode.SelectedIndex -eq 1) {
            $p = [int]$numPort.Value
            $numPort.Enabled = $true
            if (Test-PortFree -HostName '127.0.0.1' -Port $p) {
                $lblPortStatus.Text = "Port $p is free on 127.0.0.1. URL: http://127.0.0.1:$p/mcp"
            } else {
                $suggest = Get-AvailablePort -HostName '127.0.0.1' -StartAt 18765
                $lblPortStatus.Text = "Port $p is already in use on 127.0.0.1. Choose another port (for example $suggest) with Auto-select or by typing one."
            }
        } else {
            $numPort.Enabled = $false
            $lblPortStatus.Text = 'Automatic: the server asks Windows for a free port when it starts and prints the URL.'
        }
    }
    $cmbMode.Add_SelectedIndexChanged($updatePortStatus)
    $numPort.Add_ValueChanged($updatePortStatus)
    $btnPortDefault.Add_Click({ $cmbMode.SelectedIndex = 0; & $updatePortStatus })
    $btnPortAuto.Add_Click({
            $suggest = Get-AvailablePort -HostName '127.0.0.1' -StartAt 18765
            $cmbMode.SelectedIndex = 1
            $numPort.Value = $suggest
            & $updatePortStatus
        })
    $btnPortCheck.Add_Click({ & $updatePortStatus })

    # --- Page 5: review -------------------------------------------------
    $p5 = New-Page 'Review' 'Nothing has been changed yet. Check the plan, then choose Install.'

    $txtReview = New-Object System.Windows.Forms.TextBox
    $txtReview.Multiline = $true
    $txtReview.ReadOnly = $true
    $txtReview.ScrollBars = 'Vertical'
    $txtReview.Location = New-Object System.Drawing.Point(8, 78)
    $txtReview.Size = New-Object System.Drawing.Size(964, 470)
    $txtReview.Font = New-Object System.Drawing.Font('Consolas', 9.5)
    $txtReview.BackColor = [System.Drawing.Color]::White
    $p5.Controls.Add($txtReview)
    $script:ReviewBox = $txtReview

    # --- Page 6: progress ----------------------------------------------
    $p6 = New-Page 'Working' 'This step downloads and builds. It can take a while; the log below is live.'

    $script:UiProgress = New-Object System.Windows.Forms.ProgressBar
    $script:UiProgress.Location = New-Object System.Drawing.Point(8, 80)
    $script:UiProgress.Size = New-Object System.Drawing.Size(964, 22)
    $script:UiProgress.Minimum = 0
    $script:UiProgress.Maximum = 100
    $p6.Controls.Add($script:UiProgress)

    $log = New-Object System.Windows.Forms.TextBox
    $log.Multiline = $true
    $log.ReadOnly = $true
    $log.ScrollBars = 'Both'
    $log.WordWrap = $false
    $log.Location = New-Object System.Drawing.Point(8, 112)
    $log.Size = New-Object System.Drawing.Size(964, 436)
    $log.Font = New-Object System.Drawing.Font('Consolas', 8.5)
    $log.BackColor = [System.Drawing.Color]::FromArgb(18, 20, 26)
    $log.ForeColor = [System.Drawing.Color]::FromArgb(214, 220, 232)
    $p6.Controls.Add($log)
    $script:UiLog = $log

    $btnCopyLog = New-Object System.Windows.Forms.Button
    $btnCopyLog.Text = 'Copy log'
    $btnCopyLog.Location = New-Object System.Drawing.Point(8, 556)
    $btnCopyLog.Size = New-Object System.Drawing.Size(96, 28)
    $p6.Controls.Add($btnCopyLog)
    $btnCopyLog.Add_Click({
            try { [System.Windows.Forms.Clipboard]::SetText($script:UiLog.Text + "`r`nLog file: " + $script:LogFile) } catch { }
        })

    $lblLogPath = New-Object System.Windows.Forms.Label
    $lblLogPath.Location = New-Object System.Drawing.Point(112, 562)
    $lblLogPath.Size = New-Object System.Drawing.Size(860, 20)
    $lblLogPath.ForeColor = [System.Drawing.Color]::FromArgb(96, 102, 116)
    $lblLogPath.Text = ''
    $p6.Controls.Add($lblLogPath)
    $script:LogPathLabel = $lblLogPath

    # --- Page 7: completion --------------------------------------------
    $p7 = New-Page 'Finished' 'The result below is this installer own verification, not a guess.'

    $txtDone = New-Object System.Windows.Forms.TextBox
    $txtDone.Multiline = $true
    $txtDone.ReadOnly = $true
    $txtDone.ScrollBars = 'Vertical'
    $txtDone.Location = New-Object System.Drawing.Point(8, 78)
    $txtDone.Size = New-Object System.Drawing.Size(964, 360)
    $txtDone.Font = New-Object System.Drawing.Font('Consolas', 9.5)
    $txtDone.BackColor = [System.Drawing.Color]::White
    $p7.Controls.Add($txtDone)
    $script:DoneBox = $txtDone

    $btnRun = New-Object System.Windows.Forms.Button
    $btnRun.Text = 'Open REA'
    $btnRun.Location = New-Object System.Drawing.Point(8, 452)
    $btnRun.Size = New-Object System.Drawing.Size(120, 32)
    $btnRun.BackColor = [System.Drawing.Color]::FromArgb(56, 120, 235)
    $btnRun.ForeColor = [System.Drawing.Color]::White
    $btnRun.FlatStyle = 'Flat'
    $p7.Controls.Add($btnRun)

    $btnOpenFolder = New-Object System.Windows.Forms.Button
    $btnOpenFolder.Text = 'Open folder'
    $btnOpenFolder.Location = New-Object System.Drawing.Point(136, 452)
    $btnOpenFolder.Size = New-Object System.Drawing.Size(120, 32)
    $p7.Controls.Add($btnOpenFolder)

    $btnOpenLog = New-Object System.Windows.Forms.Button
    $btnOpenLog.Text = 'Open log'
    $btnOpenLog.Location = New-Object System.Drawing.Point(264, 452)
    $btnOpenLog.Size = New-Object System.Drawing.Size(120, 32)
    $p7.Controls.Add($btnOpenLog)

    $btnRun.Add_Click({
            $root = $script:State.Root
            $launcher = Join-Path $root 'REA.cmd'
            if (Test-Path -LiteralPath $launcher) {
                $comspec = Join-Path $env:SystemRoot 'System32\cmd.exe'
                Start-NativeProcess -FilePath $comspec -Arguments ('/k ' + (Protect-Argument $launcher) + ' --help') -WorkingDirectory $root -UseShell | Out-Null
            }
        })
    $btnOpenFolder.Add_Click({
            if ($script:State.Root -and (Test-Path $script:State.Root)) {
                Start-NativeProcess -FilePath 'explorer.exe' -Arguments (Protect-Argument $script:State.Root) -UseShell | Out-Null
            }
        })
    $btnOpenLog.Add_Click({
            if ($script:LogFile -and (Test-Path $script:LogFile)) {
                Start-NativeProcess -FilePath 'notepad.exe' -Arguments (Protect-Argument $script:LogFile) -UseShell | Out-Null
            }
        })

    # --- navigation ----------------------------------------------------
    function Show-Page {
        param([int]$Index)
        for ($i = 0; $i -lt $script:Pages.Count; $i++) { $script:Pages[$i].Visible = ($i -eq $Index) }
        $script:PageIndex = $Index
        $script:Pages[$Index].BringToFront()
        $btnBack.Enabled = ($Index -gt 0 -and $Index -lt 6)
        $btnCancel.Enabled = ($Index -le 5)
        $btnNext.Enabled = $true
        switch ($Index) {
            0 { $btnNext.Text = 'Next >' ; $script:UiStatus.Text = 'Choose an action.' }
            1 { $script:UiStatus.Text = 'Choose where REA comes from.' }
            2 { $script:UiStatus.Text = 'Choose the installation folder.' }
            3 { & $scanRequirements; $script:UiStatus.Text = 'Review the detected requirements.' }
            4 {
                if ((Get-SelectedAction) -eq 'configureports' -and $script:State.Root) {
                    $saved = Read-Manifest -Root $script:State.Root
                    if ($saved) {
                        $svc = $saved.services | Where-Object { $_.id -eq 'mcp-http' } | Select-Object -First 1
                        if ($svc -and [int]$svc.port -gt 0) { $cmbMode.SelectedIndex = 1; $numPort.Value = [int]$svc.port }
                        else { $cmbMode.SelectedIndex = 0 }
                    }
                }
                & $updatePortStatus
                if ((Get-SelectedAction) -eq 'configureports') { $script:UiStatus.Text = 'Change the saved MCP HTTP port for the selected copy.' }
                else { $script:UiStatus.Text = 'Optionally pin the MCP HTTP port.' }
            }
            5 { Update-Review; $btnNext.Text = 'Install'; $script:UiStatus.Text = 'Review, then install.' }
            6 { $btnNext.Text = 'Working...'; $btnNext.Enabled = $false; $script:UiStatus.Text = 'Installing...' }
            7 { $btnNext.Text = 'Close'; $script:UiStatus.Text = 'Finished.' }
        }
    }

    function Get-SelectedAction {
        $r = $script:ActionRadios | Where-Object { $_.Checked } | Select-Object -First 1
        if ($r) { return $r.Tag }
        return 'install'
    }

    function Update-Review {
        $action = Get-SelectedAction
        $sourceRadio = $script:SourceRadios | Where-Object { $_.Checked } | Select-Object -First 1
        $sourceId = if ($sourceRadio) { $sourceRadio.Tag } else { 'fork' }
        $sourceEntry = $script:Sources | Where-Object { $_.Id -eq $sourceId } | Select-Object -First 1
        $url = $txtUrl.Text.Trim()
        $portText = if ($cmbMode.SelectedIndex -eq 1) { "fixed $([int]$numPort.Value)" } else { 'automatic (free port at launch)' }
        $root = if ($txtPath.Text.Trim()) { ConvertTo-NormalPath $txtPath.Text } else { $script:DefaultRoot }
        $urlish = if ($cmbMode.SelectedIndex -eq 1) { "http://127.0.0.1:$([int]$numPort.Value)/mcp" } else { 'http://127.0.0.1:<assigned at launch>/mcp' }
        if ($action -eq 'configureports') {
            $script:ReviewBox.Text = (@(
                'Action            : change the saved MCP HTTP port'
                "Install folder    : $root"
                "Port mode         : $portText"
                "Resulting URL     : $urlish"
                ''
                'Only install-manifest.json and REA-MCP-HTTP.cmd are rewritten.'
                'The source checkout, dependencies, build output and user data are not touched.'
                'A running MCP server keeps its current port until you restart it.'
            ) -join "`r`n")
            return
        }
        if ($action -eq 'uninstall') {
            $script:ReviewBox.Text = (@(
                'Action            : uninstall'
                "Install folder    : $root"
                ''
                'Removed: the recorded owned paths (app, runtime, cache, logs, launchers,'
                'manifest), the Start Menu folder, and this installer folder.'
                'Kept: anything you added to the folder yourself, and the per-user data in'
                '%USERPROFILE%\.config\rea and %USERPROFILE%\.rea.'
            ) -join "`r`n")
            return
        }
        $tail = switch ($action) {
            'repair' { @(
                    'What happens next'
                    '  1. Keep the recorded source, revision and saved port.'
                    '  2. Reinstall the locked dependencies (app-local npm cache).'
                    '  3. Rebuild the runtime and verify the CLI again.'
                    '  4. Regenerate the launchers and re-verify the MCP handshake.'
                ) }
            'update' { @(
                    'What happens next'
                    '  1. git fetch the recorded ref and stop if it did not move.'
                    '  2. Check out the new revision and reinstall dependencies.'
                    '  3. Rebuild, verify, and roll back to the previous revision on failure.'
                ) }
            'changesource' { @(
                    'What happens next'
                    '  1. Download the new source into staging\ and build it there.'
                    '  2. Verify the staged build reports a version.'
                    '  3. Swap it in, keep the previous checkout for rollback, and re-verify.'
                ) }
            default { @(
                    'What happens next'
                    '  1. Download the selected repository revision and record the exact commit.'
                    '  2. Install the locked dependencies with npm ci (app-local cache).'
                    '  3. Restore and verify the Windows native addon, then build the runtime.'
                    '  4. Start the MCP server once and perform an initialize handshake.'
                    '  5. Write the manifest, launchers and a shortcut.'
                ) }
        }
        $lines = @(
            "Action            : $action"
            "Install folder    : $root"
            "Source            : $sourceId - $url"
            "Branch or tag     : $($txtRef.Text.Trim())"
            "MCP HTTP port     : $portText"
            "Local Node.js     : $(if ($chkLocalNode.Checked) { 'download if needed (24.22.1)' } else { 'not downloaded' })"
            "Optional Frida    : $(if ($chkOmitOptional.Checked) { 'skipped' } else { 'included' })"
            "Native addon      : $(if ($chkNative.Checked) { 'restore from the matching published package (verified)' } else { 'not restored - native controls unavailable' })"
            "Shortcut          : $(if (-not $NoShortcut) { 'Start Menu folder REA' } else { 'not created' })"
            ''
        ) + $tail + @(
            ''
            'This installer does not run rea setup. Connecting your agents changes their own'
            'configuration files, so it stays a separate, reviewable step afterwards (REA.cmd setup).'
        )
        $script:ReviewBox.Text = ($lines -join "`r`n")
    }

    $btnNext.Add_Click({
            if ($script:PageIndex -eq 5) {
                Start-InstallFromWizard
                return
            }
            if ($script:PageIndex -eq 7) { $form.Close(); return }
            if ($script:PageIndex -eq 0) {
                $action = Get-SelectedAction
                if ($action -ne 'install' -and $script:InstanceData.Count -gt 0) {
                    if ($script:InstanceList.SelectedIndex -ge 0 -and $script:InstanceList.SelectedIndex -lt $script:InstanceData.Count) {
                        $script:State.Root = $script:InstanceData[$script:InstanceList.SelectedIndex].Root
                        $txtPath.Text = $script:State.Root
                    }
                }
                if ($action -eq 'configureports') {
                    # Port homework only: no source, location or rebuild pages.
                    if (-not $script:State.Root) { $script:UiStatus.Text = 'Select an installed copy first.'; return }
                    $txtPath.Text = $script:State.Root
                    Show-Page 4
                    return
                }
            }
            Show-Page ($script:PageIndex + 1)
        })

    $btnBack.Add_Click({
            if ($script:PageIndex -le 0) { return }
            if ($script:PageIndex -eq 4 -and (Get-SelectedAction) -eq 'configureports') { Show-Page 0; return }
            Show-Page ($script:PageIndex - 1)
        })

    $btnCancel.Add_Click({
            if ($script:PageIndex -eq 6) {
                $script:Cancelled = $true
                $script:UiStatus.Text = 'Stopping...'
                return
            }
            $form.Close()
        })

    function Start-InstallFromWizard {
        $action = Get-SelectedAction
        $sourceRadio = $script:SourceRadios | Where-Object { $_.Checked } | Select-Object -First 1
        $sourceId = if ($sourceRadio) { $sourceRadio.Tag } else { 'fork' }
        $root = ConvertTo-NormalPath $txtPath.Text
        $script:State.Root = $root
        $script:State.OmitOptional = [bool]$chkOmitOptional.Checked

        $options = @{
            Root               = $root
            SourceId           = $sourceId
            SourceUrl          = $txtUrl.Text.Trim()
            SourceRef          = $txtRef.Text.Trim()
            Port               = $(if ($cmbMode.SelectedIndex -eq 1) { [int]$numPort.Value } else { 0 })
            ConsentNodeDownload = [bool]$chkLocalNode.Checked
            OmitOptional       = [bool]$chkOmitOptional.Checked
            BuildWindowsNative = $false
            RestoreNative      = [bool]$chkNative.Checked
            NoShortcut         = [bool]$NoShortcut
            Force              = $false
            InstanceId         = ''
        }

        # Management actions need an existing installation.
        if ($action -ne 'install') {
            if (-not $script:State.Root) { $script:UiStatus.Text = 'Select an installed copy first.'; return }
            if (-not (Read-Manifest -Root $script:State.Root)) {
                $script:UiStatus.Text = "No verified REA installation was found at $($script:State.Root)."
                return
            }
        }

        Show-Page 6
        $script:UiLog.Clear()
        $script:Cancelled = $false
        [System.Windows.Forms.Application]::DoEvents()

        try {
            if ($action -eq 'install') {
                $script:LogPathLabel.Text = 'Starting...'
                $result = Invoke-InstallEngine -Options $options
                $script:DoneBox.Text = @(
                    "Installed REA $($result.AppVersion)"
                    ''
                    "Folder   : $($result.Root)"
                    "Source   : $($result.SourceLabel) - $($result.SourceUrl)"
                    "Revision : $($result.Revision)"
                    "Runtime  : Node.js $($result.NodeVersion) ($($result.NodeMode))"
                    ''
                    "MCP check: $($result.Handshake)"
                    ''
                    'Next: Open REA, run "rea doctor", then connect your agent with "rea setup".'
                ) -join "`r`n"
            } elseif ($action -eq 'repair') {
                $result = Invoke-RepairEngine -Options $options
                $script:DoneBox.Text = "Repaired REA $($result.AppVersion) at $($result.Root)`r`n`r`nMCP check: $($result.Handshake)"
            } elseif ($action -eq 'update') {
                $result = Invoke-UpdateEngine -Options $options
                $script:DoneBox.Text = if ($result.Changed) { "Updated to REA $($result.AppVersion) at $($result.Revision)." } else { "Already up to date at $($result.Revision) (REA $($result.AppVersion))." }
            } elseif ($action -eq 'changesource') {
                $result = Invoke-ChangeSourceEngine -Options $options
                $script:DoneBox.Text = @(
                    "Source changed to REA $($result.AppVersion) at $($result.Revision)."
                    "Previous checkout kept at: $($result.Backup)"
                ) -join "`r`n"
            } elseif ($action -eq 'configureports') {
                $result = Invoke-ConfigurePortsEngine -Options $options
                $script:DoneBox.Text = @(
                    "Saved the MCP HTTP port for $($result.Root)."
                    ''
                    "Now: $($result.Url)  ($($result.Mode))"
                    "Previously: port $($result.Previous)"
                    ''
                    'REA-MCP-HTTP.cmd uses this value. A running server keeps using the old port until you restart it.'
                ) -join "`r`n"
            } elseif ($action -eq 'uninstall') {
                $result = Invoke-UninstallEngine -Options $options
                $script:DoneBox.Text = @(
                    "Removed the REA installation from $($result.Root)."
                    $(if ($result.Kept.Count) { 'Kept: ' + ($result.Kept -join '; ') } else { 'No user data was touched.' })
                    $(if ($result.Failed.Count) { 'Could not remove: ' + ($result.Failed -join '; ') } else { '' })
                ) -join "`r`n"
            }
            $script:LogPathLabel.Text = "Log file: $($script:LogFile)"
            Show-Page 7
        } catch {
            $script:DoneBox.Text = @(
                'The action did not complete.'
                ''
                $_.Exception.Message
                ''
                "Log file: $($script:LogFile)"
                "Details: $($script:UiLog.Text.Length) characters are in the log panel; use Copy log."
            ) -join "`r`n"
            $script:LogPathLabel.Text = "Log file: $($script:LogFile)"
            Show-Page 7
            $btnRun.Enabled = $false
        }
    }

    Show-Page 0
    [void]$form.ShowDialog()
}

# ---------------------------------------------------------------------------
# Entry
# ---------------------------------------------------------------------------

try {
    if ($Silent -or $Mode -ne 'Wizard') {
        if (-not $Silent) {
            # A mode other than Wizard is still usable interactively, but the
            # engine reports on the console.
            $Silent = $true
        }
        $code = Invoke-ConsoleMode
        exit $code
    }
    Show-Wizard
    exit 0
} catch {
    $message = $_.Exception.Message
    Write-Host 'REA Setup could not complete.' -ForegroundColor Red
    Write-Host $message -ForegroundColor Red
    if ($script:LogFile) { Write-Host "Log: $($script:LogFile)" }
    if ($Silent) { exit 1 }
    try {
        [System.Windows.Forms.MessageBox]::Show($message, 'REA Setup', 'OK', 'Error') | Out-Null
    } catch { }
    exit 1
}
