# Доставка на prod (k3s по SSH) и публикация desktop без Git Bash: ssh/scp из OpenSSH Windows, gzip — .NET, curl.exe.
# Подключается из Publish.ps1 (dot-source) и использует его Invoke-Tool и Write-Log.
# Те же шаги для CI на Linux остаются в bash: deploy/k8s-lite/ship*.sh, scripts/ship-prod.sh, scripts/publish-release.sh.

# Опции ssh/scp: без интерактивных вопросов и без пробросов портов из ~/.ssh/config (туннель kubectl доставке не нужен).
# Обрыв сети завершает команду примерно через минуту, а не подвешивает доставку.
$SshOptions = @('-o', 'BatchMode=yes', '-o', 'ClearAllForwardings=yes',
    '-o', 'ConnectTimeout=20', '-o', 'ServerAliveInterval=15', '-o', 'ServerAliveCountMax=4')

# Все вызовы ssh идут с -n: без него ssh.exe читает консоль и может не завершиться после выполненной команды.
# Для scp этот ключ не подходит: он передаёт файлы через stdin своего ssh.

# Адрес сервера k3s из PUBLISH.env.
function Get-DeployTarget {
    if (!$env:DEPLOY_HOST) { throw 'DEPLOY_HOST is required' }
    $user = if ($env:DEPLOY_USER) { $env:DEPLOY_USER } else { 'root' }
    return "$user@$($env:DEPLOY_HOST)"
}

# Выполняет bash-скрипт на сервере: текст уходит в base64 одной строкой, поэтому переводы строк Windows его не портят.
function Invoke-Remote {
    param([string]$Script, [string[]]$Arguments = @())

    $text = ($Script -replace "`r`n", "`n").Trim() + "`n"
    $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($text))
    $command = "echo $encoded | base64 -d | bash -s -- $($Arguments -join ' ')"
    Invoke-Tool $PSScriptRoot 'ssh' (@('-n') + $SshOptions + @((Get-DeployTarget), $command))
}

# Выполняет команду на сервере и возвращает её вывод (одну строку).
function Get-RemoteOutput {
    param([string]$Command)

    $output = & ssh -n @SshOptions (Get-DeployTarget) $Command
    if ($LASTEXITCODE -ne 0) { throw "ssh завершился с кодом $LASTEXITCODE" }
    return ($output | Select-Object -Last 1).Trim()
}

# Сохраняет docker-образы в один tar.gz (общие слои — один раз), отправляет на сервер и возвращает путь там.
function Send-ImageArchive {
    param([string[]]$Images, [string]$RemoteDir = '/opt/smartcloud')

    $tar = Join-Path ([IO.Path]::GetTempPath()) ("smartcloud-images-{0}.tar" -f [guid]::NewGuid().ToString('N'))
    $archive = "$tar.gz"
    try {
        Write-Log "    ship: save $($Images -join ' ')"
        Invoke-Tool $PSScriptRoot 'docker' (@('save', '-o', $tar) + $Images)
        # gzip -1: быстрее, чем передача несжатого архива.
        $source = [IO.File]::OpenRead($tar)
        try {
            $target = [IO.File]::Create($archive)
            try {
                $zip = [IO.Compression.GZipStream]::new($target, [IO.Compression.CompressionLevel]::Fastest)
                try { $source.CopyTo($zip, 1MB) } finally { $zip.Dispose() }
            } finally { $target.Dispose() }
        } finally { $source.Dispose() }
        Write-Log ('    ship: archive {0:N0} MB' -f ((Get-Item -LiteralPath $archive).Length / 1MB))
        $remote = Get-RemoteOutput "mkdir -p $RemoteDir && mktemp $RemoteDir/images-XXXXXXXX.tar.gz"
        try {
            Invoke-Tool $PSScriptRoot 'scp' ($SshOptions + @('-q', $archive, "$(Get-DeployTarget):$remote"))
        } catch {
            & ssh -n @SshOptions (Get-DeployTarget) "rm -f -- $remote" | Out-Null
            throw
        }
        return $remote
    } finally {
        Remove-Item -LiteralPath $tar, $archive -Force -ErrorAction SilentlyContinue
    }
}

# Кладёт манифесты k8s-lite на сервер вместо прежних.
function Send-Manifests {
    param([string]$RemoteDir = '/opt/smartcloud')

    $manifests = Join-Path $backend 'deploy/k8s-lite'
    Invoke-Tool $PSScriptRoot 'ssh' (@('-n') + $SshOptions + @((Get-DeployTarget), "mkdir -p $RemoteDir/jars && rm -rf $RemoteDir/k8s-lite"))
    Invoke-Tool $PSScriptRoot 'scp' ($SshOptions + @('-q', '-r', $manifests, "$(Get-DeployTarget):$RemoteDir/k8s-lite"))
}

# Проверяет по digest, что в containerd k3s уже лежит ровно этот образ.
function Test-K3sImage {
    param([string]$Image)

    $local = & docker image inspect --format '{{.Id}}' $Image
    if ($LASTEXITCODE -ne 0) { throw "Образ $Image не найден" }
    $remote = Get-RemoteOutput ('echo digest=$(k3s ctr -n k8s.io images ls name==docker.io/{0} | awk ''NR>1{{print $3}}'')' -f $Image)
    return $remote -eq "digest=$local"
}

# Импорт образа в containerd k3s без registry (аналог ship.sh --import-only). Прежний образ повторно не отправляется.
function Import-K3sImage {
    param([string]$Image)

    if (Test-K3sImage $Image) {
        Write-Log "    ship: $Image не изменился, отправка не нужна"
        return
    }
    $remote = Send-ImageArchive @($Image)
    Invoke-Remote @'
set -euo pipefail
trap 'rm -f -- "$1"' EXIT
gunzip -c "$1" | k3s ctr -n k8s.io images import -
'@ @($remote)
}

# Доставка jar Java-сервисов, apply манифестов и рестарт (аналог ship-jars.sh).
# Прежний jar не отправляется, а его сервис не перезапускается, если под запущен позже jar и секрета.
# Элемент "=deployment" только перезапускает сервис, чей образ уже импортирован.
function Publish-Jars {
    param([string[]]$Apps)

    $remoteDir = '/opt/smartcloud'
    Send-Manifests $remoteDir
    $deployments = @()
    foreach ($app in $Apps) {
        if ($app.StartsWith('=')) {
            $deployments += "deployment/$($app.Substring(1))"
            continue
        }
        $deployments += "deployment/$app"
        Write-Log "    ship: $app"
        $jar = Join-Path $backend "$app/build/libs/$app.jar"
        $hash = (Get-FileHash -LiteralPath $jar -Algorithm SHA256).Hash.ToLowerInvariant()
        if ((Get-RemoteOutput "echo sha=`$(sha256sum < $remoteDir/jars/$app.jar)") -like "sha=$hash*") {
            Write-Log '    ship: jar не изменился, отправка не нужна'
            continue
        }
        # Загрузка во временный файл и mv: под не увидит наполовину записанный jar.
        $temporary = Get-RemoteOutput "mktemp $remoteDir/jars/.upload-XXXXXXXX"
        try {
            Invoke-Tool $PSScriptRoot 'scp' ($SshOptions + @('-q', $jar, "$(Get-DeployTarget):$temporary"))
        } catch {
            & ssh -n @SshOptions (Get-DeployTarget) "rm -f -- $temporary" | Out-Null
            throw
        }
        Invoke-Tool $PSScriptRoot 'ssh' (@('-n') + $SshOptions + @((Get-DeployTarget), "chmod 644 $temporary && mv -f $temporary $remoteDir/jars/$app.jar"))
    }
    Invoke-Remote @'
set -euo pipefail
bash /opt/smartcloud/k8s-lite/check-host.sh
bash /opt/smartcloud/k8s-lite/ensure-secrets.sh
k3s kubectl apply -k /opt/smartcloud/k8s-lite
secret_times=$(k3s kubectl -n smartcloud get secret smartcloud-secrets --show-managed-fields \
  -o jsonpath='{.metadata.creationTimestamp} {.metadata.managedFields[*].time}')
# Успех, если сервис работает и его под запущен позже последнего изменения jar и секрета.
is_current() {
  local app="${1#deployment/}" jar started time
  jar="/opt/smartcloud/jars/$app.jar"
  [ -f "$jar" ] || return 1
  [ "$(k3s kubectl -n smartcloud get "$1" -o jsonpath='{.status.readyReplicas}')" = 1 ] || return 1
  started=$(k3s kubectl -n smartcloud get pods -l "app=$app" -o jsonpath='{.items[*].status.startTime}')
  # Ровно один под: во время замены сервис считается устаревшим.
  [ "$(echo "$started" | wc -w)" = 1 ] || return 1
  started=$(date -d "$started" +%s) || return 1
  [ "$started" -gt "$(stat -c %Y "$jar")" ] || return 1
  for time in $secret_times; do
    [ "$started" -gt "$(date -d "$time" +%s)" ] || return 1
  done
}
for d in "$@"; do
  if is_current "$d"; then echo "$d: без изменений, рестарт не нужен"; else k3s kubectl -n smartcloud rollout restart "$d"; fi
done
for d in "$@"; do k3s kubectl -n smartcloud rollout status "$d" --timeout=10m; done
# Остатки прошлой схемы доставки и неиспользуемые образы.
rm -f /opt/smartcloud/images-*.tar.gz
k3s crictl rmi --prune >/dev/null 2>&1 || true
'@ $deployments
}

# Доставка HTTPS-образа web и ожидание новой версии (аналог scripts/ship-prod.sh).
function Publish-WebImage {
    Import-K3sImage 'smartcloud/app-cloud-frontend:live'
    Invoke-Remote @'
set -euo pipefail
k3s kubectl -n smartcloud rollout restart deployment/app-cloud-frontend
k3s kubectl -n smartcloud rollout status deployment/app-cloud-frontend --timeout=5m
'@
}

# Готовит релиз desktop: временный каталог и команды сборки установщика Velopack (аналог scripts/publish-release.sh).
function New-DesktopRelease {
    param([string]$Stand, [string]$Version)

    if (!$env:SMARTCLOUD_RELEASE_KEY) { throw 'SMARTCLOUD_RELEASE_KEY is required' }
    if ($Version -notmatch '^\d+\.\d+\.\d+$') { throw "version must be SemVer like 2026.1205.7, got: $Version" }
    # Отдельный id у dev: dev- и prod-сборки ставятся рядом, как flavor-ы Android.
    $hostName, $packId, $title = if ($Stand -eq 'prod') { 'app-smart-cloud.ru', 'SmartCloud', 'SmartCloud' } else { 'bati4eli.ru', 'SmartCloudDev', 'SmartCloud Dev' }
    $vpk = if ($env:VPK) { $env:VPK } else { 'vpk' }
    if (!(Get-Command $vpk -ErrorAction SilentlyContinue)) { throw 'vpk not found: dotnet tool install -g vpk --version 1.2.161' }

    # Velopack хранит полный номер, а метаданные .NET ограничивают компонент 16 битами.
    $major, $minor, $build = $Version.Split('.') | ForEach-Object { [long]$_ }
    $binaryVersion = '{0}.{1}.{2}.{3}' -f $major, $minor, [math]::Floor($build / 65535), ($build % 65535)
    # Номер для экрана: 2026.1215.1170544 → 2026.12.15-170544.
    $displayVersion = $Version
    if ("$minor" -match '^\d{3,4}$' -and "$build" -match '^1\d{6}$') {
        $displayVersion = '{0}.{1:00}.{2:00}-{3}' -f $major, [math]::Floor($minor / 100), ($minor % 100), "$build".Substring(1)
    }
    $out = Join-Path ([IO.Path]::GetTempPath()) ("smartcloud-desktop-{0}" -f [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $out | Out-Null
    $feed = "https://$hostName/rest/files/app-update/desktop/feed"
    $versionProperties = @("-p:SmartCloudStand=$Stand", "-p:Version=$Version", "-p:AssemblyVersion=$binaryVersion",
        "-p:FileVersion=$binaryVersion", '-p:DebugType=none')
    # Библиотека P2P для Linux собирается один раз и лежит в native (не в git).
    $nativeCommands = if (Test-LinuxNative) { @() } else {
        New-Item -ItemType Directory -Force -Path (Join-Path $desktop 'native') | Out-Null
        @{ Directory = $desktop; Executable = 'docker'; Arguments = @('build', '--progress', 'plain', '-t', 'smartcloud-libdatachannel-build',
            '-f', 'scripts/libdatachannel.Dockerfile', 'scripts') }
        @{ Directory = $desktop; Executable = 'docker'; Arguments = @('run', '--rm', '-e', 'IN_BUILD_IMAGE=1', '-e', 'OWNER=0:0',
            '-v', "$(Join-Path $desktop 'scripts'):/work/scripts:ro", '-v', "$(Join-Path $desktop 'native'):/work/native",
            'smartcloud-libdatachannel-build', 'bash', '/work/scripts/build-libdatachannel.sh', 'linux-x64') }
    }
    $commands = @(
        # Прошлые версии из лент — база для дельта-пакетов. Две загрузки идут первыми: их ждёт рестарт backend.
        @{ Directory = $desktop; Executable = $vpk; Arguments = @('download', 'http', '--url', $feed, '-o', "$out/releases", '--allowEmptyChannel') }
        @{ Directory = $desktop; Executable = $vpk; Arguments = @('[linux]', 'download', 'http', '--url', $feed, '-o', "$out/releases-linux",
            '--allowEmptyChannel') }
        # Обычная (не single-file) публикация со средой .NET: Velopack обновляет её дельтами по файлам.
        @{ Directory = $desktop; Executable = 'dotnet'; Arguments = @('publish', 'src/SmartCloud.Desktop/SmartCloud.Desktop.csproj', '-c', 'Release',
            '-r', 'win-x64', '--self-contained', '-o', "$out/app") + $versionProperties }
        @{ Directory = $desktop; Executable = $vpk; Arguments = @('pack', '-u', $packId, '-v', $Version, '-p', "$out/app", '-e', 'SmartCloud.exe',
            '-o', "$out/releases", '--packTitle', $title, '--packAuthors', 'SmartCloud',
            '-i', (Join-Path $desktop 'src/SmartCloud.Desktop/Assets/smartcloud.ico'),
            '--msi', '--instLocation', 'Either', '--instWelcome', (Join-Path $desktop 'scripts/installer-welcome.txt')) }
        # Linux (AppImage) собирается здесь же; как в scripts/publish-release.sh. obj и bin отдельно от Windows-сборки.
        $nativeCommands
        @{ Directory = $desktop; Executable = 'dotnet'; Arguments = @('publish', 'src/SmartCloud.Desktop/SmartCloud.Desktop.csproj', '-c', 'Release',
            '-r', 'linux-x64', '--self-contained', '-p:SmartCloudDirectML=false', '--artifacts-path', "$out/artifacts",
            '-o', "$out/app-linux") + $versionProperties }
        @{ Directory = $desktop; Executable = $vpk; Arguments = @('[linux]', 'pack', '-u', $packId, '-v', $Version, '-p', "$out/app-linux", '-e', 'SmartCloud',
            '-o', "$out/releases-linux", '-r', 'linux-x64', '--packTitle', $title, '--packAuthors', 'SmartCloud',
            '-i', (Join-Path $desktop 'src/SmartCloud.Desktop/Assets/smartcloud-icon.png'), '--categories', 'Network;FileTransfer') }
    )
    return @{ Commands = $commands; Out = $out; HostName = $hostName; PackId = $packId; Stand = $Stand; Version = $Version; DisplayVersion = $displayVersion }
}

# Своя libdatachannel для Linux уже собрана.
function Test-LinuxNative { Test-Path -LiteralPath (Join-Path $desktop 'native/linux-x64/datachannel.so') -PathType Leaf }

# Почему сборку macOS нельзя запустить; пусто — можно. GitHub собирает то, что лежит в main, а не файлы этого компьютера.
function Get-MacReleaseObstacle {
    param([string]$Stand, [string]$Token)

    if ($Stand -ne 'prod') { return 'раннер GitHub публикует только на prod' }
    if (!$Token) { return 'нет SMARTCLOUD_GITHUB_TOKEN в PUBLISH.env' }
    if (& git -C $desktop status --porcelain) { return 'в SmartCloud-Desktop-Avalonia есть незакоммиченные изменения' }
    $head = & git -C $desktop rev-parse HEAD
    $remote = "$(& git -C $desktop ls-remote origin refs/heads/main)".Split("`t")[0]
    if ($LASTEXITCODE -ne 0 -or !$remote) { return 'не удалось прочитать main на GitHub' }
    if ($head -ne $remote) { return 'main на GitHub отличается от локальной версии: сделай push SmartCloud-Desktop-Avalonia' }
}

# Запускает на GitHub сборку и публикацию macOS с тем же номером версии: пакет для Mac собирается только на Mac.
function Start-MacRelease {
    param([string]$Version, [string]$Token)

    $origin = & git -C $desktop remote get-url origin
    if ($origin -notmatch 'github\.com[:/](?<repo>[^/]+/[^/]+?)(\.git)?$') { throw 'origin desktop-репозитория не на GitHub' }
    $repo = $Matches.repo
    $body = @{ ref = 'main'; inputs = @{ platforms = 'osx'; publish = 'true'; version = $Version } } | ConvertTo-Json
    Invoke-RestMethod -Method Post -Uri "https://api.github.com/repos/$repo/actions/workflows/desktop-unix-release.yml/dispatches" `
        -Headers @{ Authorization = "Bearer $Token"; Accept = 'application/vnd.github+json' } -ContentType 'application/json' -Body $body | Out-Null
    Write-Log "    результат: https://github.com/$repo/actions/workflows/desktop-unix-release.yml"
}

# Публикует собранный релиз desktop (Windows или Linux) на сервер стенда по ключу релиза.
function Publish-DesktopRelease {
    param([hashtable]$Release, [ValidateSet('win', 'linux')][string]$Platform = 'win')

    $out, $hostName, $packId = $Release.Out, $Release.HostName, $Release.PackId
    $Stand, $Version, $displayVersion = $Release.Stand, $Release.Version, $Release.DisplayVersion
    $publish = {
        param([string]$Kind, [string]$File, [string]$Query)
        $url = "https://$hostName/rest/files/app-update/publish?kind=$Kind&versionName=$displayVersion$Query"
        $status = & curl.exe -sS -o "$out/response.txt" -w '%{http_code}' -X POST -H "X-Release-Key: $($env:SMARTCLOUD_RELEASE_KEY)" `
            -H 'Content-Type: application/octet-stream' --data-binary "@$File" $url
        if ($status -ne '204') {
            $body = Get-Content -LiteralPath "$out/response.txt" -Raw -ErrorAction SilentlyContinue
            throw "publish $Kind $(Split-Path $File -Leaf) failed: HTTP $status $body"
        }
        Write-Log "    published $Kind $(Split-Path $File -Leaf)"
    }
    $releases = if ($Platform -eq 'linux') { "$out/releases-linux" } else { "$out/releases" }
    # Сначала пакеты новой версии, индекс последним: клиент не увидит версию, пакетов которой ещё нет.
    Get-ChildItem -LiteralPath $releases -Filter "*-$Version-*.nupkg" | ForEach-Object {
        & $publish 'desktop-feed' $_.FullName "&file=$($_.Name)"
    }
    & $publish 'desktop-feed' "$releases/releases.$Platform.json" "&file=releases.$Platform.json"
    if ($Platform -eq 'linux') {
        & $publish 'desktop-feed' "$releases/$packId.AppImage" '&file=SmartCloud-linux.AppImage'
        Write-Log "    published SmartCloud Desktop $displayVersion ($Version, $Stand, linux) to $hostName"
        return
    }
    # MSI — установка для всех пользователей; сайт отдаёт его под одним именем на обоих стендах.
    & $publish 'desktop-feed' "$out/releases/$packId-win.msi" '&file=SmartCloud-win.msi'
    & $publish 'desktop' "$out/releases/$packId-win-Setup.exe" ''
    Write-Log "    published SmartCloud Desktop $displayVersion ($Version, $Stand) to $hostName"
}
