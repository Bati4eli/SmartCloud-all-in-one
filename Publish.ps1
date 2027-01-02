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
$devServices = $javaServices + @('app-billing', 'app-mail', 'app-py-location-preview', 'app-py-face-detector', 'app-py-image-embedder')
$now = [DateTimeOffset]::UtcNow
$androidVersionCode = 1000000 + $now.ToUnixTimeSeconds() - 1735689600
# Единая версия запуска по местному времени компьютера: её показывают все приложения.
$local = $now.ToLocalTime()
$buildVersion = $local.ToString('yyyy.MM.dd-HHmmss')
# Velopack сравнивает номера релизов, поэтому внутренний номер desktop числовой, но из того же момента и местного времени:
# 2026.12.15-170544 → 2026.1215.1170544. Desktop и «Скачать клиенты» показывают его обратно как $buildVersion.
$desktopVersion = '{0}.{1}.{2}' -f $local.Year, ($local.Month * 100 + $local.Day), (1000000 + [int]$local.ToString('HHmmss'))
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

# Запускает сборку в фоне, пока идут другие шаги. Команды выполняются по очереди, вывод печатает Receive-Build.
function Start-Build {
    param([string]$Name, [hashtable[]]$Commands)

    if ($Plan) { return }
    Write-Log "  ⏩ $Name · сборка в фоне"
    $state = [hashtable]::Synchronized(@{ Done = 0; Error = $null; Elapsed = [TimeSpan]::Zero })
    $job = Start-ThreadJob -Name $Name -ScriptBlock {
        $state = $using:state
        $timer = [Diagnostics.Stopwatch]::StartNew()
        try {
            foreach ($command in $using:Commands) {
                Set-Location -LiteralPath $command.Directory
                $arguments = $command.Arguments
                & $command.Executable @arguments 2>&1 | ForEach-Object { "$_" }
                if ($LASTEXITCODE -ne 0) { throw "$($command.Executable) завершился с кодом $LASTEXITCODE" }
                $state.Done++
            }
        } catch {
            $state.Error = $_.Exception.Message
        } finally {
            $state.Elapsed = $timer.Elapsed
        }
    }
    $script:builds[$Name] = @{ Job = $job; State = $state }
}

# Ждёт, пока фоновая сборка выполнит первые команды (или закончится с ошибкой — её покажет Receive-Build).
function Wait-BuildCommand {
    param([string]$Name, [int]$Count)

    $build = $builds[$Name]
    while ($build -and $build.State.Done -lt $Count -and $build.Job.State -in 'NotStarted', 'Running') {
        Start-Sleep -Milliseconds 200
    }
}

# Печатает вывод фоновой сборки, дожидается её конца и останавливает публикацию при ошибке.
function Receive-Build {
    param([string]$Name)

    $build = $builds[$Name]
    Receive-Job -Job $build.Job -Wait | ForEach-Object { Write-Log "    $_" }
    if ($build.State.Error) { throw $build.State.Error }
    if ($build.Job.State -ne 'Completed') { throw "Сборка $Name прервана" }
    Write-Log ('    собрано в фоне за {0:hh\:mm\:ss\.fff}' -f $build.State.Elapsed)
}

# Останавливает незаконченные фоновые сборки вместе с их процессами: сама Stop-Job ждала бы конца команды.
function Stop-Builds {
    if ($builds.Values.Where({ $_.Job.State -in 'NotStarted', 'Running' })) {
        # Только процессы этого запуска: у оболочки пользователя могут быть и другие дочерние.
        Get-Process | Where-Object { $_.Parent.Id -eq $PID -and $_.ProcessName -ne 'conhost' -and $_.StartTime -ge $now.LocalDateTime } |
            ForEach-Object { try { $_.Kill($true) } catch { Write-Log "    не удалось остановить фоновый процесс: $($_.Exception.Message)" } }
    }
    foreach ($build in $builds.Values) { Remove-Job -Job $build.Job -Force }
}

# Доставка на prod и публикация desktop без Git Bash.
. (Join-Path $PSScriptRoot 'PublishShip.ps1')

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
            $version = $buildVersion
            '⚠️ сбой при публикации, проверь стенд: могло обновиться частично'
        } else {
            '⏸️ осталась предыдущая сборка'
        }
        Write-Log ("* {0,-7}`t-`t{1,-17}`t-`t{2}" -f $name, $version, $state)
    }
    if ($macState) { Write-Log "* macOS: $macState" }
}

$keyName = "SMARTCLOUD_RELEASE_KEY_$($Stand.ToUpperInvariant())"
$publishSettingsPath = Join-Path $PSScriptRoot 'PUBLISH.env'
$publishVariables = @(
    'DEPLOY_HOST', 'DEPLOY_USER', 'SMARTCLOUD_KEYSTORE_FILE', 'SMARTCLOUD_KEYSTORE_PASSWORD',
    'SMARTCLOUD_KEY_ALIAS', 'SMARTCLOUD_KEY_PASSWORD', 'VPK'
)
$previousEnvironment = @{}
$logWriter = $null
$mutex = $null
$lockAcquired = $false
$updatedTargets = @()
$deliveringTarget = $null
$builds = @{}
$macState = $null
$desktopRelease = $null
$githubToken = $null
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
        # Токен не попадает в окружение: дочерним программам он не нужен.
        $script:githubToken = $settings['SMARTCLOUD_GITHUB_TOKEN']
        if ($publishesClients -and !$env:SMARTCLOUD_RELEASE_KEY) {
            throw "Укажи $keyName в PUBLISH.env"
        }
        if ($shipsToProd -and !$env:DEPLOY_HOST) {
            throw 'Укажи DEPLOY_HOST в PUBLISH.env для доставки на VPS по SSH'
        }
        # Desktop собирает в Docker библиотеку P2P для Linux, но только в первый раз.
        if ('web' -in $components -or 'backend' -in $components -or ('desktop' -in $components -and !(Test-LinuxNative))) {
            Get-Command docker -ErrorAction Stop | Out-Null
            # Без движка Docker сборка упала бы только после сборки JAR.
            & docker version --format '{{.Server.Version}}' 2>&1 | Out-Null
            if ($LASTEXITCODE -ne 0) { throw 'Docker не отвечает: запусти Docker Desktop и повтори' }
        }
        # Доставка на prod идёт через OpenSSH Windows (ssh, scp); Git Bash не нужен.
        if ($shipsToProd) {
            Get-Command ssh, scp -ErrorAction Stop | Out-Null
        }
        if ('desktop' -in $components) {
            Get-Command dotnet, curl.exe -ErrorAction Stop | Out-Null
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

    # Web, Android и desktop собираются одновременно с backend; доставка остаётся по очереди.
    if ('web' -in $components) {
        Start-Build 'web' $(if ($Stand -eq 'dev') {
            @{ Directory = $compose; Executable = 'docker'; Arguments = @('compose', '--progress', 'plain', 'build', 'app-cloud-frontend') }
        } else {
            # Без provenance digest зависит только от содержимого: прежний образ не отправляется на сервер повторно.
            @{ Directory = $web; Executable = 'docker'; Arguments = @('build', '--platform', 'linux/amd64', '--provenance=false',
                '--progress', 'plain', '--target', 'https', '-t', 'smartcloud/app-cloud-frontend:live', '.') }
        })
    }
    if ('android' -in $components) {
        $variant = if ($Stand -eq 'dev') { 'DevDebug' } else { 'ProdRelease' }
        $assemble = ":app:assemble$variant"
        $androidVersion = @("-PciVersionCode=$androidVersionCode", "-PciVersionName=$buildVersion")
        Start-Build 'android' @{ Directory = $android; Executable = './gradlew.bat'; Arguments = @('--console=plain', $assemble) + $androidVersion }
    }
    # Desktop начинает с загрузки прошлой версии со стенда. Dev-стенд может быть выключен, пока его не поднимут backend и web.
    $desktopWaitsForStand = $Stand -eq 'dev' -and $Component -eq 'all'
    if ('desktop' -in $components -and !$Plan) {
        $desktopRelease = New-DesktopRelease $Stand $desktopVersion
        if (!$desktopWaitsForStand) { Start-Build 'desktop' $desktopRelease.Commands }
    }

    foreach ($target in $components) {
        Write-Log "`n  📦 $target · $Stand"
        switch ($target) {
            'backend' {
                Invoke-Step 'Сборка JAR' {
                    $tasks = @($javaServices | ForEach-Object { ":${_}:bootJar" })
                    Invoke-Tool $backend './gradlew.bat' (@('--parallel', '--configuration-cache') + $tasks)
                }
                # Рестарт backend оборвал бы загрузку прошлой версии desktop.
                Wait-BuildCommand 'desktop' 2
                if ($Stand -eq 'dev') {
                    Invoke-Step 'Сборка образов Docker Compose' {
                        Invoke-Tool $compose 'docker' (@('compose', '--progress', 'plain', 'build') + $devServices)
                    }
                    Invoke-Step -Delivers 'Обновление backend в Docker Compose' {
                        Invoke-Tool $compose 'docker' (@('compose', 'up', '-d', '--no-deps', '--no-build', '--wait', '--wait-timeout', '300') + $devServices)
                    }
                } else {
                    Invoke-Step 'Сборка образа определения локаций' {
                        Invoke-Tool $backend 'docker' @('build', '--platform', 'linux/amd64', '--provenance=false', '--progress', 'plain',
                            '-f', 'CV-python-module/Dockerfile-location-preview', '-t', 'smartcloud/app-py-location-preview:live', 'CV-python-module')
                    }
                    Invoke-Step 'Сборка образа платежей' {
                        Invoke-Tool $backend 'docker' @('build', '--platform', 'linux/amd64', '--provenance=false', '--progress', 'plain',
                            '-t', 'smartcloud/app-billing:live', 'app-billing')
                    }
                    Invoke-Step 'Сборка образа писем' {
                        Invoke-Tool $backend 'docker' @('build', '--platform', 'linux/amd64', '--provenance=false', '--progress', 'plain',
                            '-t', 'smartcloud/app-mail:live', 'app-mail')
                    }
                    Invoke-Step 'Импорт образов определения локаций, платежей и писем в k3s' {
                        Import-K3sImage 'smartcloud/app-py-location-preview:live'
                        Import-K3sImage 'smartcloud/app-billing:live'
                        Import-K3sImage 'smartcloud/app-mail:live'
                    }
                    Invoke-Step -Delivers 'Доставка JAR и проверка rollout в k3s' {
                        Publish-Jars ($apiServices + '=app-py-location-preview' + '=app-billing' + '=app-mail')
                    }
                }
            }
            'web' {
                if ($Stand -eq 'dev') {
                    Invoke-Step 'Сборка web-образа Docker Compose' {
                        Receive-Build 'web'
                    }
                    Invoke-Step -Delivers 'Обновление web в Docker Compose' {
                        Invoke-Tool $compose 'docker' @('compose', 'up', '-d', '--no-deps', '--no-build', '--wait', '--wait-timeout', '300', 'app-cloud-frontend')
                    }
                } else {
                    Invoke-Step 'Сборка HTTPS-образа web' {
                        Receive-Build 'web'
                    }
                    Invoke-Step -Delivers 'Доставка web-образа и проверка rollout в k3s' {
                        Publish-WebImage
                    }
                }
            }
            'android' {
                if ($desktopWaitsForStand -and !$Plan) { Start-Build 'desktop' $desktopRelease.Commands }
                $task = if ($Stand -eq 'dev') { ':app:publishDev' } else { ':app:publishProd' }
                Invoke-Step "Сборка APK · $variant" {
                    Receive-Build 'android'
                }
                Invoke-Step -Delivers 'Публикация APK в канал обновлений' {
                    Invoke-Tool $android './gradlew.bat' (@('--console=plain', $task, '-x', $assemble) + $androidVersion)
                }
            }
            'desktop' {
                Invoke-Step 'Сборка Velopack · Windows и Linux' {
                    Receive-Build 'desktop'
                }
                Invoke-Step -Delivers 'Публикация установщика и обновления · Windows' {
                    Publish-DesktopRelease $desktopRelease
                }
                Invoke-Step -Delivers 'Публикация AppImage и обновления · Linux' {
                    Publish-DesktopRelease $desktopRelease 'linux'
                }
                Invoke-Step 'Запуск сборки и публикации macOS на GitHub' {
                    # Windows и Linux уже на стенде: из-за macOS публикацию сбоем не считаем, но причину показываем в итоге.
                    $obstacle = Get-MacReleaseObstacle $Stand $githubToken
                    if (!$obstacle) {
                        try { Start-MacRelease $desktopVersion $githubToken } catch { $obstacle = $_.Exception.Message }
                    }
                    $script:macState = if ($obstacle) { "⚠️ не запущена: $obstacle" } else { '⏩ собирается на GitHub, опубликуется там же' }
                    Write-Log "    $macState"
                }
            }
        }
        if (!$Plan) {
            $versions = Read-PublishedVersions
            $versions[$target] = $buildVersion
            $versions | ConvertTo-Json | Set-Content -LiteralPath $versionsPath -Encoding utf8
            $updatedTargets += $target
        }
    }
    if (!$Plan) { Write-Log ("`n✅ Готово · {0:hh\:mm\:ss\.fff}" -f $total.Elapsed) }
} catch {
    Write-Log ("`n❌ $Stand · $Component · {0:hh\:mm\:ss\.fff} · {1}" -f $total.Elapsed, $_.Exception.Message)
    exit 1
} finally {
    # При ошибке или Ctrl+C останавливает незаконченные фоновые сборки.
    Stop-Builds
    if ($desktopRelease) { Remove-Item -LiteralPath $desktopRelease.Out -Recurse -Force -ErrorAction SilentlyContinue }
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
