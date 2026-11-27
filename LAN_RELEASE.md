# 局域网发布与自动更新

局域网里由平板 **pad4**（192.168.31.99）常驻一个 HTTP 发布服务，应用启动时向它检查版本，发现新版就在应用内下载并拉起安装程序。另有一层 nginx，用伪域名 `guoapp.lan` 反向代理同一个服务，纯为学习 nginx 和方便浏览器访问。

更新地址是**编译期**注入的，换 IP/端口必须重新出包。

```
手机/电视盒子/Windows  ──> http://192.168.31.99:8088  (python 发布服务, 直连)
浏览器               ──> http://guoapp.lan        (nginx:80 → 127.0.0.1:8088)
```

## pad4 是什么

- Android 平板上的 Ubuntu 24.04 chroot（rootfs `/data/ubuntu/rootfs`），无 systemd、无 cron。
- 开机链：Magisk 模块 `ubuntu-chroot/service.sh` → 起 sshd 和 `/usr/local/sbin/pad4-boot`（这个脚本负责拉起各项服务并打印汇总）。
- SSH：`ssh pad4`（192.168.31.99:8022，root）。**sshd 没开 sftp 子系统，scp 必须加 `-O`。**

## 一次性部署（已在 pad4 上做过，留档备查）

```bash
apt-get install -y nginx python3        # 无 init 系统，postinst 报 invoke-rc.d blocked 属正常

mkdir -p /srv/guoapp-release/{windows,android}
# release_server.py 放 /srv/guoapp-release/release_server.py
# 仓库 scripts/pad4/guoapp-release.initd → /etc/init.d/guoapp-release
chmod +x /etc/init.d/guoapp-release
ln -sf ../init.d/guoapp-release /etc/rc2.d/S99guoapp-release   # 传统 sysv 习惯，真正生效靠 pad4-boot

# nginx 站点
cp scripts/pad4/nginx-guoapp.lan.conf /etc/nginx/sites-available/guoapp.lan
ln -sf /etc/nginx/sites-available/guoapp.lan /etc/nginx/sites-enabled/guoapp.lan
nginx -t && /etc/init.d/nginx start

# 开机自启：把 scripts/pad4/pad4-boot-hook.txt 的内容插进 pad4-boot 第 4 段汇总之前
scp -O scripts/pad4/pad4-boot-hook.txt pad4:/tmp/guoapp-release-hook.txt
scp -O scripts/pad4/insert-pad4-hook.py pad4:/tmp/insert-pad4-hook.py
ssh pad4 "python3 /tmp/insert-pad4-hook.py"     # 幂等，自动备份 pad4-boot
```

两个坑：

1. `start-stop-daemon --background` 会把 stdout 丢掉，日志里看不到访问记录，所以 initd 里直接 `nohup python3 ... >> $LOGFILE 2>&1 &`。
2. nginx worker 用 `www-data` 连 `127.0.0.1:8088` 会报 `socket() failed (13: Permission denied)`（chroot 下 uid 映射异常），`/etc/nginx/nginx.conf` 首行改成 `user root;`（备份 `nginx.conf.bak.20261125`）。这是安全降级，只在家庭内网用。

## 出包（注入 pad4 地址）

```powershell
cd D:\ZZZother\guoapp
$env:UPDATE_SERVER_URL = 'http://192.168.31.99:8088'
$env:PROJECT_URL       = 'http://192.168.31.99:8088'

D:\_Enviroment\miniconda\python.exe scripts\build_windows.py                 # dist\windows
D:\_Enviroment\miniconda\python.exe scripts\build_android.py --abi arm64-v8a  # dist\android
```

- `UPDATE_SERVER_URL` 注入 Go 核心，决定 `/v1/latest` 请求发往哪里；`PROJECT_URL` 注入发布页前缀校验和关于页链接，两者要一致。
- 服务返回的 `url`、`download` 必须落在 `http://192.168.31.99:8088/releases/` 下，否则应用忽略本次更新。
- Windows 安装包依赖 Inno Setup 6，装在 `D:\_Enviroment\InnoSetup6`；`package_release.py` 按 `iscc`、`INNO_SETUP_HOME`、常见安装目录顺序查找。

## 发布到 pad4

```powershell
powershell -ExecutionPolicy Bypass -File scripts\publish_pad4.ps1
```

脚本读 `pubspec.yaml` 的 `version`，把对应 `dist\windows\*-setup.exe`、`*.zip`、`dist\android\*-arm64-v8a.apk` 用 `scp -O` 推到 `/srv/guoapp-release/windows|android/`，最后打印远端 `/v1/latest` 结果。

服务每次请求都重扫目录，**新包放进去就生效，不用重启**。

## nginx 伪域名（学习用）

站点配置 `/etc/nginx/sites-available/guoapp.lan`：

```nginx
server {
    listen 80;
    server_name guoapp.lan;

    location = /nginx-health {
        default_type text/plain;
        return 200 "nginx ok\n";
    }

    location / {
        proxy_pass http://127.0.0.1:8088;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_buffering off;                          # 大文件边下边发
        proxy_read_timeout 300s;
    }
}
```

几个可直接对照理解的指令：

- `server_name` 靠请求头 `Host` 匹配，所以不改 hosts 也能测：`curl --resolve guoapp.lan:80:192.168.31.99 http://guoapp.lan/nginx-health`。
- `proxy_pass` 换成域名或 IP:端口即可；`proxy_set_header Host $host` 把原始 Host 传下去，后端才知道访问的是哪个站点。
- `Range` 属于请求头，nginx 默认原样转发给后端，所以断点续传（206）自动可用，不用手写。
- `proxy_buffering off` 避免 nginx 先把整个 60MB+ 安装包缓存到临时文件再吐。
- `access_log`/`error_log` 单站点单独记文件，排障时比翻总日志方便。

验证：

```bash
# pad4 本机（/etc/hosts 已加了 127.0.0.1 guoapp.lan）
curl http://guoapp.lan/nginx-health
curl "http://guoapp.lan/v1/latest?platform=windows"
curl -r 0-99 -o /dev/null -w '%{http_code}\n' "http://guoapp.lan/releases/guoapp-2.0.4+116-windows-x64-setup.exe"   # 206

# Windows 电脑（不改 hosts）
curl.exe --resolve guoapp.lan:80:192.168.31.99 http://guoapp.lan/nginx-health
```

想让浏览器直接输 `http://guoapp.lan` 就能开，需要管理员 PowerShell 改一次 hosts：

```powershell
$hosts = "$env:SystemRoot\System32\drivers\etc\hosts"
Add-Content -LiteralPath $hosts -Value "`r`n192.168.31.99`tguoapp.lan" -Encoding utf8
ipconfig /flushdns
```

（安卓/电视盒子改 hosts 要 root；这也是**应用更新地址继续用 IP、不走伪域名**的原因。）

## 接口

- 发布页：`http://192.168.31.99:8088/releases/`（或 `http://guoapp.lan/releases/`）
- 检查：`/v1/latest?platform=windows|android` → `{available, version, url, download, size, platform, file, sha256}`
- 下载：`/releases/<文件名>`，支持 Range
- 心跳：`POST /v1/ping` → 204
- 日志：`/var/log/guoapp-release.log`、`/var/log/nginx/guoapp.error.log`
- 状态：`/etc/init.d/guoapp-release status`、`/etc/init.d/nginx status`

## 应用侧行为

- 启动检查：设置 › 关于 的「启动时检查更新」开启时，启动后请求 `/v1/latest?platform=<windows|android>`，构建号更高就弹窗（可「不再提醒」「忽略此版本」「忽略」）。
- 点「更新」：应用内 HTTP 下载并显示进度，下完自动拉起安装程序；服务器没给 `download` 时退回打开发布页。
- Windows：`-setup.exe` 直接跑安装程序（覆盖升级保留数据）；便携 `zip` 只会在资源管理器定位文件，不会自动解压。
- Android：APK 写进应用缓存，经 `FileProvider` 交系统安装器；首次需允许「安装未知来源的应用」。

## 已知限制

- 更新地址编译进包里：IP/端口变更就要重新出包，且所有客户端要能访问到新地址。
- 本机没有 `android/key.properties` 时 APK 是 debug 签名，只能覆盖 debug 签名版本；覆盖官方发布版必须用同一发布证书。
- 只比较构建号（`+` 后面数字），只改版本名不会提示更新。
- 只支持 HTTP；Android 清单已开 `usesCleartextTraffic`，iOS 不适用。
- pad4 无 systemd，服务自启依赖 pad4-boot 那一段插入逻辑；改动 pad4-boot 后记得 `bash -n` 检查语法。
- 上游 2.0.5 起仓库带了 `linux/` 平台目录。没有创建符号链接权限的 Windows 账号（非管理员）跑 `flutter build windows` 会报 `PathNotFoundException`（为 linux 平台建 `.plugin_symlinks` 时失败）。临时把 `linux` 目录改名，构建完再改回来即可；不影响 Linux 打包本身。
