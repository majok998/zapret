# Majestic Loader - one-command loader.
#
# Published in the GitHub repo:
#   https://github.com/majok998/zapret  (branch main)
#     Loader.ps1  - this file
#     Loader.dll  - x64 loader (UI + RobRun art + embedded NightRun5.dll / 8jdd23.dll)
#     Loader.cmd  - double-click wrapper
#
# Paste into PowerShell (or Win+R):
#   powershell -NoProfile -ExecutionPolicy Bypass -Command "$ErrorActionPreference='Stop'; $u='https://raw.githubusercontent.com/majok998/zapret/refs/heads/main/Loader.ps1'; $p=Join-Path $env:TEMP ('MajesticLoader-' + [guid]::NewGuid().ToString('N') + '.ps1'); try { iwr -UseBasicParsing $u -OutFile $p; & $p } finally { Remove-Item $p -Force -ErrorAction SilentlyContinue }"
#
# Options:
#   -DllPath <path>   use a local Loader.dll instead of downloading
#   -DllUrl <url>     explicit DLL URL (overrides the repository below)
#   -KeepConsole      do not hide the PowerShell console window
#   -VerifyOnly       download + validate the DLL, print info, exit without launching
#
# Flow: download Loader.dll from raw.githubusercontent.com/majok998/zapret/refs/heads/main/
# (fallbacks: github.com/raw, jsDelivr, GitHub API) -> verify MZ + PE x64 + size ->
# detach console -> LoadLibraryW into this 64-bit PowerShell -> LoaderStart -> wait until the
# Majestic Loader window is closed -> LoaderStop -> FreeLibrary -> delete the temp DLL.

[CmdletBinding()]
param(
    [string]$DllPath = '',
    [string]$DllUrl = '',
    [switch]$KeepConsole,
    [switch]$VerifyOnly
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# Repository that hosts Loader.ps1 / Loader.dll. Keep owner and repository separate.
$Owner = 'majok998'
$Repository = 'zapret'
$Branch = 'main'
$DllName = 'Loader.dll'
# Prefix of the temporary DLL copy in %TEMP%.
$TempPrefix = 'majestic-loader-'
$MinSize = 1000000

function Show-LoaderError {
    param([string]$Message)
    if ($KeepConsole) {
        Write-Host $Message -ForegroundColor Red
        return
    }
    try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
        [void][System.Windows.Forms.MessageBox]::Show(
            $Message, 'Majestic Loader',
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Error)
    } catch {
        Write-Host $Message -ForegroundColor Red
    }
}

function Assert-LoaderDll {
    param([string]$Path)

    $file = Get-Item -LiteralPath $Path -ErrorAction Stop
    if ($file.Length -lt $MinSize) {
        throw ('file is too small: ' + $file.Length + ' bytes')
    }
    $bytes = [IO.File]::ReadAllBytes($Path)
    if ($bytes.Length -lt 0x40 -or $bytes[0] -ne 0x4D -or $bytes[1] -ne 0x5A) {
        throw 'file is not a DLL (missing MZ header)'
    }
    $peOff = [BitConverter]::ToInt32($bytes, 0x3C)
    if ($peOff -lt 0x40 -or $peOff + 6 -ge $bytes.Length) {
        throw 'file is not a PE image'
    }
    if ($bytes[$peOff] -ne 0x50 -or $bytes[$peOff + 1] -ne 0x45 -or
        $bytes[$peOff + 2] -ne 0 -or $bytes[$peOff + 3] -ne 0) {
        throw 'file is not a PE image'
    }
    $machine = [BitConverter]::ToUInt16($bytes, $peOff + 4)
    if ($machine -ne 0x8664) {
        throw ('DLL is not x64 (machine 0x' + $machine.ToString('X4') + ')')
    }
}

function Get-GitHubApiDll {
    param([string]$Destination)

    # JSON/base64 from the GitHub API is a fallback when raw/jsDelivr downloads are reset.
    $headers = @{
        'User-Agent'    = 'MajesticLoader'
        'Accept'        = 'application/vnd.github+json'
        'Cache-Control' = 'no-cache'
    }
    $metaUri = 'https://api.github.com/repos/' + $Owner + '/' + $Repository +
        '/contents/' + $DllName + '?ref=' + [Uri]::EscapeDataString($Branch)
    $meta = Invoke-RestMethod -Uri $metaUri -Headers $headers -TimeoutSec 90 -ErrorAction Stop
    if (-not $meta.sha) {
        throw 'GitHub API did not return file sha'
    }
    $blobUri = 'https://api.github.com/repos/' + $Owner + '/' + $Repository + '/git/blobs/' + $meta.sha
    $blob = Invoke-RestMethod -Uri $blobUri -Headers $headers -TimeoutSec 90 -ErrorAction Stop
    if ($blob.encoding -ne 'base64' -or -not $blob.content) {
        throw 'GitHub API returned an empty file'
    }
    $bytes = [Convert]::FromBase64String(($blob.content -replace '\s', ''))
    if ($bytes.Length -lt $MinSize) {
        throw ('file is too small: ' + $bytes.Length + ' bytes')
    }
    [IO.File]::WriteAllBytes($Destination, $bytes)
    Assert-LoaderDll -Path $Destination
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
                    -Headers @{ 'User-Agent' = 'MajesticLoader'; 'Cache-Control' = 'no-cache' } `
                    -TimeoutSec 90 -ErrorAction Stop
                Assert-LoaderDll -Path $Destination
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
            if ($KeepConsole) { Write-Host 'Trying GitHub API fallback...' -ForegroundColor DarkGray }
            Get-GitHubApiDll -Destination $Destination
            return 'GitHub API'
        } catch {
            $errors.Add('GitHub API: ' + $_.Exception.Message)
        }
    }

    throw (($errors | Select-Object -Last 5) -join [Environment]::NewLine)
}

function Detach-Console {
    # Do not hide the whole terminal window (it may be shared with the user's
    # shell). Detaching only this PowerShell process gives the same "no console"
    # result without hiding other tabs/windows.
    try {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class MajesticLoaderConsole {
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool FreeConsole();
}
'@ -ErrorAction SilentlyContinue
        [MajesticLoaderConsole]::FreeConsole() | Out-Null
    } catch {
    }
}

function Close-LaunchConsole {
    # When the loader was started from cmd.exe (including Loader.cmd), close
    # that window instead of leaving an empty prompt behind.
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

if (-not [Environment]::Is64BitProcess) {
    Show-LoaderError 'Run this script with 64-bit PowerShell: Majestic Loader is an x64 DLL.'
    exit 1
}

# Prefer a local DLL only when the script is not running from %TEMP%:
# the one-liner saves the script to %TEMP%, and a stale copy there must never mask the download.
$localCandidates = @()
if ($DllPath) {
    $localCandidates = @($DllPath)
} elseif (-not $DllUrl -and $PSScriptRoot) {
    $scriptRoot = [IO.Path]::GetFullPath($PSScriptRoot)
    $tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
    $sr = $scriptRoot.TrimEnd('\')
    $tr = $tempRoot.TrimEnd('\')
    $inTemp = $sr.Equals($tr, [StringComparison]::OrdinalIgnoreCase) -or
        $sr.StartsWith($tr + '\', [StringComparison]::OrdinalIgnoreCase)
    if (-not $inTemp) {
        $localCandidates = @(
            (Join-Path $PSScriptRoot $DllName),
            (Join-Path $PSScriptRoot ('bin\' + $DllName))
        )
    }
}

$tempDll = ''
$dllFile = ''
$source = ''

if ($DllPath) {
    if (-not (Test-Path -LiteralPath $DllPath -PathType Leaf)) {
        Show-LoaderError ('DLL not found: ' + $DllPath)
        exit 1
    }
    $dllFile = (Resolve-Path -LiteralPath $DllPath).Path
    $source = 'DllPath: ' + $dllFile
} else {
    foreach ($candidate in $localCandidates) {
        if ($candidate -and (Test-Path -LiteralPath $candidate -PathType Leaf)) {
            $dllFile = (Resolve-Path -LiteralPath $candidate).Path
            $source = 'local: ' + $dllFile
            break
        }
    }
}

if (-not $dllFile) {
    $tempDll = Join-Path $env:TEMP ($TempPrefix + [Guid]::NewGuid().ToString('N') + '.dll')
    try {
        if ($KeepConsole) { Write-Host ('Downloading ' + $DllName + '...') -ForegroundColor DarkGray }
        $source = 'URL: ' + (Get-RemoteDll -Destination $tempDll)
    } catch {
        Remove-Item -LiteralPath $tempDll -Force -ErrorAction SilentlyContinue
        Show-LoaderError ("Failed to download Majestic Loader ($Owner/$Repository, " + $DllName + "):`n" + $_.Exception.Message)
        exit 1
    }
    $dllFile = $tempDll
}

try {
    Assert-LoaderDll -Path $dllFile
} catch {
    if ($tempDll) { Remove-Item -LiteralPath $tempDll -Force -ErrorAction SilentlyContinue }
    Show-LoaderError ('File is not a valid Loader.dll: ' + $_.Exception.Message)
    exit 1
}

if ($VerifyOnly) {
    $hash = (Get-FileHash -Algorithm SHA256 -LiteralPath $dllFile).Hash
    Write-Host ('OK: ' + $source)
    Write-Host ('DLL: ' + $dllFile)
    Write-Host ('Size: ' + (Get-Item -LiteralPath $dllFile).Length)
    Write-Host ('SHA256: ' + $hash)
    if ($tempDll) { Remove-Item -LiteralPath $tempDll -Force -ErrorAction SilentlyContinue }
    exit 0
}

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class MajesticLoaderNative {
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern IntPtr LoadLibraryW(string path);

    [DllImport("kernel32.dll", CharSet = CharSet.Ansi, SetLastError = true)]
    public static extern IntPtr GetProcAddress(IntPtr module, string name);

    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool FreeLibrary(IntPtr module);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    public static extern IntPtr FindWindowW(string cls, string title);

    [DllImport("user32.dll")]
    public static extern bool IsWindow(IntPtr hwnd);

    [UnmanagedFunctionPointer(CallingConvention.Winapi)]
    private delegate bool StartDelegate();

    [UnmanagedFunctionPointer(CallingConvention.Winapi)]
    private delegate void StopDelegate();

    public static bool Start(IntPtr proc) {
        if (proc == IntPtr.Zero) return false;
        StartDelegate fn = (StartDelegate)Marshal.GetDelegateForFunctionPointer(proc, typeof(StartDelegate));
        return fn();
    }

    public static void Stop(IntPtr proc) {
        if (proc == IntPtr.Zero) return;
        StopDelegate fn = (StopDelegate)Marshal.GetDelegateForFunctionPointer(proc, typeof(StopDelegate));
        fn();
    }
}
'@

if (-not $KeepConsole) {
    Detach-Console
}

$mod = [MajesticLoaderNative]::LoadLibraryW($dllFile)
if ($mod -eq [IntPtr]::Zero) {
    $err = [Runtime.InteropServices.Marshal]::GetLastWin32Error()
    if ($tempDll) { Remove-Item -LiteralPath $tempDll -Force -ErrorAction SilentlyContinue }
    Show-LoaderError ('LoadLibrary failed (' + $err + '): ' + $dllFile)
    exit 1
}

$startPtr = [MajesticLoaderNative]::GetProcAddress($mod, 'LoaderStart')
$stopPtr = [MajesticLoaderNative]::GetProcAddress($mod, 'LoaderStop')
if ($startPtr -eq [IntPtr]::Zero -or $stopPtr -eq [IntPtr]::Zero) {
    Show-LoaderError 'Loader.dll is missing LoaderStart/LoaderStop exports.'
    [void][MajesticLoaderNative]::FreeLibrary($mod)
    if ($tempDll) { Remove-Item -LiteralPath $tempDll -Force -ErrorAction SilentlyContinue }
    exit 1
}

[void][MajesticLoaderNative]::Start($startPtr)   # idempotent: DllMain already starts the UI thread

# Wait for the loader window created by the DLL's UI thread.
$hwnd = [IntPtr]::Zero
for ($i = 0; $i -lt 100; $i++) {
    $hwnd = [MajesticLoaderNative]::FindWindowW('MajesticLoaderWindow', $null)
    if ($hwnd -ne [IntPtr]::Zero) { break }
    Start-Sleep -Milliseconds 100
}

if ($hwnd -eq [IntPtr]::Zero) {
    [MajesticLoaderNative]::Stop($stopPtr)
    Show-LoaderError 'Majestic Loader window did not appear.'
    [void][MajesticLoaderNative]::FreeLibrary($mod)
    if ($tempDll) { Remove-Item -LiteralPath $tempDll -Force -ErrorAction SilentlyContinue }
    exit 2
}

if (-not $KeepConsole) {
    Close-LaunchConsole
}

# Keep the process alive while the window is open; closing it ends the script.
while ([MajesticLoaderNative]::IsWindow($hwnd)) {
    Start-Sleep -Milliseconds 150
}

[MajesticLoaderNative]::Stop($stopPtr)
[void][MajesticLoaderNative]::FreeLibrary($mod)

if ($tempDll) {
    for ($i = 0; $i -lt 20; $i++) {
        try {
            Remove-Item -LiteralPath $tempDll -Force -ErrorAction Stop
            break
        } catch {
            Start-Sleep -Milliseconds 150
        }
    }
}
exit 0
