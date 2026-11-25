# 局域网发布与自动更新

在局域网里跑一个 HTTP 文件服务，应用启动时向它检查版本，发现新版就在应用内下载并拉起安装程序。更新地址是**编译期**注入的，所以第一版要按本机局域网 IP 出包。

## 一次性准备

1. 确认本机局域网 IP（现在是 `192.168.31.116`）：

   ```powershell
   Get-NetIPAddress -AddressFamily IPv4 | Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' }
   ```

2. 建议在路由器上给这台机器做 DHCP 保留，IP 变了要重新出包。
3. Windows 防火墙放行 8088（本机 Python 已有入站放行规则时可跳过，管理员 PowerShell 执行）：

   ```powershell
   netsh advfirewall firewall add rule name="GuoApp LAN Release 8088" dir=in action=allow protocol=TCP localport=8088 profile=private
   ```

## 出包（注入局域网地址）

PowerShell 里设置两个变量，再用仓库自带脚本构建：

```powershell
cd D:\ZZZother\guoapp
$env:UPDATE_SERVER_URL = 'http://192.168.31.116:8088'
$env:PROJECT_URL        = 'http://192.168.31.116:8088'

# Windows：便携 ZIP + Inno Setup 安装包，产物在 dist\windows
D:\_Enviroment\miniconda\python.exe scripts\build_windows.py

# Android arm64：产物在 dist\android
D:\_Enviroment\miniconda\python.exe scripts\build_android.py --abi arm64-v8a
```

- `UPDATE_SERVER_URL` 注入 Go 核心，决定 `/v1/latest` 请求发往哪里。
- `PROJECT_URL` 同时注入发布页前缀校验和关于页链接；服务返回的 `url`、`download` 必须落在 `http://IP:8088/releases/` 下，否则应用会忽略。
- 两个变量都支持逗号分隔多个地址，按顺序回退；本机场景一个就够。
- Windows 安装包依赖 Inno Setup 6：本机装在 `D:\_Enviroment\InnoSetup6`，用户 PATH 和 `INNO_SETUP_HOME` 都已指向该目录；`package_release.py` 会按 `iscc`、`INNO_SETUP_HOME`、常见安装目录顺序查找。

## 启动发布服务

```powershell
cd D:\ZZZother\guoapp
D:\_Enviroment\miniconda\python.exe scripts\lan_release_server.py
```

默认监听 `0.0.0.0:8088`，扫描 `dist\windows` 和 `dist\android`。可加 `--port`、`--dist`、`--public-url`。

- 发布页：`http://192.168.31.116:8088/releases/`
- 检查接口：`http://192.168.31.116:8088/v1/latest?platform=windows` / `?platform=android`
- 每次请求都会重新扫描目录，新包丢进 `dist` 就生效，不用重启服务。

## 发版流程

1. 改 `pubspec.yaml` 的版本号和构建号（例如 `2.0.5+117`），在 `CHANGELOG.md` 加对应一节。
2. 按上面的命令重新出包，产物落进 `dist`。
3. 服务自动挑各平台构建号最高的产物：Windows 优先 `-setup.exe`，Android 优先 `arm64-v8a`。
4. 已装旧版的设备下次启动就会提示「发现新版本」。

## 应用侧行为

- 启动检查：设置 › 关于 的「启动时检查更新」开启时，启动后请求 `/v1/latest?platform=<windows|android>`，有更高构建号就弹窗（可「不再提醒」「忽略此版本」「忽略」）。
- 点「更新」：应用内直接 HTTP 下载安装包，显示进度，下载完自动拉起安装程序；服务器没给 `download` 地址时退回打开发布页。
- Windows：`-setup.exe` 直接运行安装程序（覆盖升级保留数据）；便携 `zip` 只会在资源管理器里定位文件，不会自动解压。
- Android：APK 写入应用缓存，经 `FileProvider` 交给系统安装器；首次需要允许「安装未知来源的应用」，未授权时会提示并跳到系统设置。
- 使用统计的 `/v1/ping` 也发往同一地址，服务直接返回 204。

## 已知限制

- 更新地址编译进包里：IP 变更、换端口就必须重新出包。
- 本机没有 `android/key.properties` 时 APK 用 debug 签名，只能覆盖同为 debug 签名的版本；要覆盖官方发布版必须用同一发布证书。
- 应用只比较构建号（`+` 后面的数字），改版本名不改构建号不会提示更新。
- 只支持 HTTP；Android 已经在清单里开了 `usesCleartextTraffic`，iOS 侧不适用。
