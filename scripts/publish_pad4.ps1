<#
同步当前版本的安装包到 pad4 发布目录。

用法（仓库根目录下）：
    powershell -ExecutionPolicy Bypass -File scripts\publish_pad4.ps1

可选参数：
    -SshHost pad4                  ssh 配置里的主机别名
    -RemoteRoot /srv/guoapp-release 远端发布根目录

说明：pad4 的 sshd 没开 sftp 子系统，必须用 scp -O（旧协议）。
上传后服务不用重启，它每次请求都会重新扫描目录。
#>
param(
    [string]$SshHost = 'pad4',
    [string]$RemoteRoot = '/srv/guoapp-release'
)

$ErrorActionPreference = 'Stop'

$repo = Split-Path -Parent $PSScriptRoot
$version = (Select-String -Path (Join-Path $repo 'pubspec.yaml') -Pattern '^version:\s*(\S+)').Matches[0].Groups[1].Value
$base = "guoapp-$version"

$jobs = @(
    @{ Src = Join-Path $repo "dist\windows\$base-windows-x64-setup.exe"; Dst = "$RemoteRoot/windows/" },
    @{ Src = Join-Path $repo "dist\windows\$base-windows-x64.zip";       Dst = "$RemoteRoot/windows/" },
    @{ Src = Join-Path $repo "dist\android\$base-arm64-v8a.apk";        Dst = "$RemoteRoot/android/" }
)

Write-Host "版本：$version"

# 上传前先清掉远端旧包，只保留本次版本，避免发布目录越堆越大
Write-Host "清理远端旧包（保留 $base-*）："
$cleanup = "find $RemoteRoot/windows $RemoteRoot/android -maxdepth 1 -type f -name 'guoapp-*' ! -name '$base-*' -delete"
& ssh.exe $SshHost $cleanup
if ($LASTEXITCODE -ne 0) { throw '清理远端旧包失败' }

foreach ($job in $jobs) {
    if (-not (Test-Path -LiteralPath $job.Src)) {
        Write-Host "跳过（不存在）：$($job.Src)"
        continue
    }
    Write-Host "上传 $([IO.Path]::GetFileName($job.Src)) → ${SshHost}:$($job.Dst)"
    & scp.exe -O $job.Src "${SshHost}:$($job.Dst)"
    if ($LASTEXITCODE -ne 0) { throw "上传失败：$($job.Src)" }
}

Write-Host '远端当前版本：'
foreach ($platform in 'windows', 'android') {
    $payload = 'curl -s -m 5 "http://127.0.0.1:8088/v1/latest?platform={0}"' -f $platform
    & ssh.exe $SshHost $payload
}
