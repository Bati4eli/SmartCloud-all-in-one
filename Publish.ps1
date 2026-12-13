#requires -Version 7.0
param(
    [Parameter(Mandatory, Position = 0)]
    [ValidateSet('dev', 'prod')]
    [string]$Stand,
    [Parameter(Position = 1)]
    [ValidateSet('all', 'backend', 'web', 'android', 'desktop')]
    [string]$Component = 'all',
    [switch]$Plan
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
$OutputEncoding = [Console]::OutputEncoding
$Stand = $Stand.ToLowerInvariant()
$Component = $Component.ToLowerInvariant()

$backend = Join-Path $PSScriptRoot 'SmartCloud-Backend-apps'
$web = Join-Path $PSScriptRoot 'SmartCloud-Frontend'
$android = Join-Path $PSScriptRoot 'SmartCloud-Android'
$desktop = Join-Path $PSScriptRoot 'SmartCloud-Desktop-Avalonia'
$compose = Join-Path $backend 'CI-CD-local'
$components = if ($Component -eq 'all') { 'backend', 'web', 'android', 'desktop' } else { @($Component) }
$apiServices = @('app-cloud-api', 'app-cloud-file-gateway', 'app-cloud-realtime-gateway')
$javaServices = if ($Stand -eq 'dev') { $apiServices + 'app-cloud-media-worker' } else { $apiServices }
$devServices = $javaServices + @('app-py-location-preview', 'app-py-face-detector', 'app-py-image-embedder')
$now = [DateTimeOffset]::UtcNow
$androidVersionCode = 1000000 + $now.ToUnixTimeSeconds() - 1735689600
$androidVersionName = $now.ToString("'v'yyyy.MM.dd-HHmmss")
$desktopVersion = '{0}.{1}.{2}' -f $now.Year, ($now.Month * 100 + $now.Day), (1000000 + [int]$now.ToString('HHmmss'))
$logs = Join-Path $env:LOCALAPPDATA 'SmartCloud/PublishLogs'
$versionsPath = Join-Path $logs "versions-$Stand.json"

# Читает пары NAME=value как строки, без выполнения или подстановки переменных.
function Read-PublishSettings {
    param([string]$Path)

    if (!(Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "Файл настроек не найден: $Path"
    }

    $settings = @{}
    $lineNumber = 0
    foreach ($rawLine in Get-Content -LiteralPath $Path -Encoding utf8) {
        $lineNumber++
        $line = $rawLine.Trim()
        if (!$line -or $line.StartsWith('#')) { continue }
        if ($line -notmatch '^(?<name>[A-Za-z_][A-Za-z0-9_]*)\s*=\s*(?<value>.*)$') {
            throw "PUBLISH.env, строка ${lineNumber}: ожидается NAME=value"
        }
        $name = $Matches.name
        $value = $Matches.value.Trim()
        if ($value.Length -ge 2 -and $value[0] -in '"', "'" -and $value[-1] -eq $value[0]) {
            $value = $value.Substring(1, $value.Length - 2)
        }
        $settings[$name] = $value
    }
    return $settings
}

# Записывает только сообщения задачи и вывод её команд.
function Write-Log {
    param([string]$Message)

    Write-Host $Message
    if ($null -ne $logWriter) { $logWriter.WriteLine($Message) }
}

# Запускает команду в каталоге её проекта и печатает вывод с отступом.
function Invoke-Tool {
    param([string]$Directory, [string]$Executable, [string[]]$Arguments)

    Push-Location -LiteralPath $Directory
    try {
        & $Executable @Arguments 2>&1 | ForEach-Object { Write-Log "    $_" }
        if ($LASTEXITCODE -ne 0) {
            throw "$Executable завершился с кодом $LASTEXITCODE"
        }
    } finally {
        Pop-Location
    }
}

# Измеряет каждый шаг, сохраняет его вывод и останавливает задачу при ошибке.
function Invoke-Step {
    param([string]$Name, [scriptblock]$Action, [switch]$Delivers)

    Write-Log "  ▶️  $Name"
    if ($Plan) { return }
    # После начала доставки сбой уже не гарантирует, что на стенде осталась прежняя сборка.
    if ($Delivers) { $script:deliveringTarget = $target }
    $timer = [Diagnostics.Stopwatch]::StartNew()
    try {
        & $Action
        Write-Log ('  ✅ {0} · {1:hh\:mm\:ss\.fff}' -f $Name, $timer.Elapsed)
    } catch {
        Write-Log ('  ❌ {0} · {1:hh\:mm\:ss\.fff}' -f $Name, $timer.Elapsed)
        throw
    }
}

# Версия сборки: у клиентов — номер релиза, у backend и web — дата и хеш коммита.
function Get-TargetVersion {
    param([string]$Name)

    if ($Name -eq 'android') { return $androidVersionName }
    if ($Name -eq 'desktop') { return $desktopVersion }
    $repository = if ($Name -eq 'backend') { $backend } else { $web }
    $version = git -C $repository log -1 --date=format:%Y.%m.%d --format=%cd-%h
    if (git -C $repository status --porcelain) { $version += '+правки' }
    return $version
}

# Читает версии последних успешных публикаций на выбранный стенд.
function Read-PublishedVersions {
    if (!(Test-Path -LiteralPath $versionsPath -PathType Leaf)) { return @{} }
    return Get-Content -LiteralPath $versionsPath -Raw -Encoding utf8 | ConvertFrom-Json -AsHashtable
}

# Печатает версию каждого приложения и то, обновилось ли оно в этом запуске.
function Write-Summary {
    $versions = Read-PublishedVersions
    Write-Log "`n📋 Итого · $Stand"
    foreach ($name in 'backend', 'web', 'android', 'desktop') {
        $version = if ($versions[$name]) { $versions[$name] } else { 'версия неизвестна' }
        $state = if ($name -in $updatedTargets) {
            '✅ обновлено'
        } elseif ($name -eq $deliveringTarget) {
            $version = $targetVersion
            '⚠️ сбой при публикации, проверь стенд: могло обновиться частично'
        } else {
            '⏸️ осталась предыдущая сборка'
        }
        Write-Log ("* {0,-7}`t-`t{1,-25}`t-`t{2}" -f $name, $version, $state)
    }
}

$keyName = "SMARTCLOUD_RELEASE_KEY_$($Stand.ToUpperInvariant())"
$publishSettingsPath = Join-Path $PSScriptRoot 'PUBLISH.env'
$publishVariables = @(
    'DEPLOY_HOST', 'DEPLOY_USER', 'SMARTCLOUD_KEYSTORE_FILE', 'SMARTCLOUD_KEYSTORE_PASSWORD',
    'SMARTCLOUD_KEY_ALIAS', 'SMARTCLOUD_KEY_PASSWORD', 'SMARTCLOUD_GIT_BASH', 'VPK'
)
$previousEnvironment = @{}
$logWriter = $null
$mutex = $null
$lockAcquired = $false
$updatedTargets = @()
$deliveringTarget = $null
$total = [Diagnostics.Stopwatch]::StartNew()
try {
    if (!$Plan) {
        New-Item -ItemType Directory -Force -Path $logs | Out-Null
        $log = Join-Path $logs ("{0}-{1}-{2}-{3}.log" -f $now.ToString('yyyyMMdd-HHmmss-fff'), $Stand, $Component, $PID)
        $logWriter = [IO.StreamWriter]::new($log, $false, $OutputEncoding)
        $logWriter.AutoFlush = $true
        $mutex = [Threading.Mutex]::new($false, 'SmartCloud.Publish')
        try {
            $lockAcquired = $mutex.WaitOne(0)
        } catch [Threading.AbandonedMutexException] {
            $lockAcquired = $true
        }
        if (!$lockAcquired) { throw 'Уже идёт локальная публикация SmartCloud' }
    }

    $heading = if ($Plan) { '📝 План' } else { '🚀 Публикация' }
    Write-Log "$heading · $Stand · $Component"
    Invoke-Step 'Проверка локальных инструментов и настроек' {
        $settings = Read-PublishSettings $publishSettingsPath
        $shipsToProd = $Stand -eq 'prod' -and ('backend' -in $components -or 'web' -in $components)
        $publishesClients = 'android' -in $components -or 'desktop' -in $components
        $signsProdApk = $Stand -eq 'prod' -and 'android' -in $components
        $selectedEnvironment = @{}
        foreach ($name in $publishVariables) {
            $selectedEnvironment[$name] = if (!$name.StartsWith('SMARTCLOUD_KEY') -or $signsProdApk) {
                $settings[$name]
            } else { $null }
        }
        $selectedEnvironment['SMARTCLOUD_RELEASE_KEY'] = if ($publishesClients -or ($Stand -eq 'dev' -and 'backend' -in $components)) {
            $settings[$keyName]
        }
        $selectedEnvironment['SMARTCLOUD_RELEASE_KEY_DEV'] = $null
        $selectedEnvironment['SMARTCLOUD_RELEASE_KEY_PROD'] = $null
        foreach ($name in $selectedEnvironment.Keys) {
            $previousEnvironment[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
            $value = if ($selectedEnvironment[$name]) { $selectedEnvironment[$name] } else { $null }
            [Environment]::SetEnvironmentVariable($name, $value, 'Process')
        }
        if ($publishesClients -and !$env:SMARTCLOUD_RELEASE_KEY) {
            throw "Укажи $keyName в PUBLISH.env"
        }
        if ($shipsToProd -and !$env:DEPLOY_HOST) {
            throw 'Укажи DEPLOY_HOST в PUBLISH.env для доставки на VPS по SSH'
        }
        if ('web' -in $components -or 'backend' -in $components) {
            Get-Command docker -ErrorAction Stop | Out-Null
        }
        if ($shipsToProd -or 'desktop' -in $components) {
            $git = (Get-Command git.exe -ErrorAction Stop).Source
            $bash = if ($env:SMARTCLOUD_GIT_BASH) { $env:SMARTCLOUD_GIT_BASH } else {
                Join-Path (Split-Path (Split-Path $git)) 'bin/bash.exe'
            }
            if (!(Test-Path -LiteralPath $bash -PathType Leaf)) {
                throw 'Git Bash не найден. Укажи полный путь к bash.exe в SMARTCLOUD_GIT_BASH в PUBLISH.env'
            }
            Set-Variable -Name bash -Value $bash -Scope Script
        }
        if ('desktop' -in $components) {
            Get-Command dotnet -ErrorAction Stop | Out-Null
            $vpkCommand = if ($env:VPK) { $env:VPK } else { 'vpk' }
            $vpkPath = (Get-Command $vpkCommand -ErrorAction Stop).Source
            # Обновление установленного SmartCloud завершает все процессы из своей папки, в том числе vpk.
            foreach ($appId in 'SmartCloud', 'SmartCloudDev') {
                $appDirectory = (Join-Path $env:LOCALAPPDATA $appId) + [IO.Path]::DirectorySeparatorChar
                if ([IO.Path]::GetFullPath($vpkPath).StartsWith($appDirectory, [StringComparison]::OrdinalIgnoreCase)) {
                    throw "vpk лежит в папке приложения $appDirectory, и обновление SmartCloud прервёт сборку. Укажи в VPK в PUBLISH.env другой путь, например $HOME\.dotnet\tools\vpk.exe"
                }
            }
        }
        if ($signsProdApk) {
            foreach ($name in 'SMARTCLOUD_KEYSTORE_FILE', 'SMARTCLOUD_KEYSTORE_PASSWORD', 'SMARTCLOUD_KEY_ALIAS', 'SMARTCLOUD_KEY_PASSWORD') {
                if (![Environment]::GetEnvironmentVariable($name)) { throw "Укажи $name в PUBLISH.env для подписи Android prod" }
            }
            if (!(Test-Path -LiteralPath $env:SMARTCLOUD_KEYSTORE_FILE -PathType Leaf)) {
                throw 'Файл SMARTCLOUD_KEYSTORE_FILE не найден'
            }
        }
    }

    foreach ($target in $components) {
        Write-Log "`n  📦 $target · $Stand"
        $targetVersion = Get-TargetVersion $target
        switch ($target) {
            'backend' {
                Invoke-Step 'Сборка JAR' {
                    $tasks = @($javaServices | ForEach-Object { ":${_}:bootJar" })
                    Invoke-Tool $backend './gradlew.bat' (@('--no-daemon') + $tasks)
                }
                if ($Stand -eq 'dev') {
                    Invoke-Step 'Сборка образов Docker Compose' {
                        Invoke-Tool $compose 'docker' (@('compose', '--progress', 'plain', 'build') + $devServices)
                    }
                    Invoke-Step -Delivers 'Обновление backend в Docker Compose' {
                        Invoke-Tool $compose 'docker' (@('compose', 'up', '-d', '--no-deps', '--no-build', '--wait', '--wait-timeout', '300') + $devServices)
                    }
                } else {
                    Invoke-Step 'Сборка образа определения локаций' {
                        Invoke-Tool $backend 'docker' @('build', '--platform', 'linux/amd64', '--progress', 'plain',
                            '-f', 'CV-python-module/Dockerfile-location-preview', '-t', 'smartcloud/app-py-location-preview:live', 'CV-python-module')
                    }
                    Invoke-Step 'Импорт образа определения локаций в k3s' {
                        Invoke-Tool $backend $bash @('deploy/k8s-lite/ship.sh', '--import-only', 'smartcloud/app-py-location-preview:live')
                    }
                    Invoke-Step -Delivers 'Доставка JAR и проверка rollout в k3s' {
                        Invoke-Tool $backend $bash (@('deploy/k8s-lite/ship-jars.sh') + $apiServices + '=app-py-location-preview')
                    }
                }
            }
            'web' {
                if ($Stand -eq 'dev') {
                    Invoke-Step 'Сборка web-образа Docker Compose' {
                        Invoke-Tool $compose 'docker' @('compose', '--progress', 'plain', 'build', 'app-cloud-frontend')
                    }
                    Invoke-Step -Delivers 'Обновление web в Docker Compose' {
                        Invoke-Tool $compose 'docker' @('compose', 'up', '-d', '--no-deps', '--no-build', '--wait', '--wait-timeout', '300', 'app-cloud-frontend')
                    }
                } else {
                    Invoke-Step 'Сборка HTTPS-образа web' {
                        Invoke-Tool $web 'docker' @('build', '--platform', 'linux/amd64', '--progress', 'plain', '--target', 'https', '-t', 'smartcloud/app-cloud-frontend:live', '.')
                    }
                    Invoke-Step -Delivers 'Доставка web-образа и проверка rollout в k3s' {
                        Invoke-Tool $web $bash @('scripts/ship-prod.sh')
                    }
                }
            }
            'android' {
                $variant = if ($Stand -eq 'dev') { 'DevDebug' } else { 'ProdRelease' }
                $task = if ($Stand -eq 'dev') { ':app:publishDev' } else { ':app:publishProd' }
                $assemble = ":app:assemble$variant"
                $version = @("-PciVersionCode=$androidVersionCode", "-PciVersionName=$androidVersionName")
                Invoke-Step "Сборка APK · $variant" {
                    Invoke-Tool $android './gradlew.bat' (@('--console=plain', $assemble) + $version)
                }
                Invoke-Step -Delivers 'Публикация APK в канал обновлений' {
                    Invoke-Tool $android './gradlew.bat' (@('--console=plain', $task, '-x', $assemble) + $version)
                }
            }
            'desktop' {
                Invoke-Step -Delivers 'Сборка Velopack и публикация установщика и обновления' {
                    Invoke-Tool $desktop $bash @('scripts/publish-release.sh', $Stand, $desktopVersion)
                }
            }
        }
        if (!$Plan) {
            $versions = Read-PublishedVersions
            $versions[$target] = $targetVersion
            $versions | ConvertTo-Json | Set-Content -LiteralPath $versionsPath -Encoding utf8
            $updatedTargets += $target
        }
    }
    if (!$Plan) { Write-Log ("`n✅ Готово · {0:hh\:mm\:ss\.fff}" -f $total.Elapsed) }
} catch {
    Write-Log ("`n❌ $Stand · $Component · {0:hh\:mm\:ss\.fff} · {1}" -f $total.Elapsed, $_.Exception.Message)
    exit 1
} finally {
    foreach ($name in $previousEnvironment.Keys) {
        [Environment]::SetEnvironmentVariable($name, $previousEnvironment[$name], 'Process')
    }
    if ($null -ne $logWriter) { Write-Host "📝 Лог · $log" }
    try {
        if ($lockAcquired) { Write-Summary }
    } finally {
        if ($lockAcquired) { $mutex.ReleaseMutex() }
        if ($null -ne $mutex) { $mutex.Dispose() }
        if ($null -ne $logWriter) { $logWriter.Dispose() }
    }
}
