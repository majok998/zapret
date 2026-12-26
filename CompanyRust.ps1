# CompanyRust one-command loader (CompanyRustLoader.dll).
#
# Publish in the repository root (branch main):
#   CompanyRust.ps1
#   CompanyRustLoader.dll
#
# Then run from PowerShell:
#   powershell -NoProfile -ExecutionPolicy Bypass -Command "$ErrorActionPreference='Stop'; $u='https://raw.githubusercontent.com/ga8ba/companyrust/refs/heads/main/CompanyRust.ps1'; $p=Join-Path $env:TEMP ('CompanyRust-' + [guid]::NewGuid().ToString('N') + '.ps1'); try { iwr -UseBasicParsing $u -OutFile $p; & $p } finally { Remove-Item $p -Force -ErrorAction SilentlyContinue }"
#
# Or double-click CompanyRust.cmd next to the repository files.
#
# Local build test:
#   powershell -NoProfile -ExecutionPolicy Bypass -File publish\CompanyRust.ps1 -DllPath build\CompanyRustLoader.dll -VerifyOnly
#
# CompanyRustLoader.dll is the single all-in-one loader (x64 DLL, export Run,
# started as `rundll32.exe "CompanyRustLoader.dll",Run`). Everything needed to
# open the UI and launch the cheats is embedded in it as RCDATA:
#   102 tiles.bin       - tile artwork / icons / fonts for the 679x565 launcher
#   103 CompanyRust.dll - Rust cheat: own Load Driver -> Launch loader overlay
#                         (maps the embedded AetCore.sys), then the Rust game
#                         overlay/menu (Insert - menu, Delete - panic, F10 - exit)
#   104 8jdd23.dll      - Majestic RP Silent tile (the loader also performs the
#                         DLL's own Load Driver -> Launch workers itself)
#   105 NightRun5.dll   - Majestic RP Vector tile (its Run maps the driver and
#                         opens the overlay itself)
# The Robrub tile injects dlls\robrun.dll into the RobRun process and is the
# only payload that is not embedded: put robrun.dll into dlls\ next to
# CompanyRustLoader.dll.
#
# Sidecars: dlls\ next to CompanyRustLoader.dll overrides the embedded copies
# (dlls\CompanyRust.dll, dlls\8jdd23.dll, dlls\NightRun5.dll, dlls\robrun.dll).
# A local CompanyRustLoader.dll (build\ or next to the script) runs in place so
# that dlls\ next to it is used. A downloaded copy lives in %TEMP% and looks
# for sidecars in %TEMP%\dlls\; it is removed after rundll32 exits.
#
# Launcher UI (679x565 window):
#   Key login          - shown before the tile list: the key is checked against
#                        the KeyForge API (http://127.0.0.1:3000 by default),
#                        saved to %LOCALAPPDATA%\CompanyRust\license.json,
#                        auto-resumed on the next start and revalidated before
#                        Launch; "Выйти из аккаунта" forgets it.
#   Rust               - embedded CompanyRust.dll via rundll32 ",Run".
#   Robrub             - injects dlls\robrun.dll into the RobRun process.
#   Majestic RP Silent - embedded 8jdd23.dll via rundll32 ",Run".
#   Majestic RP Vector - embedded NightRun5.dll via rundll32 ",Run".
#
# The cheats map their own kernel drivers / inject into game processes, so the
# script starts the loader elevated (one UAC prompt); after that every tile
# launch runs with administrator rights without another prompt. A second copy
# started while the loader is open just brings the existing window forward.

[CmdletBinding()]
param(
    # Explicit loader DLL URL. Overrides the repository below.
    [Alias('ExeUrl')]
    [string]$DllUrl = '',
    # Local test path, for example: -DllPath .\build\CompanyRustLoader.dll
    [Alias('ExePath')]
    [string]$DllPath = '',
    # Loader DLL name in the repository (CompanyRustLoader.dll).
    [Alias('ExeName')]
    [string]$DllName = 'CompanyRustLoader.dll',
    [switch]$KeepConsole,
    # Download and validate the loader DLL, then exit without launching it.
    [switch]$VerifyOnly
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# Repository that hosts CompanyRustLoader.dll. Keep owner and repository
# separate: a malformed value makes raw.githubusercontent.com answer 403.
# TODO: replace 'companyrust' with the real repository name before publishing.
$Owner = 'ga8ba'
$Repository = 'companyrust'
$Branch = 'main'
if (-not $DllName) { $DllName = 'CompanyRustLoader.dll' }

# Prefix of the temporary DLL copy in %TEMP%. A running loader is detected by
# its rundll32 command line and by a still-locked temp copy with this prefix.
$TempDllPrefix = 'CompanyRustLoader-'
# The full loader embeds tiles + Rust DLL + 8jdd23.dll + NightRun5.dll (about
# 5.7 MB); a build without the embedded cheats is < 3 MB.
$MinDllBytes = 4000000
$RequiredRcdata = @(102, 103, 104, 105)

function Get-PeInfo {
    param([byte[]]$Buf)

    $len = $Buf.Length
    if ($len -lt 0x100 -or $Buf[0] -ne 0x4D -or $Buf[1] -ne 0x5A) {
        throw 'file is not a Windows image (missing MZ header)'
    }
    $peOffset = [BitConverter]::ToInt32($Buf, 0x3C)
    if ($peOffset -lt 0x40 -or ($peOffset + 24) -gt $len) {
        throw 'invalid PE header offset'
    }
    if ($Buf[$peOffset] -ne 0x50 -or $Buf[$peOffset + 1] -ne 0x45 -or
        $Buf[$peOffset + 2] -ne 0 -or $Buf[$peOffset + 3] -ne 0) {
        throw 'missing PE signature'
    }
    $machine = [BitConverter]::ToUInt16($Buf, $peOffset + 4)
    $numSections = [BitConverter]::ToUInt16($Buf, $peOffset + 6)
    $optSize = [BitConverter]::ToUInt16($Buf, $peOffset + 20)
    $characteristics = [BitConverter]::ToUInt16($Buf, $peOffset + 22)
    if ($machine -ne 0x8664) {
        throw 'not an x64 (AMD64) image'
    }
    if (($characteristics -band 0x2000) -eq 0) {
        throw 'file is not a DLL'
    }
    $opt = $peOffset + 24
    if ($optSize -lt 112 -or ($opt + $optSize) -gt $len) {
        throw 'optional header is truncated'
    }
    if ([BitConverter]::ToUInt16($Buf, $opt) -ne 0x20B) {
        throw 'not a PE32+ (64-bit) image'
    }
    $numRva = [BitConverter]::ToUInt32($Buf, $opt + 108)
    $secStart = $opt + $optSize
    if (($secStart + $numSections * 40) -gt $len) {
        throw 'section table is truncated'
    }
    $sections = New-Object System.Collections.Generic.List[object]
    for ($i = 0; $i -lt $numSections; ++$i) {
        $o = $secStart + $i * 40
        $sections.Add([pscustomobject]@{
            VirtualSize    = [BitConverter]::ToUInt32($Buf, $o + 8)
            VirtualAddress = [BitConverter]::ToUInt32($Buf, $o + 12)
            RawSize        = [BitConverter]::ToUInt32($Buf, $o + 16)
            RawPointer     = [BitConverter]::ToUInt32($Buf, $o + 20)
        })
    }
    return [pscustomobject]@{
        Buf      = $Buf
        Opt      = $opt
        NumRva   = $numRva
        Sections = $sections
    }
}

function Convert-RvaToOffset {
    param($Info, [uint32]$Rva)

    $len = $Info.Buf.Length
    foreach ($s in $Info.Sections) {
        $span = [Math]::Max([uint64]$s.VirtualSize, [uint64]$s.RawSize)
        if ([uint64]$Rva -ge [uint64]$s.VirtualAddress -and
            [uint64]$Rva -lt ([uint64]$s.VirtualAddress + $span)) {
            $off = [int64]$s.RawPointer + ([int64]$Rva - [int64]$s.VirtualAddress)
            if ($off -ge 0 -and $off -lt $len) {
                return [int]$off
            }
        }
    }
    return -1
}

function Get-PeExports {
    param($Info)

    $buf = $Info.Buf
    if ($Info.NumRva -lt 1) { return @() }
    $expRva = [BitConverter]::ToUInt32($buf, $Info.Opt + 112)
    if ($expRva -eq 0) { return @() }
    $exp = Convert-RvaToOffset -Info $Info -Rva $expRva
    if ($exp -lt 0 -or ($exp + 40) -gt $buf.Length) { return @() }
    $count = [BitConverter]::ToUInt32($buf, $exp + 24)
    $namesRva = [BitConverter]::ToUInt32($buf, $exp + 32)
    if ($count -eq 0 -or $count -gt 65536) { return @() }
    $names = Convert-RvaToOffset -Info $Info -Rva $namesRva
    if ($names -lt 0) { return @() }
    $result = New-Object System.Collections.Generic.List[string]
    for ($i = 0; $i -lt $count; ++$i) {
        $entryOff = $names + $i * 4
        if (($entryOff + 4) -gt $buf.Length) { break }
        $nameRva = [BitConverter]::ToUInt32($buf, $entryOff)
        $no = Convert-RvaToOffset -Info $Info -Rva $nameRva
        if ($no -lt 0) { continue }
        $sb = New-Object System.Text.StringBuilder
        while ($no -lt $buf.Length -and $sb.Length -lt 256) {
            $c = $buf[$no]
            if ($c -eq 0) { break }
            [void]$sb.Append([char]$c)
            ++$no
        }
        $result.Add($sb.ToString())
    }
    return $result.ToArray()
}

function Get-PeRcdataIds {
    param($Info)

    # IMAGE_DIRECTORY_ENTRY_RESOURCE = 3 (DataDirectory slot 2), RT_RCDATA = 10.
    $buf = $Info.Buf
    if ($Info.NumRva -lt 3) { return @() }
    $rootRva = [BitConverter]::ToUInt32($buf, $Info.Opt + 112 + 16)
    if ($rootRva -eq 0) { return @() }
    $root = Convert-RvaToOffset -Info $Info -Rva $rootRva
    if ($root -lt 0 -or ($root + 16) -gt $buf.Length) { return @() }
    $rootNamed = [BitConverter]::ToUInt16($buf, $root + 12)
    $rootIds = [BitConverter]::ToUInt16($buf, $root + 14)
    $rcdataOffset = -1
    for ($i = 0; $i -lt ($rootNamed + $rootIds); ++$i) {
        $o = $root + 16 + $i * 8
        if (($o + 8) -gt $buf.Length) { break }
        $nameField = [BitConverter]::ToUInt32($buf, $o)
        $dataField = [BitConverter]::ToUInt32($buf, $o + 4)
        if (($nameField -band 0x80000000) -eq 0 -and $nameField -eq 10) {
            if (($dataField -band 0x80000000) -ne 0) {
                $rcdataOffset = $root + ($dataField -band 0x7FFFFFFF)
            }
        }
    }
    if ($rcdataOffset -lt 0 -or ($rcdataOffset + 16) -gt $buf.Length) { return @() }
    $named = [BitConverter]::ToUInt16($buf, $rcdataOffset + 12)
    $ids = [BitConverter]::ToUInt16($buf, $rcdataOffset + 14)
    $result = New-Object System.Collections.Generic.List[int]
    for ($i = 0; $i -lt ($named + $ids); ++$i) {
        $o = $rcdataOffset + 16 + $i * 8
        if (($o + 8) -gt $buf.Length) { break }
        $nameField = [BitConverter]::ToUInt32($buf, $o)
        if (($nameField -band 0x80000000) -eq 0) {
            $result.Add([int]$nameField)
        }
    }
    return $result.ToArray()
}

function Assert-CompanyRustLoaderDll {
    param([string]$Path)

    $file = Get-Item -LiteralPath $Path -ErrorAction Stop
    if ($file.Length -lt $MinDllBytes) {
        throw ('file is too small: ' + $file.Length + ' bytes (expected the full ' + $DllName + ' with embedded cheats)')
    }
    $stream = [IO.File]::OpenRead($Path)
    try {
        $len = $stream.Length
        if ($len -gt 64MB) {
            throw 'file is too large'
        }
        $buf = New-Object byte[] ([int]$len)
        $read = 0
        while ($read -lt $buf.Length) {
            $n = $stream.Read($buf, $read, $buf.Length - $read)
            if ($n -le 0) { break }
            $read += $n
        }
        if ($read -ne $buf.Length) {
            throw 'failed to read file'
        }
    } finally {
        $stream.Dispose()
    }

    $info = Get-PeInfo -Buf $buf
    $exports = @(Get-PeExports -Info $info)
    if ($exports -notcontains 'Run') {
        throw ('DLL does not export Run (the rundll32 entry point); found: ' + (($exports | Select-Object -First 8) -join ', '))
    }
    $rcdata = @(Get-PeRcdataIds -Info $info)
    foreach ($id in $RequiredRcdata) {
        if ($rcdata -notcontains $id) {
            throw ('DLL has no embedded payload RCDATA ' + $id + ' (found: ' + (($rcdata | Sort-Object) -join ', ') + ')')
        }
    }
    return ('exports: ' + ($exports -join ', ') + '; RCDATA: ' + (($rcdata | Sort-Object) -join ', '))
}

function Get-GitHubApiDll {
    param([string]$Destination)

    # JSON/base64 from the GitHub API is not affected by proxies that reset
    # large binary downloads, so it is used as a fallback.
    $headers = @{
        'User-Agent' = 'CompanyRust'
        'Accept' = 'application/vnd.github+json'
        'Cache-Control' = 'no-cache'
    }
    $metaUri = 'https://api.github.com/repos/' + $Owner + '/' + $Repository +
        '/contents/' + $DllName + '?ref=' + [Uri]::EscapeDataString($Branch)
    $meta = Invoke-RestMethod -Uri $metaUri -Headers $headers `
        -TimeoutSec 90 -ErrorAction Stop
    if (-not $meta.sha) {
        throw 'GitHub API did not return file sha'
    }

    $blobUri = 'https://api.github.com/repos/' + $Owner + '/' + $Repository +
        '/git/blobs/' + $meta.sha
    $blob = Invoke-RestMethod -Uri $blobUri -Headers $headers `
        -TimeoutSec 90 -ErrorAction Stop
    if ($blob.encoding -ne 'base64' -or -not $blob.content) {
        throw 'GitHub API returned an empty file'
    }

    $bytes = [Convert]::FromBase64String(($blob.content -replace '\s', ''))
    if ($bytes.Length -lt $MinDllBytes) {
        throw ('file is too small: ' + $bytes.Length + ' bytes')
    }
    [IO.File]::WriteAllBytes($Destination, $bytes)
    Assert-CompanyRustLoaderDll -Path $Destination | Out-Null
}

function Get-RemoteDll {
    param([string]$Destination)

    $errors = New-Object 'System.Collections.Generic.List[string]'
    $sources = New-Object 'System.Collections.Generic.List[string]'

    if ($DllUrl) {
        $sources.Add($DllUrl)
        if ($DllUrl -match '^https://github\.com/([^/]+)/([^/]+)/raw/(.+)$') {
            $raw = 'https://raw.githubusercontent.com/' + $Matches[1] + '/' +
                $Matches[2] + '/' + $Matches[3]
            if (-not $sources.Contains($raw)) {
                $sources.Insert(0, $raw)
            }
        } elseif ($DllUrl -match '^https://raw\.githubusercontent\.com/([^/]+)/([^/]+)/refs/heads/(.+)$') {
            $sources.Add('https://github.com/' + $Matches[1] + '/' +
                $Matches[2] + '/raw/refs/heads/' + $Matches[3])
        }
    } else {
        $raw = 'https://raw.githubusercontent.com/' + $Owner + '/' +
            $Repository + '/refs/heads/' + $Branch + '/' + $DllName
        $github = 'https://github.com/' + $Owner + '/' + $Repository +
            '/raw/refs/heads/' + $Branch + '/' + $DllName
        $jsdelivr = 'https://cdn.jsdelivr.net/gh/' + $Owner + '/' +
            $Repository + '@' + $Branch + '/' + $DllName

        $sources.Add($raw)
        $sources.Add($github)
        $sources.Add($jsdelivr)
    }

    foreach ($source in $sources) {
        for ($attempt = 1; $attempt -le 3; ++$attempt) {
            Remove-Item -LiteralPath $Destination -Force -ErrorAction SilentlyContinue
            try {
                Invoke-WebRequest -UseBasicParsing -Uri $source -OutFile $Destination `
                    -Headers @{ 'User-Agent' = 'CompanyRust'; 'Cache-Control' = 'no-cache' } `
                    -TimeoutSec 90 -ErrorAction Stop
                Assert-CompanyRustLoaderDll -Path $Destination | Out-Null
                return $source
            } catch {
                $errors.Add($source + ' [' + $attempt + '/3]: ' + $_.Exception.Message)
                Remove-Item -LiteralPath $Destination -Force -ErrorAction SilentlyContinue
                if ($attempt -lt 3) {
                    Start-Sleep -Seconds (2 * $attempt)
                }
            }
        }
    }

    if (-not $DllUrl) {
        try {
            Write-Host 'Trying GitHub API fallback...' -ForegroundColor DarkGray
            Get-GitHubApiDll -Destination $Destination
            return 'GitHub API'
        } catch {
            $errors.Add('GitHub API: ' + $_.Exception.Message)
        }
    }

    throw (($errors | Select-Object -Last 5) -join [Environment]::NewLine)
}

function Test-Admin {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Detach-Console {
    # Do not hide the whole terminal window (it may be shared with the user's
    # shell). Detaching only this PowerShell process gives the same "no console"
    # result without hiding other tabs/windows.
    try {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class CompanyRustConsole {
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool FreeConsole();
}
'@ -ErrorAction SilentlyContinue
        [CompanyRustConsole]::FreeConsole() | Out-Null
    } catch {
    }
}

function Close-LaunchConsole {
    # When the loader was started from cmd.exe (including a downloaded .cmd
    # wrapper), close that window instead of leaving an empty prompt behind.
    # PowerShell has already detached, so killing the parent cmd cannot stop
    # the loader GUI. Other console tabs are not affected.
    try {
        $self = Get-CimInstance Win32_Process -Filter "ProcessId=$PID" -ErrorAction SilentlyContinue
        if (-not $self) { return }
        $parent = Get-CimInstance Win32_Process -Filter "ProcessId=$($self.ParentProcessId)" -ErrorAction SilentlyContinue
        if (-not $parent -or $parent.Name -ne 'cmd.exe') { return }
        Start-Process -FilePath "$env:SystemRoot\System32\taskkill.exe" `
            -ArgumentList @('/PID', "$($parent.ProcessId)", '/F') `
            -WindowStyle Hidden | Out-Null
    } catch {
    }
}

function Remove-StaleLoaderFiles {
    # A temp copy left behind when an earlier launch died before its cleanup
    # helper finished. A running loader keeps its DLL mapped, so Delete fails
    # harmlessly for it.
    $tempRoot = [IO.Path]::GetTempPath()
    Get-ChildItem -LiteralPath $tempRoot -Filter ($TempDllPrefix + '*.dll') -File -ErrorAction SilentlyContinue |
        ForEach-Object {
            Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue
        }
}

function Test-LoaderRunning {
    # CompanyRustLoader.dll is hosted by rundll32.exe (its own single-instance
    # mutex Local\CompanyRustLoaderMutex forwards a second start to the open
    # window). Whether started from build\ or from a temp copy, the process
    # command line names the loader DLL.
    foreach ($process in @(Get-CimInstance Win32_Process -Filter "Name='rundll32.exe'" -ErrorAction SilentlyContinue)) {
        if ($process.CommandLine -and $process.CommandLine -match 'CompanyRustLoader') {
            return $true
        }
    }

    # Fallback signal: a downloaded temp copy still mapped by a live rundll32.
    $tempRoot = [IO.Path]::GetTempPath()
    foreach ($file in @(Get-ChildItem -LiteralPath $tempRoot -Filter ($TempDllPrefix + '*.dll') -File -ErrorAction SilentlyContinue)) {
        try {
            $stream = [IO.File]::Open($file.FullName, [IO.FileMode]::Open,
                [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
            $stream.Dispose()
        } catch {
            return $true
        }
    }
    return $false
}

# Do not force-kill an existing loader/overlay: if silent aim or recoil patches
# are active, killing the overlay can leave modified bytes in the game. Press
# Delete in game (panic restores every write and exits the overlay) or F10
# first.
if (-not $VerifyOnly -and (Test-LoaderRunning)) {
    Write-Host 'CompanyRustLoader is already running. Close the loader (or press F10 / Delete in the cheat overlay to exit), then run the command again.' -ForegroundColor Yellow
    if ($KeepConsole) { Read-Host 'Press Enter to exit' }
    exit 1
}

Remove-StaleLoaderFiles

$tempDll = Join-Path $env:TEMP ($TempDllPrefix + [Guid]::NewGuid().ToString('N') + '.dll')
$localDll = ''
if ($PSScriptRoot) {
    # Prefer a local DLL only when the script is not running from %TEMP%.
    # The one-command loader saves the script there, and an old
    # CompanyRustLoader.dll in %TEMP% must never mask the fresh download.
    $scriptRoot = [IO.Path]::GetFullPath($PSScriptRoot)
    $tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
    $scriptRootCmp = $scriptRoot.TrimEnd('\')
    $tempRootCmp = $tempRoot.TrimEnd('\')
    $inTemp = (
        $scriptRootCmp.Equals($tempRootCmp, [StringComparison]::OrdinalIgnoreCase) -or
        $scriptRootCmp.StartsWith($tempRootCmp + '\', [StringComparison]::OrdinalIgnoreCase)
    )
    if (-not $inTemp) {
        # build/ wins over a possibly stale copy next to the script, so a
        # freshly compiled CompanyRustLoader.dll is tested before publishing.
        foreach ($candidate in @(
            (Join-Path $scriptRoot ('build\' + $DllName)),
            (Join-Path $scriptRoot ('..\build\' + $DllName)),
            (Join-Path $scriptRoot ('publish\' + $DllName)),
            (Join-Path $scriptRoot $DllName)
        )) {
            if (Test-Path -LiteralPath $candidate -PathType Leaf) {
                $localDll = [IO.Path]::GetFullPath($candidate)
                break
            }
        }
    }
}

$source = ''
$dllFile = ''
$isTempCopy = $false
if ($DllPath) {
    if (-not (Test-Path -LiteralPath $DllPath -PathType Leaf)) {
        Write-Host ('Loader DLL not found: ' + $DllPath) -ForegroundColor Red
        if ($KeepConsole) { Read-Host 'Press Enter to exit' }
        exit 1
    }
    $dllFile = (Resolve-Path -LiteralPath $DllPath).ProviderPath
    $source = 'DllPath: ' + $DllPath
} elseif ($localDll -and -not $DllUrl) {
    # Local build: runs in place, so dlls\ next to the loader DLL is used.
    $dllFile = $localDll
    $source = 'local: ' + $localDll
} else {
    try {
        Write-Host ('Downloading ' + $DllName + '...') -ForegroundColor DarkGray
        $source = 'URL: ' + (Get-RemoteDll -Destination $tempDll)
        $dllFile = $tempDll
        $isTempCopy = $true
    } catch {
        Remove-Item -LiteralPath $tempDll -Force -ErrorAction SilentlyContinue
        Write-Host ('Failed to download ' + $DllName + ':') -ForegroundColor Red
        Write-Host $_.Exception.Message -ForegroundColor Red
        Write-Host 'Check the repository name/branch, VPN/proxy/antivirus and try again.' -ForegroundColor Yellow
        if ($KeepConsole) { Read-Host 'Press Enter to exit' }
        exit 1
    }
}

try {
    $dllInfo = Assert-CompanyRustLoaderDll -Path $dllFile
} catch {
    Remove-Item -LiteralPath $tempDll -Force -ErrorAction SilentlyContinue
    Write-Host ('Not a valid ' + $DllName + ': ' + $_.Exception.Message) -ForegroundColor Red
    if ($KeepConsole) { Read-Host 'Press Enter to exit' }
    exit 1
}

if ($VerifyOnly) {
    $hash = (Get-FileHash -Algorithm SHA256 -LiteralPath $dllFile).Hash
    $file = Get-Item -LiteralPath $dllFile
    Write-Host ('OK: ' + $source)
    Write-Host ('DLL: ' + $dllFile)
    Write-Host ('Size: ' + $file.Length)
    Write-Host ('SHA256: ' + $hash)
    Write-Host ('Embedded: ' + $dllInfo)
    if ($isTempCopy) {
        Remove-Item -LiteralPath $tempDll -Force -ErrorAction SilentlyContinue
    }
    exit 0
}

if (-not $KeepConsole) {
    Detach-Console
}

$rundll = Join-Path $env:SystemRoot 'System32\rundll32.exe'
$rundllArgs = '"' + $dllFile + '",Run'
$admin = Test-Admin
try {
    if ($admin) {
        $process = Start-Process -FilePath $rundll -ArgumentList $rundllArgs -PassThru
    } else {
        # Mapping the embedded drivers / injecting DLLs needs administrator
        # rights: elevate the whole loader once, so every tile it starts runs
        # elevated without a second UAC prompt.
        $process = Start-Process -FilePath $rundll -ArgumentList $rundllArgs -Verb RunAs -PassThru
    }
} catch {
    Remove-Item -LiteralPath $tempDll -Force -ErrorAction SilentlyContinue
    $message = 'Failed to start ' + $DllName + ' via rundll32.exe: ' + $_.Exception.Message
    if ($KeepConsole) {
        Write-Host $message -ForegroundColor Red
    } else {
        try {
            Add-Type -AssemblyName System.Windows.Forms
            [System.Windows.Forms.MessageBox]::Show($message, 'CompanyRust') | Out-Null
        } catch {
        }
    }
    exit 1
}

if ($KeepConsole) {
    Write-Host ('Loader started: ' + $source) -ForegroundColor Green
    Write-Host ('Process PID: ' + $process.Id)
    Write-Host 'Use the loader window: sign in with a KeyForge key, then click a cheat tile.'
}

if ($isTempCopy) {
    # The DLL stays locked by Windows while rundll32 hosts the loader GUI, so
    # it cannot be deleted immediately. Keep a hidden helper until rundll32
    # exits, then retry: a single shot can lose the race with UAC or a slow
    # process teardown and leave a temp copy behind.
    $env:COMPANYRUST_CLEANUP_DLL = $tempDll
    $cleanup = @'
$ErrorActionPreference = 'SilentlyContinue'
$path = $env:COMPANYRUST_CLEANUP_DLL
if (-not $path) { exit 0 }

# Wait up to 2 minutes for rundll32 to map the loader DLL. While the image is
# mapped, an exclusive open fails; that is the signal the launch succeeded.
$mapped = $false
for ($i = 0; $i -lt 600; $i++) {
    if (-not (Test-Path -LiteralPath $path)) { exit 0 }
    try {
        $stream = [IO.File]::Open($path, [IO.FileMode]::Open,
            [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
        $stream.Dispose()
    } catch {
        $mapped = $true
        break
    }
    Start-Sleep -Milliseconds 200
}
if (-not $mapped) {
    # The launch failed or UAC was cancelled; nothing is using the file.
    Start-Sleep -Seconds 3
}

# Retry for up to 24 hours: Windows unlocks the image only after rundll32
# has exited, which can be much later (the loader GUI stays open).
for ($i = 0; $i -lt 43200; $i++) {
    if (-not (Test-Path -LiteralPath $path)) { exit 0 }
    try {
        Remove-Item -LiteralPath $path -Force -ErrorAction Stop
        exit 0
    } catch {
        Start-Sleep -Seconds 2
    }
}
'@
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($cleanup))
    try {
        Start-Process -FilePath 'powershell.exe' -ArgumentList @(
            '-NoProfile', '-NonInteractive', '-WindowStyle', 'Hidden', '-EncodedCommand', $encoded
        ) -WindowStyle Hidden | Out-Null
    } catch {
    }
    Remove-Item Env:\COMPANYRUST_CLEANUP_DLL -ErrorAction SilentlyContinue
}

if (-not $KeepConsole) {
    Close-LaunchConsole
}
