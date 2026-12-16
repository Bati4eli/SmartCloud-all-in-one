# Доставка на prod (k3s по SSH) и публикация desktop без Git Bash: ssh/scp из OpenSSH Windows, gzip — .NET, curl.exe.
# Подключается из Publish.ps1 (dot-source) и использует его Invoke-Tool и Write-Log.
# Те же шаги для CI на Linux остаются в bash: deploy/k8s-lite/ship*.sh, scripts/ship-prod.sh, scripts/publish-release.sh.

# Опции ssh/scp: без интерактивных вопросов и без пробросов портов из ~/.ssh/config (туннель kubectl доставке не нужен).
$SshOptions = @('-o', 'BatchMode=yes', '-o', 'ClearAllForwardings=yes')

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
    Invoke-Tool $PSScriptRoot 'ssh' ($SshOptions + @((Get-DeployTarget), $command))
}

# Выполняет команду на сервере и возвращает её вывод (одну строку).
function Get-RemoteOutput {
    param([string]$Command)

    $output = & ssh @SshOptions (Get-DeployTarget) $Command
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
            & ssh @SshOptions (Get-DeployTarget) "rm -f -- $remote" | Out-Null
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
    Invoke-Tool $PSScriptRoot 'ssh' ($SshOptions + @((Get-DeployTarget), "mkdir -p $RemoteDir/jars && rm -rf $RemoteDir/k8s-lite"))
    Invoke-Tool $PSScriptRoot 'scp' ($SshOptions + @('-q', '-r', $manifests, "$(Get-DeployTarget):$RemoteDir/k8s-lite"))
}

# Импорт образов в containerd k3s без registry (аналог ship.sh --import-only).
function Import-K3sImages {
    param([string[]]$Images)

    $remote = Send-ImageArchive $Images
    Invoke-Remote @'
set -euo pipefail
trap 'rm -f -- "$1"' EXIT
gunzip -c "$1" | k3s ctr -n k8s.io images import -
'@ @($remote)
}

# Доставка jar Java-сервисов, apply манифестов и рестарт (аналог ship-jars.sh).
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
        # Загрузка во временный файл и mv: под не увидит наполовину записанный jar.
        $temporary = Get-RemoteOutput "mktemp $remoteDir/jars/.upload-XXXXXXXX"
        try {
            Invoke-Tool $PSScriptRoot 'scp' ($SshOptions + @('-q', $jar, "$(Get-DeployTarget):$temporary"))
        } catch {
            & ssh @SshOptions (Get-DeployTarget) "rm -f -- $temporary" | Out-Null
            throw
        }
        Invoke-Tool $PSScriptRoot 'ssh' ($SshOptions + @((Get-DeployTarget), "chmod 644 $temporary && mv -f $temporary $remoteDir/jars/$app.jar"))
    }
    Invoke-Remote @'
set -euo pipefail
k3s kubectl apply -k /opt/smartcloud/k8s-lite
k3s kubectl -n smartcloud rollout restart "$@"
for d in "$@"; do k3s kubectl -n smartcloud rollout status "$d" --timeout=10m; done
# Остатки прошлой схемы доставки и неиспользуемые образы.
rm -f /opt/smartcloud/images-*.tar.gz
k3s crictl rmi --prune >/dev/null 2>&1 || true
'@ $deployments
}

# Доставка HTTPS-образа web и ожидание новой версии (аналог scripts/ship-prod.sh).
function Publish-WebImage {
    $remote = Send-ImageArchive @('smartcloud/app-cloud-frontend:live')
    Invoke-Remote @'
set -euo pipefail
trap 'rm -f -- "$1"' EXIT
gunzip -c "$1" | k3s ctr -n k8s.io images import -
k3s kubectl -n smartcloud rollout restart deployment/app-cloud-frontend
k3s kubectl -n smartcloud rollout status deployment/app-cloud-frontend --timeout=5m
'@ @($remote)
}

# Сборка установщика desktop (Velopack) и публикация на сервер стенда по ключу релиза (аналог scripts/publish-release.sh).
function Publish-DesktopRelease {
    param([string]$Stand, [string]$Version)

    if (!$env:SMARTCLOUD_RELEASE_KEY) { throw 'SMARTCLOUD_RELEASE_KEY is required' }
    if ($Version -notmatch '^\d+\.\d+\.\d+$') { throw "version must be SemVer like 2026.1205.7, got: $Version" }
    # Отдельный id у dev: dev- и prod-сборки ставятся рядом, как flavor-ы Android.
    $hostName, $packId, $title = if ($Stand -eq 'prod') { 'smart-cloud-bati4eli.ru', 'SmartCloud', 'SmartCloud' } else { 'bati4eli.ru', 'SmartCloudDev', 'SmartCloud Dev' }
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
    try {
        $feed = "https://$hostName/rest/files/app-update/desktop/feed"
        # Обычная (не single-file) публикация со средой .NET: Velopack обновляет её дельтами по файлам.
        Invoke-Tool $desktop 'dotnet' @('publish', 'src/SmartCloud.Desktop/SmartCloud.Desktop.csproj', '-c', 'Release', '-r', 'win-x64',
            '--self-contained', "-p:SmartCloudStand=$Stand", "-p:Version=$Version", "-p:AssemblyVersion=$binaryVersion",
            "-p:FileVersion=$binaryVersion", '-p:DebugType=none', '-o', "$out/app")
        # Прошлая версия из ленты — база для дельта-пакета.
        Invoke-Tool $desktop $vpk @('download', 'http', '--url', $feed, '-o', "$out/releases", '--allowEmptyChannel')
        Invoke-Tool $desktop $vpk @('pack', '-u', $packId, '-v', $Version, '-p', "$out/app", '-e', 'SmartCloud.exe', '-o', "$out/releases",
            '--packTitle', $title, '--packAuthors', 'SmartCloud', '-i', (Join-Path $desktop 'src/SmartCloud.Desktop/Assets/smartcloud.ico'),
            '--msi', '--instLocation', 'Either', '--instWelcome', (Join-Path $desktop 'scripts/installer-welcome.txt'))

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
        # Сначала пакеты новой версии, индекс последним: клиент не увидит версию, пакетов которой ещё нет.
        Get-ChildItem -LiteralPath "$out/releases" -Filter "*-$Version-*.nupkg" | ForEach-Object {
            & $publish 'desktop-feed' $_.FullName "&file=$($_.Name)"
        }
        & $publish 'desktop-feed' "$out/releases/releases.win.json" '&file=releases.win.json'
        # MSI — установка для всех пользователей; сайт отдаёт его под одним именем на обоих стендах.
        & $publish 'desktop-feed' "$out/releases/$packId-win.msi" '&file=SmartCloud-win.msi'
        & $publish 'desktop' "$out/releases/$packId-win-Setup.exe" ''
        Write-Log "    published SmartCloud Desktop $displayVersion ($Version, $Stand) to $hostName"
    } finally {
        Remove-Item -LiteralPath $out -Recurse -Force -ErrorAction SilentlyContinue
    }
}
