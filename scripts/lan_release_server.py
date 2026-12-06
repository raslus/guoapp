#!/usr/bin/env python3
"""局域网发布服务：把 dist 里的安装包发布成应用可检查的更新源。

用法：
    python scripts/lan_release_server.py                 # 默认 0.0.0.0:8088
    python scripts/lan_release_server.py --port 9000
    python scripts/lan_release_server.py --dist dist/windows --dist dist/android

接口：
    GET /v1/latest?platform=windows|android   应用检查更新，返回版本、发布页和安装包地址
    POST /v1/ping                             使用统计占位，直接返回 204
    GET /releases/                            网页版发布页，列出所有产物
    GET /releases/<文件>                       安装包 HTTP 下载（支持 Range）

产物按文件名识别，构建脚本直接产出到 dist 后无需改脚本：
    guoapp-<版本>+<构建号>-windows-x64-setup.exe     Windows 安装包（优先给应用自动更新）
    guoapp-<版本>+<构建号>-windows-x64.zip           Windows 便携包
    guoapp-<版本>+<构建号>-arm64-v8a.apk             Android arm64
"""

import argparse
import hashlib
import html
import json
import re
import socket
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, unquote, urlparse

ROOT = Path(__file__).resolve().parents[1]

VERSION = re.compile(r'guoapp-(\d+\.\d+\.\d+)\+(\d+)-(.+)$')


def build_number(version):
    return int(version.split('+')[1])


def scan_artifacts(directories):
    """扫描 dist 目录，返回按平台分组、按构建号排序的产物。"""
    artifacts = {}
    for directory in directories:
        path = directory if directory.is_absolute() else ROOT / directory
        if not path.is_dir():
            continue
        for item in sorted(path.iterdir()):
            if not item.is_file() or item.suffix.lower() not in {'.apk', '.zip', '.exe'}:
                continue
            match = VERSION.match(item.name)
            if not match:
                continue
            version = f'{match.group(1)}+{match.group(2)}'
            suffix = match.group(3)
            if suffix.startswith('windows-x64'):
                platform = 'windows'
            elif suffix.endswith('.apk'):
                platform = 'android'
            else:
                continue
            entry = {
                'version': version,
                'build': build_number(version),
                'name': item.name,
                'path': item,
                'size': item.stat().st_size,
                'portable': suffix.endswith('.zip'),
                'extension': item.suffix.lower(),
            }
            artifacts.setdefault(platform, []).append(entry)
    for entries in artifacts.values():
        entries.sort(key=lambda entry: entry['build'], reverse=True)
    return artifacts


def latest_for(artifacts, platform):
    """挑选该平台要推给应用的产物：Windows 优先安装包，Android 取 arm64。"""
    entries = artifacts.get(platform, [])
    if platform == 'windows':
        installers = [entry for entry in entries if entry['extension'] == '.exe']
        return (installers or entries)[0] if entries else None
    arm64 = [entry for entry in entries if 'arm64-v8a' in entry['name']]
    return (arm64 or entries)[0] if entries else None


def guess_platform(query):
    return (query.get('platform') or [''])[0].strip().lower()


def file_digest(path, algorithm):
    digest = hashlib.new(algorithm)
    with path.open('rb') as stream:
        for block in iter(lambda: stream.read(1 << 20), b''):
            digest.update(block)
    return digest.hexdigest()


class ReleaseHandler(BaseHTTPRequestHandler):
    server_version = 'GuoAppLANRelease/1.0'

    @property
    def config(self):
        return self.server.config

    def base_url(self):
        if self.config.public_url:
            return self.config.public_url.rstrip('/')
        host = self.headers.get('Host') or f'{self.config.lan_address}:{self.config.port}'
        scheme = (self.headers.get('X-Forwarded-Proto') or 'http').split(',')[0].strip() or 'http'
        prefix = (self.headers.get('X-Forwarded-Prefix') or '').rstrip('/')
        return f'{scheme}://{host}{prefix}'

    def log_message(self, fmt, *args):
        stamp = time.strftime('%Y-%m-%d %H:%M:%S')
        print(f'[{stamp}] {self.client_address[0]} {fmt % args}', flush=True)

    def send(self, status, body=b'', content_type='text/plain; charset=utf-8', extra=None):
        self.send_response(status)
        self.send_header('Content-Type', content_type)
        self.send_header('Content-Length', str(len(body)))
        for name, value in (extra or {}).items():
            self.send_header(name, value)
        self.end_headers()
        if body and self.command != 'HEAD':
            self.wfile.write(body)

    def send_json(self, status, payload):
        self.send(
            200 if status == 200 else status,
            json.dumps(payload, ensure_ascii=False).encode(),
            'application/json; charset=utf-8',
            {'Cache-Control': 'no-store'},
        )

    def do_HEAD(self):
        self.do_GET()

    def do_POST(self):
        if urlparse(self.path).path == '/v1/ping':
            self.send(204)
            return
        self.send(404, b'not found')

    def do_GET(self):
        parsed = urlparse(self.path)
        route = unquote(parsed.path)
        query = parse_qs(parsed.query)
        artifacts = scan_artifacts(self.config.dist)
        if route == '/v1/latest':
            self.handle_latest(query, artifacts)
        elif route in ('/', '/releases'):
            self.send(302, b'', extra={'Location': 'releases/'})
        elif route == '/releases/':
            self.handle_page(artifacts)
        elif route.startswith('/releases/'):
            self.handle_file(route[len('/releases/'):], artifacts)
        else:
            self.send(404, b'not found')

    def handle_latest(self, query, artifacts):
        platform = guess_platform(query) or 'windows'
        entry = latest_for(artifacts, platform)
        if entry is None:
            self.send_json(404, {'error': f'还没有 {platform} 产物，请先打包'})
            print(f'[{platform}] 没有可发布的产物', flush=True)
            return
        base = self.base_url()
        payload = {
            'available': True,
            'version': entry['version'],
            'url': f"{base}/releases/",
            'download': f"{base}/releases/{entry['name']}",
            'size': entry['size'],
            'platform': platform,
            'file': entry['name'],
            'sha256': file_digest(entry['path'], 'sha256'),
        }
        self.send_json(200, payload)
        print(f"[{platform}] 发布 {entry['version']} → {entry['name']} ({entry['size'] / 1048576:.1f} MB)", flush=True)

    def handle_page(self, artifacts):
        base = self.base_url()
        rows = []
        for platform, entries in sorted(artifacts.items()):
            latest = latest_for(artifacts, platform)
            for entry in entries:
                mark = '（应用更新使用）' if latest and entry['name'] == latest['name'] else ''
                rows.append(
                    f'<li><span class="tag">{platform}</span> '
                    f'<a href="{html.escape(entry["name"])}">{html.escape(entry["name"])}</a> '
                    f'<span class="meta">{entry["size"] / 1048576:.1f} MB{mark}</span></li>'
                )
        if not rows:
            rows.append('<li>dist 里还没有安装包，先运行打包脚本。</li>')
        body = f'''<!doctype html>
<html lang="zh-CN"><meta charset="utf-8">
<title>小果影视 · 局域网发布</title>
<style>
body{{font:15px/1.6 system-ui,"Microsoft YaHei",sans-serif;margin:40px;max-width:820px}}
h1{{font-size:22px}} code{{background:#f0f0f0;padding:2px 4px;border-radius:4px}}
.tag{{display:inline-block;min-width:64px;color:#666}}
.meta{{color:#888;font-size:13px;margin-left:8px}}
li{{margin:6px 0}}
</style>
<h1>小果影视 · 局域网发布</h1>
<p>更新接口：<code>{html.escape(base)}/v1/latest</code>（应用按 <code>?platform=windows|android</code> 取对应包）</p>
<p>下面是最新一批产物，直接点链接即可 HTTP 下载：</p>
<ul>{''.join(rows)}</ul>
<p class="meta">把新的安装包放进 dist 后刷新本页即可，无需重启服务。</p>
</html>'''
        self.send(200, body.encode(), 'text/html; charset=utf-8', {'Cache-Control': 'no-store'})

    def handle_file(self, name, artifacts):
        for entries in artifacts.values():
            for entry in entries:
                if entry['name'] != name:
                    continue
                self.stream_file(entry['path'], entry['name'])
                return
        self.send(404, b'not found')

    def stream_file(self, path, name):
        size = path.stat().st_size
        start, end = 0, size - 1
        status = 200
        header = self.headers.get('Range', '')
        match = re.match(r'bytes=(\d*)-(\d*)', header)
        if match and size > 0:
            raw_start, raw_end = match.groups()
            if raw_start:
                start = int(raw_start)
            elif raw_end:
                start = max(0, size - int(raw_end))
            if raw_end and raw_start:
                end = min(int(raw_end), size - 1)
            if start > end or start >= size:
                self.send(416, b'', extra={'Content-Range': f'bytes */{size}'})
                return
            status = 206
        length = end - start + 1
        self.send_response(status)
        self.send_header('Content-Type', 'application/octet-stream')
        self.send_header('Content-Length', str(length))
        self.send_header('Accept-Ranges', 'bytes')
        self.send_header('Content-Disposition', f'attachment; filename="{name}"')
        if status == 206:
            self.send_header('Content-Range', f'bytes {start}-{end}/{size}')
        self.end_headers()
        if self.command == 'HEAD':
            return
        with path.open('rb') as stream:
            stream.seek(start)
            remaining = length
            while remaining > 0:
                chunk = stream.read(min(1 << 20, remaining))
                if not chunk:
                    break
                self.wfile.write(chunk)
                remaining -= len(chunk)


class ReleaseServer(ThreadingHTTPServer):
    daemon_threads = True


def lan_address():
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as probe:
            probe.connect(('223.5.5.5', 80))
            return probe.getsockname()[0]
    except OSError:
        return '127.0.0.1'


def main():
    parser = argparse.ArgumentParser(description='局域网安装包发布服务')
    parser.add_argument('--host', default='0.0.0.0')
    parser.add_argument('--port', type=int, default=8088)
    parser.add_argument('--dist', action='append', default=None,
                        help='产物目录，可多次指定，默认 dist/windows 与 dist/android')
    parser.add_argument('--public-url', default='',
                        help='对外地址，默认按请求的 Host 拼 http://<IP>:<端口>')
    options = parser.parse_args()
    server = ReleaseServer((options.host, options.port), ReleaseHandler)
    server.config = argparse.Namespace(
        port=options.port,
        dist=[Path(item) if Path(item).is_absolute() else ROOT / item
              for item in (options.dist or ['dist/windows', 'dist/android'])],
        public_url=options.public_url,
        lan_address=lan_address(),
    )
    base = server.config.public_url.rstrip('/') or f'http://{server.config.lan_address}:{options.port}'
    print(f'局域网发布服务已启动：{base}/releases/  (Ctrl+C 停止)', flush=True)
    print(f'更新接口：{base}/v1/latest?platform=windows', flush=True)
    for directory in server.config.dist:
        print(f'扫描目录：{directory}', flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print('\n已停止', flush=True)
    finally:
        server.server_close()


if __name__ == '__main__':
    main()
