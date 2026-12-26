#requires -Version 5.1
<#
.SYNOPSIS
    Majestic Loader -> GitHub: создаёт репозиторий, заливает исходники, README и публикует Release с готовым Loader.dll.

.DESCRIPTION
    Один скрипт, чтобы «круто залить на GitHub»:
      1. собирает staging-папку dist\repo (src, tools, assets, docs\screenshots, README.md, .gitignore, скрипты);
      2. упаковывает runtime в dist\MajesticLoader-<tag>-win64.zip (Loader.dll, loader.ini, Loader.ps1, RobRun, всё нужное);
      3. генерирует красивый README.md с бейджами, скриншотами, SHA-256 и release-нотами;
      4. через GitHub REST API (git, git нет) создаёт репозиторий, коммитит файлы одним коммитом,
         ставит описание/топики и создаёт Release с zip-архивом.

    Токен: параметр -Token, переменные окружения GITHUB_TOKEN / GH_TOKEN, либо скрытый ввод с клавиатуры.
    Нужен classic token со scope `repo` (или fine-grained с доступом Contents: Read and write + Administration: Read and write).

.PARAMETER Repo
    Имя репозитория на GitHub. По умолчанию: majestic-loader.

.PARAMETER Tag
    Тег релиза. По умолчанию: v1.0.0.

.PARAMETER Owner
    Владелец репозитория (логин или организация). По умолчанию — владелец токена.

.PARAMETER Token
    GitHub token. Если не задан — берётся из GITHUB_TOKEN / GH_TOKEN или вводится скрыто.

.PARAMETER Private
    Создать приватный репозиторий (по умолчанию публичный).

.PARAMETER DryRun
    Ничего не отправлять на GitHub: только собрать dist\repo, zip и release-ноты. Токен не нужен.

.PARAMETER SkipRelease
    Залить только репозиторий, без Release и zip-ассета.

.EXAMPLE
    $env:GITHUB_TOKEN = 'ghp_xxxxxxxxxxxxxxxxxxxx'
    powershell -NoProfile -ExecutionPolicy Bypass -File .\publish.ps1

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\publish.ps1 -Repo my-loader -Tag v1.0.0 -Private

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\publish.ps1 -DryRun -Owner majok998
#>
[CmdletBinding()]
param(
    [string]$Repo = 'majestic-loader',
    [string]$Tag = 'v1.0.0',
    [string]$Title = 'Majestic Loader',
    [string]$Description = 'Dark subscription-style cheat loader for Windows x64 (C++17 / GDI+ / Win32)',
    [string]$Owner = '',
    [string]$Token = '',
    [switch]$Private,
    [switch]$DryRun,
    [switch]$SkipRelease,
    [string]$BinDir = '',
    [string]$DistDir = ''
)

$ErrorActionPreference = 'Stop'
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch { }

# ---------------------------------------------------------------------------
# console helpers
# ---------------------------------------------------------------------------
function Write-Banner {
    Write-Host ''
    Write-Host '  +--------------------------------------------------------------+' -ForegroundColor DarkMagenta
    Write-Host '  |           M A J E S T I C   L O A D E R                      |' -ForegroundColor Magenta
    Write-Host '  |                 github publisher  /  powershell              |' -ForegroundColor DarkMagenta
    Write-Host '  +--------------------------------------------------------------+' -ForegroundColor DarkMagenta
}
function Write-Step([string]$text) { Write-Host ''; Write-Host ('  >> ' + $text) -ForegroundColor Cyan }
function Write-Ok([string]$text)   { Write-Host ('     [ok] ' + $text) -ForegroundColor Green }
function Write-Info([string]$text) { Write-Host ('     ' + $text) -ForegroundColor Gray }
function Write-Warn2([string]$text){ Write-Host ('     [!] ' + $text) -ForegroundColor Yellow }
function Fail([string]$text) {
    Write-Host ''
    Write-Host ('  [ERROR] ' + $text) -ForegroundColor Red
    exit 1
}

function Write-Utf8NoBom([string]$path, [string]$text) {
    $dir = Split-Path -Parent $path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    [IO.File]::WriteAllText($path, $text, (New-Object System.Text.UTF8Encoding($false)))
}

function Format-Size([long]$bytes) {
    if ($bytes -ge 1MB) { return ('{0:N2} MB' -f ($bytes / 1MB)) }
    if ($bytes -ge 1KB) { return ('{0:N1} KB' -f ($bytes / 1KB)) }
    return "$bytes B"
}

# ---------------------------------------------------------------------------
# paths & sanity checks
# ---------------------------------------------------------------------------
Write-Banner

$Root = $PSScriptRoot
if (-not $Root) { $Root = (Get-Location).Path }
if (-not $BinDir)  { $BinDir  = Join-Path $Root 'bin' }
if (-not $DistDir) { $DistDir = Join-Path $Root 'dist' }

$StageDir   = Join-Path $DistDir 'repo'
$ReleaseDir = Join-Path $DistDir 'release'
$ZipName    = "MajesticLoader-$Tag-win64.zip"
$ZipPath    = Join-Path $DistDir $ZipName
$LoaderDll  = Join-Path $BinDir 'Loader.dll'
$IniPath    = Join-Path $BinDir 'loader.ini'

if (-not (Test-Path -LiteralPath $LoaderDll -PathType Leaf)) { Fail "Не найден $LoaderDll — сначала запусти .\build.bat" }
if (-not (Test-Path -LiteralPath $IniPath  -PathType Leaf)) { Fail "Не найден $IniPath — сначала запусти .\build.bat" }
if (-not (Test-Path -LiteralPath (Join-Path $Root 'src') -PathType Container)) { Fail "Запусти скрипт из папки проекта Loader (нет .\src)" }
if (-not (Test-Path -LiteralPath (Join-Path $Root 'assets') -PathType Container)) { Fail "Нет папки assets (нужны robrun.png, NightRun5.dll, 8jdd23.dll)" }

# ---------------------------------------------------------------------------
# GitHub API helpers
# ---------------------------------------------------------------------------
$script:ApiBase = 'https://api.github.com'
$script:Headers = $null

function Get-ErrorInfo($err) {
    $status = 0
    $text = $err.Exception.Message
    try {
        $resp = $err.Exception.Response
        if ($resp) {
            $status = [int]$resp.StatusCode
            $stream = $resp.GetResponseStream()
            if ($stream) {
                $reader = New-Object IO.StreamReader($stream)
                $raw = $reader.ReadToEnd()
                $reader.Close()
                if ($raw) { $text = $raw }
            }
        }
    } catch { }
    return [pscustomobject]@{ Status = $status; Text = $text; Short = $err.Exception.Message }
}

function Invoke-Api {
    param(
        [string]$Method = 'GET',
        [string]$Path,
        [object]$Body = $null
    )
    $uri = if ($Path -match '^https?://') { $Path } else { $script:ApiBase + $Path }
    $p = @{ Method = $Method; Uri = $uri; Headers = $script:Headers; ErrorAction = 'Stop' }
    if ($null -ne $Body) {
        $json = $Body | ConvertTo-Json -Depth 12 -Compress
        $p['Body'] = [Text.Encoding]::UTF8.GetBytes($json)
        $p['ContentType'] = 'application/json; charset=utf-8'
    }
    return Invoke-RestMethod @p
}

function Get-ErrorMessage($err) {
    $info = Get-ErrorInfo $err
    $txt = $info.Text
    try {
        $parsed = $txt | ConvertFrom-Json
        if ($parsed.message) { $txt = [string]$parsed.message }
        if ($parsed.errors) {
            $extra = @($parsed.errors | ForEach-Object { if ($_.message) { [string]$_.message } elseif ($_.code) { [string]$_.code } }) -join '; '
            if ($extra) { $txt = $txt + ' (' + $extra + ')' }
        }
    } catch { }
    if ($info.Status -gt 0) { return ("HTTP {0}: {1}" -f $info.Status, $txt) }
    return $txt
}

# ---------------------------------------------------------------------------
# 0. token / owner
# ---------------------------------------------------------------------------
if (-not $DryRun) {
    if (-not $Token) { $Token = $env:GITHUB_TOKEN }
    if (-not $Token) { $Token = $env:GH_TOKEN }
    if (-not $Token) {
        Write-Host ''
        Write-Host '  Нужен GitHub Personal Access Token (classic со scope "repo").' -ForegroundColor Yellow
        Write-Host '  Можно заранее задать $env:GITHUB_TOKEN, чтобы не вводить каждый раз.' -ForegroundColor DarkGray
        $sec = Read-Host '  Вставь токен (ввод скрыт)' -AsSecureString
        $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
        try { $Token = [Runtime.InteropServices.Marshal]::PtrToStringAuto($bstr) }
        finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
    }
    $Token = ([string]$Token).Trim()
    if (-not $Token) { Fail 'Токен не указан. Задай $env:GITHUB_TOKEN или параметр -Token.' }

    $script:Headers = @{
        Authorization          = "Bearer $Token"
        Accept                 = 'application/vnd.github+json'
        'User-Agent'           = 'majestic-loader-publish'
        'X-GitHub-Api-Version' = '2022-11-28'
    }

    Write-Step 'Проверяю токен на GitHub...'
    try {
        $me = Invoke-Api -Path '/user'
    } catch {
        $info = Get-ErrorInfo $_
        if ($info.Status -eq 401) { Fail 'GitHub отклонил токен (401 Unauthorized). Проверь токен / срок действия.' }
        Fail ('Не удалось обратиться к GitHub API: ' + (Get-ErrorMessage $_))
    }
    $login = [string]$me.login
    if (-not $login) { Fail 'GitHub API не вернул логин пользователя.' }
    if (-not $Owner) { $Owner = $login }
    Write-Ok ("токен ок, пользователь: {0}{1}" -f $login, $(if ($Owner -ne $login) { " (репозиторий в $Owner)" } else { '' }))
} else {
    if (-not $Owner) { $Owner = 'your-github-username' }
    Write-Step 'Режим DryRun: GitHub не трогаем, только собираем файлы.'
}

$ownerLower = $Owner

# ---------------------------------------------------------------------------
# 1. staging repo (sources + docs + screenshots)
# ---------------------------------------------------------------------------
Write-Step 'Собираю staging-папку репозитория...'
if (Test-Path -LiteralPath $StageDir) { Remove-Item -LiteralPath $StageDir -Recurse -Force }
New-Item -ItemType Directory -Force -Path $StageDir | Out-Null

function Copy-IntoStage {
    param([string]$Source, [string]$Relative)
    if (-not (Test-Path -LiteralPath $Source)) { return $false }
    $dst = Join-Path $StageDir $Relative
    $dir = Split-Path -Parent $dst
    if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    Copy-Item -LiteralPath $Source -Destination $dst -Recurse -Force
    return $true
}

foreach ($dirName in @('src', 'tools', 'assets')) {
    [void](Copy-IntoStage (Join-Path $Root $dirName) $dirName)
}
foreach ($fileName in @('build.bat', 'Loader.ps1', 'loader.ini', 'publish.ps1')) {
    $src = Join-Path $Root $fileName
    if ($fileName -eq 'publish.ps1') { $src = $PSCommandPath }
    if (Test-Path -LiteralPath $src) { [void](Copy-IntoStage $src $fileName) }
}

# screenshots: fresh previews from bin if present, otherwise render via preview.exe
$shotNames = @('ui_main.png', 'ui_main_hover.png', 'ui_vector_idle.png', 'ui_vector_launching.png', 'ui_vector_error.png', 'ui_silent_launched.png', 'ui_robrun_error.png')
$needPreview = $false
foreach ($s in $shotNames) { if (-not (Test-Path -LiteralPath (Join-Path $BinDir $s))) { $needPreview = $true } }
$previewExe = Join-Path $BinDir 'preview.exe'
if ($needPreview -and (Test-Path -LiteralPath $previewExe -PathType Leaf)) {
    Write-Info 'перерисовываю превью через bin\preview.exe...'
    try { Push-Location $Root; & $previewExe $BinDir | Out-Null; Pop-Location } catch { try { Pop-Location } catch { } }
}
foreach ($s in $shotNames) {
    $shot = Join-Path $BinDir $s
    if (Test-Path -LiteralPath $shot) { [void](Copy-IntoStage $shot ('docs\screenshots\' + $s)) }
}

$gitignore = @"
bin/
obj/
dist/
*.user
*.log
*.tmp
.vs/
"@
Write-Utf8NoBom (Join-Path $StageDir '.gitignore') ($gitignore -replace "`r`n", "`n")
Write-Ok ("исходники и скриншоты разложены в {0}" -f $StageDir)

# ---------------------------------------------------------------------------
# 2. runtime zip
# ---------------------------------------------------------------------------
$zipSha = '(not built)'
$dllSha = (Get-FileHash -LiteralPath $LoaderDll -Algorithm SHA256).Hash.ToLowerInvariant()
$zipSizeText = ''

if (-not $SkipRelease -or $DryRun) {
    Write-Step 'Собираю runtime-архив для Release...'
    if (Test-Path -LiteralPath $ReleaseDir) { Remove-Item -LiteralPath $ReleaseDir -Recurse -Force }
    $pkgRoot = Join-Path $ReleaseDir 'MajesticLoader'
    New-Item -ItemType Directory -Force -Path $pkgRoot | Out-Null

    Copy-Item -LiteralPath $LoaderDll -Destination (Join-Path $pkgRoot 'Loader.dll') -Force
    Copy-Item -LiteralPath $IniPath   -Destination (Join-Path $pkgRoot 'loader.ini') -Force
    foreach ($f in @('LoaderHost.exe', 'Loader.ps1')) {
        $src = Join-Path $BinDir $f
        if (-not (Test-Path -LiteralPath $src)) { $src = Join-Path $Root $f }
        if (Test-Path -LiteralPath $src) { Copy-Item -LiteralPath $src -Destination (Join-Path $pkgRoot $f) -Force }
        else { Write-Warn2 "не найден $f — в архив не попадёт" }
    }
    foreach ($d in @('drivers', 'payloads')) {
        $src = Join-Path $BinDir $d
        if (Test-Path -LiteralPath $src) { Copy-Item -LiteralPath $src -Destination (Join-Path $pkgRoot $d) -Recurse -Force }
    }

    $readmeTxt = @"
Majestic Loader $Tag ($ZipName)

1. Распакуй папку MajesticLoader в любое место (не обязательно права админа).
2. Запусти Loader.ps1 (без окна консоли) или LoaderHost.exe.
3. Majestic Vector -> Launch -> NightRun5.dll (подтверди UAC).
4. Majestic Silent -> Launch -> 8jdd23.dll (подтверди UAC).
5. RobRun -> LOAD DRIVER (нужны права администратора) -> LAUNCH.

Настройки: loader.ini рядом с Loader.dll.
Если loader.ini удалить — он создастся заново с настройками по умолчанию.
SHA-256 Loader.dll: $dllSha
"@
    Write-Utf8NoBom (Join-Path $pkgRoot 'README.txt') ($readmeTxt -replace "`r`n", "`r`n")

    if (Test-Path -LiteralPath $ZipPath) { Remove-Item -LiteralPath $ZipPath -Force }
    Compress-Archive -Path $pkgRoot -DestinationPath $ZipPath -CompressionLevel Optimal -Force
    $zipSha = (Get-FileHash -LiteralPath $ZipPath -Algorithm SHA256).Hash.ToLowerInvariant()
    $zipSizeText = Format-Size (Get-Item -LiteralPath $ZipPath).Length
    Write-Ok ("{0} ({1}), sha256: {2}" -f $ZipName, $zipSizeText, $zipSha)
} else {
    Write-Step 'Release пропущен (-SkipRelease): zip не собираю.'
}

# ---------------------------------------------------------------------------
# 3. README.md + release notes
# ---------------------------------------------------------------------------
Write-Step 'Генерирую README.md и release-ноты...'

$readmeTpl = @'
<div align="center">

# Majestic Loader

**Тёмный лоадер с «подписками»: RobRun · Majestic Vector · Majestic Silent**

[![Windows x64](https://img.shields.io/badge/platform-Windows%20x64-0078D6?style=for-the-badge&logo=windows&logoColor=white)](#)
[![C++17](https://img.shields.io/badge/C%2B%2B-17-00599C?style=for-the-badge&logo=cplusplus&logoColor=white)](#)
[![GDI+](https://img.shields.io/badge/UI-GDI%2B-FF6B6B?style=for-the-badge)](#)
[![Release](https://img.shields.io/github/v/release/{{OWNER}}/{{REPO}}?style=for-the-badge&color=FF8C42&label=release)](https://github.com/{{OWNER}}/{{REPO}}/releases/latest)
[![Downloads](https://img.shields.io/github/downloads/{{OWNER}}/{{REPO}}/total?style=for-the-badge&color=2ECC71&label=downloads)](https://github.com/{{OWNER}}/{{REPO}}/releases)

<img src="docs/screenshots/ui_main.png" width="880" alt="Majestic Loader — главный экран">

</div>

---

## 🖤 Что это

**Majestic Loader** — нативный Win32-лоадер в виде одной `Loader.dll` (C++17, GDI+, без сторонних библиотек и без ImGui).
Тёмный интерфейс в стиле «подписок»: три карточки продуктов, у каждой — свой экран с шагами **Load Driver** → **Launch**,
живые статусы, спиннеры, плавные ховеры и акцентный цвет под продукт.

Всё упаковано в одну dll: арт RobRun и обе `rundll`-длллки вшиты RCDATA-ресурсами, так что рядом нужен только `loader.ini`.

<table>
<tr>
<td width="50%">

### ⚡ Majestic Vector
`rundll=NightRun5.dll` — длллка вшита в лоадер, шаг драйвера пропускается.
По `Launch` распаковывается в `%TEMP%\MajesticLoader` и стартует
`rundll32.exe "<path>",Run` с подтверждением UAC.

</td>
<td width="50%">

### 🟡 Majestic Silent
`rundll=8jdd23.dll` — второй встроенный payload, запускается так же:
`Launch` → `rundll32` от администратора → зелёный статус с PID.

</td>
</tr>
</table>

## ✨ Фишки

- 🎨 **Кастомный UI на GDI+** — безрамочное окно 680×500, скруглённые панели, точечный паттерн, акценты под каждый продукт.
- 🧩 **Три продукта в одной dll** — RobRun (арт-карточка), Majestic Vector и Majestic Silent (текст на чёрном).
- 🔌 **Драйвер через SCM** — для RobRun: `OpenSCManager` → `CreateService`/`StartService` (`SERVICE_KERNEL_DRIVER`), при закрытии окна служба останавливается и удаляется (`cleanup_driver=1`).
- 🚀 **Rundll-режим** — `rundll=NightRun5.dll` / `8jdd23.dll`: длллка достаётся из ресурса, запускается `rundll32 ...,Run` с `runas` (UAC) и показывается статус/PID или понятная ошибка.
- ⚙️ **`loader.ini`** — пути, службы, аргументы, инъекция (`inject_dll` / `inject_target`); если конфига нет — создаётся заново.
- 🖥️ **DPI-aware** и перетаскивание окна за пустые места, `Esc` — назад/закрыть.
- 🛠️ **Ноль зависимостей** — `/MT` статический CRT, только системные `user32/gdi32/gdiplus/advapi32/ole32/shell32`.

## 📦 Продукты

| Карточка | Как запускается | Что делает |
|---|---|---|
| **RobRun** | `driver=drivers\robrun.sys` + `launch=payloads\robrun.exe` | `LOAD DRIVER` грузит kernel-драйвер через SCM, `LAUNCH` запускает `robrun.exe` (overlay-меню, шрифты в `payloads\fonts`) |
| **Majestic Vector** | `rundll=NightRun5.dll` | встроенная dll из ресурса → `%TEMP%\MajesticLoader\NightRun5.dll` → `rundll32 ...,Run` (UAC) |
| **Majestic Silent** | `rundll=8jdd23.dll` | то же самое для `8jdd23.dll` |

<h2 align="center">📸 Скриншоты</h2>

| Majestic Vector | Majestic Silent |
|:---:|:---:|
| <img src="docs/screenshots/ui_vector_idle.png" width="420" alt="Majestic Vector"> | <img src="docs/screenshots/ui_silent_launched.png" width="420" alt="Majestic Silent"> |
| Шаг `Load Driver` пропущен — `Launch` активен сразу | Успешный запуск `8jdd23.dll` через `rundll32` |

| Majestic Vector — запуск | Ошибка UAC | RobRun — ошибка драйвера |
|:---:|:---:|:---:|
| <img src="docs/screenshots/ui_vector_launching.png" width="280" alt="Launching"> | <img src="docs/screenshots/ui_vector_error.png" width="280" alt="UAC cancelled"> | <img src="docs/screenshots/ui_robrun_error.png" width="280" alt="Driver error"> |

## 📥 Скачать

Готовый архив: **[{{ZIP}}](https://github.com/{{OWNER}}/{{REPO}}/releases/latest)** · `{{ZIPSIZE}}` · тег `{{TAG}}`

| Файл | SHA-256 |
|---|---|
| `{{ZIP}}` | `{{ZIPSHA}}` |
| `Loader.dll` | `{{DLLSHA}}` |

Внутри архива `MajesticLoader\`:

```
MajesticLoader/
├── Loader.dll          # x64, UI + RobRun-арт + NightRun5.dll + 8jdd23.dll внутри
├── loader.ini          # конфиг продуктов
├── Loader.ps1          # запуск без окна консоли (грузит Loader.dll в 64-битный PowerShell)
├── LoaderHost.exe      # простой exe-хост
├── README.txt
├── drivers/
│   └── robrun.sys
└── payloads/
    ├── robrun.exe
    └── fonts/*.ttf
```

## 🚀 Быстрый старт

1. Скачай `{{ZIP}}` со страницы [релизов](https://github.com/{{OWNER}}/{{REPO}}/releases/latest) и распакуй в любую папку.
2. Запусти **`Loader.ps1`** (без консольного окна) или `LoaderHost.exe`:

   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File .\MajesticLoader\Loader.ps1
   ```

3. Выбери карточку:
   - **Majestic Vector** → `Launch` → подтверди UAC → в статусе `Запущено: NightRun5.dll · rundll32 (PID …)`;
   - **Majestic Silent** → `Launch` → подтверди UAC → `Запущено: 8jdd23.dll · rundll32 (PID …)`;
   - **RobRun** → `LOAD DRIVER` (лоадер должен быть запущен от администратора) → `LAUNCH`.
4. Если отменить UAC — появится красный статус «Запуск отменён: нужны права администратора (UAC).»

## ⚙️ `loader.ini`

Создаётся рядом с `Loader.dll` при первом запуске (UTF-8 с BOM или без, можно UTF-16LE). Пути относительные — от папки с `Loader.dll`.

```ini
[Loader]
cleanup_driver=1

[RobRun]
title=RobRun
driver=drivers\robrun.sys
service=RobRunDrv
launch=payloads\robrun.exe
rundll=
args=
inject_dll=
inject_target=

[Vector]
title=Majestic Vector
rundll=NightRun5.dll

[Silent]
title=Majestic Silent
rundll=8jdd23.dll
```

| Ключ | Смысл |
|---|---|
| `driver`, `service` | путь к `.sys` и имя службы для `Load Driver` (SCM) |
| `launch`, `args` | exe для `CreateProcessW` и его аргументы |
| `rundll` | dll для `rundll32 "<path>",Run` (с UAC); имя без слэшей ищется среди встроенных (`NightRun5.dll`, `8jdd23.dll`), путь со слэшами — внешний файл. Шаг `Load Driver` для такого продукта пропускается |
| `inject_dll`, `inject_target` | опциональный инжект dll в процесс после/вместо запуска exe (`CreateRemoteThread` + `LoadLibraryW`, та же разрядность) |
| `cleanup_driver` | останавливать и удалять службы, запущенные лоадером, при выходе |
| `title` | подпись на карточке и экране продукта |

## 🛠️ Сборка из исходников

Нужны только **MSVC 2022 Build Tools** (MSVC v143 + Windows SDK) — без CMake, Node и прочего.

```powershell
git clone https://github.com/{{OWNER}}/{{REPO}}.git
cd {{REPO}}
.\build.bat            # bin\Loader.dll, bin\LoaderHost.exe, bin\preview.exe + раскладка RobRun
.\bin\LoaderHost.exe   # запуск
.\build_preview.bat    # только bin\preview.exe (рендер состояний UI в PNG)
```

Публикация релиза (этот же скрипт лежит в репозитории):

```powershell
$env:GITHUB_TOKEN = 'ghp_...'   # classic token, scope repo
powershell -NoProfile -ExecutionPolicy Bypass -File .\publish.ps1 -Tag v{{TAGNO}}
```

## 🗂️ Структура

```
src/
├── ui_app.cpp        DllMain, окно, WndProc, анимации, фоновые потоки, LoaderStart/LoaderStop
├── ui_render.cpp     вся отрисовка GDI+ (главный экран, экран продукта, кнопки, спиннеры)
├── ui_types.h        Product/Config, layout, HitTest, состояния шагов
├── config.cpp/.h     парсер loader.ini, дефолтный конфиг, пути
├── driver.cpp/.h     загрузка/выгрузка kernel-драйвера через SCM
├── launch.cpp/.h     CreateProcessW, инжект dll, извлечение встроенных dll и rundll32 runas
├── loader.rc         RCDATA: robrun.png, NightRun5.dll, 8jdd23.dll
tools/
├── host.cpp          LoaderHost.exe (--smoke для автотеста)
└── preview.cpp       рендер всех состояний UI в PNG
assets/               robrun.png, NightRun5.dll, 8jdd23.dll
docs/screenshots/     превью для README
build.bat             сборка всего + раскладка RobRun из ..\robrun-glacier
Loader.ps1            one-command запуск Loader.dll без консоли
publish.ps1           публикация на GitHub (репозиторий + README + Release + zip)
```

## ⚠️ Примечания

- Только **Windows x64**; `Loader.dll` грузится в 64-битный процесс (PowerShell x64 / `LoaderHost.exe`).
- **RobRun**: `robrun.sys` должен быть подписан (или включён test signing); для `LOAD DRIVER` нужны права администратора. Без подписи SCM вернёт ошибку 577/1275 — лоадер покажет её человеческим текстом.
- **Vector / Silent**: длллки извлекаются в `%TEMP%\MajesticLoader\` и запускаются `rundll32` с повышением прав (UAC). Если файл занят запущенным `rundll32`, создаётся свежая копия.
- Антивирус/Defender может ругаться на встроенные payload'ы и драйвер — это ожидаемо для такого рода софта.
- Длллки `NightRun5.dll` и `8jdd23.dll` взяты из публичных репозиториев `majok998/zapret-youtube` и `majok998/zapret-discord`.

<div align="center">

---

**Majestic Loader** · {{TAG}} · собрано {{DATE}}

</div>
'@

$tagNo = $Tag.TrimStart('v', 'V')
$readme = $readmeTpl
$readme = $readme.Replace('{{OWNER}}', $ownerLower)
$readme = $readme.Replace('{{REPO}}', $Repo)
$readme = $readme.Replace('{{TAG}}', $Tag)
$readme = $readme.Replace('{{TAGNO}}', $(if ($tagNo) { $tagNo } else { '1.0.0' }))
$readme = $readme.Replace('{{ZIP}}', $ZipName)
$readme = $readme.Replace('{{ZIPSHA}}', $zipSha)
$readme = $readme.Replace('{{ZIPSIZE}}', $(if ($zipSizeText) { $zipSizeText } else { 'см. Release' }))
$readme = $readme.Replace('{{DLLSHA}}', $dllSha)
$readme = $readme.Replace('{{DATE}}', (Get-Date -Format 'yyyy-MM-dd'))
$readme = ($readme -replace "`r`n", "`n").TrimEnd() + "`n"
Write-Utf8NoBom (Join-Path $StageDir 'README.md') $readme

$notesTpl = @'
## Majestic Loader {{TAG}}

Тёмный лоадер с подписками: **RobRun**, **Majestic Vector**, **Majestic Silent**.

### Что внутри
- `Loader.dll` — x64, всё в одной dll: UI (GDI+), арт RobRun, встроенные `NightRun5.dll` (Vector) и `8jdd23.dll` (Silent)
- `LoaderHost.exe` — простой хост для запуска
- `Loader.ps1` — запуск без консольного окна
- `loader.ini` — конфиг продуктов
- `drivers/robrun.sys`, `payloads/robrun.exe`, `payloads/fonts/` — RobRun

### Как запустить
1. Скачай `{{ZIP}}` и распакуй в любую папку.
2. Запусти `Loader.ps1` (или `LoaderHost.exe`).
3. **Majestic Vector** → `Launch` → `NightRun5.dll` (подтверди UAC).
4. **Majestic Silent** → `Launch` → `8jdd23.dll` (подтверди UAC).
5. **RobRun** → `LOAD DRIVER` (от администратора) → `LAUNCH`.

### SHA-256
| Файл | Хеш |
|---|---|
| `{{ZIP}}` | `{{ZIPSHA}}` |
| `Loader.dll` | `{{DLLSHA}}` |
'@
$notes = $notesTpl.Replace('{{TAG}}', $Tag).Replace('{{ZIP}}', $ZipName).Replace('{{ZIPSHA}}', $zipSha).Replace('{{DLLSHA}}', $dllSha)
$notes = ($notes -replace "`r`n", "`n").TrimEnd()
Write-Utf8NoBom (Join-Path $DistDir 'RELEASE_NOTES.md') ($notes + "`n")
Write-Ok 'README.md -> dist\repo\README.md, release-ноты -> dist\RELEASE_NOTES.md'

# ---------------------------------------------------------------------------
# DryRun: показать результат и выйти
# ---------------------------------------------------------------------------
if ($DryRun) {
    $stageFiles = @(Get-ChildItem -LiteralPath $StageDir -Recurse -File)
    $stageSize = ($stageFiles | Measure-Object -Property Length -Sum).Sum
    Write-Host ''
    Write-Host '  ================== DRY RUN: всё готово локально ==================' -ForegroundColor Green
    Write-Host ("  repo:        {0}  ({1} файлов, {2})" -f $StageDir, $stageFiles.Count, (Format-Size ([long]$stageSize))) -ForegroundColor White
    Write-Host ("  release zip: {0}  ({1})" -f $ZipPath, $zipSizeText) -ForegroundColor White
    Write-Host ("  notes:       {0}" -f (Join-Path $DistDir 'RELEASE_NOTES.md')) -ForegroundColor White
    Write-Host ("  Loader.dll:  sha256 {0}" -f $dllSha) -ForegroundColor DarkGray
    if ($zipSha -ne '(not built)') { Write-Host ("  zip:         sha256 {0}" -f $zipSha) -ForegroundColor DarkGray }
    Write-Host ''
    Write-Host '  Файлы в repo:' -ForegroundColor Gray
    foreach ($f in ($stageFiles | Sort-Object FullName)) {
        $rel = $f.FullName.Substring($StageDir.Length + 1)
        Write-Host ("    {0,-46} {1,10}" -f $rel, (Format-Size $f.Length)) -ForegroundColor DarkGray
    }
    Write-Host ''
    Write-Host '  Чтобы реально залить на GitHub:' -ForegroundColor Yellow
    Write-Host "    `$env:GITHUB_TOKEN = 'ghp_...'" -ForegroundColor White
    Write-Host ("    powershell -NoProfile -ExecutionPolicy Bypass -File .\publish.ps1 -Repo {0} -Tag {1}{2}" -f $Repo, $Tag, $(if ($Private) { ' -Private' } else { '' })) -ForegroundColor White
    Write-Host ''
    exit 0
}

# ---------------------------------------------------------------------------
# 4. create / open repo
# ---------------------------------------------------------------------------
Write-Step ("Репозиторий {0}/{1}..." -f $Owner, $Repo)
$repoExists = $false
$repoInfo = $null
try {
    $repoInfo = Invoke-Api -Path "/repos/$Owner/$Repo"
    $repoExists = $true
} catch {
    $info = Get-ErrorInfo $_
    if ($info.Status -ne 404) { Fail ("Не удалось проверить репозиторий: " + (Get-ErrorMessage $_)) }
}

if (-not $repoExists) {
    $body = @{
        name          = $Repo
        description   = $Description
        private       = [bool]$Private
        has_issues    = $true
        has_wiki      = $false
        has_projects  = $false
        auto_init     = $false
    }
    $createPath = if ($Owner -eq $login) { '/user/repos' } else { "/orgs/$Owner/repos" }
    try {
        $repoInfo = Invoke-Api -Method POST -Path $createPath -Body $body
        Write-Ok ("создан новый репозиторий: {0}" -f $repoInfo.html_url)
    } catch {
        Fail ("Не удалось создать репозиторий: " + (Get-ErrorMessage $_))
    }
} else {
    Write-Ok ("репозиторий уже существует: {0}" -f $repoInfo.html_url)
}
$defaultBranch = [string]$repoInfo.default_branch
if (-not $defaultBranch) { $defaultBranch = 'main' }

# ---------------------------------------------------------------------------
# 5. commit staged files via Git Data API
# ---------------------------------------------------------------------------
Write-Step ("Заливаю файлы в ветку {0}..." -f $defaultBranch)
$parentSha = $null
$baseTreeSha = $null
try {
    $ref = Invoke-Api -Path "/repos/$Owner/$Repo/git/ref/heads/$defaultBranch"
    $parentSha = [string]$ref.object.sha
    $parentCommit = Invoke-Api -Path "/repos/$Owner/$Repo/git/commits/$parentSha"
    $baseTreeSha = [string]$parentCommit.tree.sha
    Write-Info ("поверх существующего коммита {0}" -f $parentSha.Substring(0, [Math]::Min(7, $parentSha.Length)))
} catch {
    $info = Get-ErrorInfo $_
    if ($info.Status -ne 404 -and $info.Status -ne 409) { Fail ("Не удалось получить ветку: " + (Get-ErrorMessage $_)) }
    Write-Info 'репозиторий пустой — это будет первый коммит'
}

$stageFiles = @(Get-ChildItem -LiteralPath $StageDir -Recurse -File | Sort-Object FullName)
$treeEntries = New-Object System.Collections.ArrayList
$n = 0
foreach ($f in $stageFiles) {
    $n++
    $rel = ($f.FullName.Substring($StageDir.Length + 1)) -replace '\\', '/'
    $b64 = [Convert]::ToBase64String([IO.File]::ReadAllBytes($f.FullName))
    Write-Host ("     [{0,2}/{1}] {2}" -f $n, $stageFiles.Count, $rel) -ForegroundColor DarkGray
    try {
        $blob = Invoke-Api -Method POST -Path "/repos/$Owner/$Repo/git/blobs" -Body @{ content = $b64; encoding = 'base64' }
    } catch {
        Fail ("Не удалось загрузить blob {0}: {1}" -f $rel, (Get-ErrorMessage $_))
    }
    [void]$treeEntries.Add(@{ path = $rel; mode = '100644'; type = 'blob'; sha = [string]$blob.sha })
}

$treeBody = @{ tree = @($treeEntries.ToArray()) }
if ($baseTreeSha) { $treeBody['base_tree'] = $baseTreeSha }
try {
    $tree = Invoke-Api -Method POST -Path "/repos/$Owner/$Repo/git/trees" -Body $treeBody
} catch {
    Fail ("Не удалось создать tree: " + (Get-ErrorMessage $_))
}

$commitBody = @{
    message = "Majestic Loader $Tag - UI, embedded DLLs, docs"
    tree    = [string]$tree.sha
}
if ($parentSha) { $commitBody['parents'] = @($parentSha) }
try {
    $commit = Invoke-Api -Method POST -Path "/repos/$Owner/$Repo/git/commits" -Body $commitBody
} catch {
    Fail ("Не удалось создать коммит: " + (Get-ErrorMessage $_))
}
$commitSha = [string]$commit.sha

try {
    if ($parentSha) {
        [void](Invoke-Api -Method PATCH -Path "/repos/$Owner/$Repo/git/refs/heads/$defaultBranch" -Body @{ sha = $commitSha; force = $true })
    } else {
        [void](Invoke-Api -Method POST -Path "/repos/$Owner/$Repo/git/refs" -Body @{ ref = "refs/heads/$defaultBranch"; sha = $commitSha })
    }
} catch {
    Fail ("Не удалось обновить ветку: " + (Get-ErrorMessage $_))
}
Write-Ok ("коммит {0} в {1}, файлов: {2}" -f $commitSha.Substring(0, 7), $defaultBranch, $stageFiles.Count)

# repo description / homepage / topics (best effort)
try {
    $home = "https://github.com/$Owner/$Repo/releases/latest"
    [void](Invoke-Api -Method PATCH -Path "/repos/$Owner/$Repo" -Body @{ description = $Description; homepage = $home })
} catch { Write-Warn2 ("не удалось обновить описание репо: " + (Get-ErrorMessage $_)) }
try {
    [void](Invoke-Api -Method PUT -Path "/repos/$Owner/$Repo/topics" -Body @{ names = @('windows', 'cpp', 'gdiplus', 'win32', 'loader', 'majestic') })
} catch { Write-Warn2 ("не удалось выставить топики: " + (Get-ErrorMessage $_)) }

# ---------------------------------------------------------------------------
# 6. release + asset upload
# ---------------------------------------------------------------------------
$releaseUrl = "https://github.com/$Owner/$Repo/releases/tag/$Tag"
if ($SkipRelease) {
    Write-Ok 'Release пропущен (-SkipRelease).'
} elseif (-not (Test-Path -LiteralPath $ZipPath -PathType Leaf)) {
    Write-Warn2 "нет $ZipPath — Release не создаю"
} else {
    Write-Step ("Публикую Release {0}..." -f $Tag)
    $release = $null
    try {
        $release = Invoke-Api -Method POST -Path "/repos/$Owner/$Repo/releases" -Body @{
            tag_name         = $Tag
            target_commitish = $commitSha
            name             = "$Title $Tag"
            body             = $notes
            draft            = $false
            prerelease       = $false
            make_latest      = 'true'
        }
        Write-Ok ("создан релиз: {0}" -f $release.html_url)
    } catch {
        $info = Get-ErrorInfo $_
        if ($info.Status -eq 422) {
            try {
                $release = Invoke-Api -Path "/repos/$Owner/$Repo/releases/tags/$Tag"
                $release = Invoke-Api -Method PATCH -Path "/repos/$Owner/$Repo/releases/$($release.id)" -Body @{
                    name        = "$Title $Tag"
                    body        = $notes
                    make_latest = 'true'
                }
                Write-Ok ("обновлён существующий релиз: {0}" -f $release.html_url)
            } catch {
                Fail ("Не удалось обновить релиз: " + (Get-ErrorMessage $_))
            }
        } else {
            Fail ("Не удалось создать релиз: " + (Get-ErrorMessage $_))
        }
    }

    $releaseId = [string]$release.id
    $releaseUrl = [string]$release.html_url

    # remove previous asset with the same name (re-upload)
    try {
        $assets = Invoke-Api -Path "/repos/$Owner/$Repo/releases/$releaseId/assets"
        foreach ($a in @($assets)) {
            if ($a -and $a.name -eq $ZipName) {
                [void](Invoke-Api -Method DELETE -Path "/repos/$Owner/$Repo/releases/assets/$($a.id)")
                Write-Info ("удалён старый ассет {0}" -f $ZipName)
            }
        }
    } catch { Write-Warn2 ("не удалось проверить старые ассеты: " + (Get-ErrorMessage $_)) }

    $uploadTemplate = [string]$release.upload_url
    $uploadBase = ($uploadTemplate -replace '\{.*\}$', '')
    $uploadUrl = $uploadBase + '?name=' + [Uri]::EscapeDataString($ZipName)
    Write-Info ("загружаю {0} ({1})..." -f $ZipName, $zipSizeText)
    $uploadHeaders = @{
        Authorization = "Bearer $Token"
        Accept        = 'application/vnd.github+json'
        'User-Agent'  = 'majestic-loader-publish'
    }
    $uploaded = $false
    for ($attempt = 1; $attempt -le 3 -and -not $uploaded; $attempt++) {
        try {
            $asset = Invoke-RestMethod -Method Post -Uri $uploadUrl -Headers $uploadHeaders `
                -ContentType 'application/zip' -InFile $ZipPath -ErrorAction Stop
            Write-Ok ("ассет загружен: {0} ({1} байт)" -f $asset.name, $asset.size)
            $uploaded = $true
        } catch {
            $msg = Get-ErrorMessage $_
            if ($attempt -ge 3) { Fail ("Не удалось загрузить ассет: " + $msg) }
            Write-Warn2 ("попытка {0}/3 не удалась: {1} — повторяю..." -f $attempt, $msg)
            Start-Sleep -Seconds (2 * $attempt)
        }
    }
}

# ---------------------------------------------------------------------------
# summary
# ---------------------------------------------------------------------------
Write-Host ''
Write-Host '  ====================== ГОТОВО ======================' -ForegroundColor Green
Write-Host ("   Repo:     https://github.com/{0}/{1}" -f $Owner, $Repo) -ForegroundColor White
if (-not $SkipRelease) { Write-Host ("   Release:  {0}" -f $releaseUrl) -ForegroundColor White }
Write-Host ("   Archive:  {0} ({1})" -f $ZipName, $zipSizeText) -ForegroundColor White
Write-Host ("   SHA-256:  {0}" -f $zipSha) -ForegroundColor DarkGray
Write-Host ("   Loader:   {0}" -f $dllSha) -ForegroundColor DarkGray
Write-Host '  ====================================================' -ForegroundColor Green
Write-Host ''
exit 0
