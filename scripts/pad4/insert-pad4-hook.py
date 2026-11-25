"""把局域网发布服务的启动块插进 pad4-boot（幂等，带备份）。

在 pad4 上执行：
    python3 /tmp/insert-pad4-hook.py
"""

import pathlib
import shutil
import sys
import time

TARGET = pathlib.Path('/usr/local/sbin/pad4-boot')
HOOK = pathlib.Path('/tmp/guoapp-release-hook.txt')
MARKER = '# ---------- 4) 汇总'


def main():
    text = TARGET.read_text()
    if 'guoapp-release' in text:
        print('pad4-boot 已包含 guoapp-release，跳过')
        return 0
    if MARKER not in text:
        print('找不到插入点，未修改')
        return 1
    backup = TARGET.with_name(TARGET.name + '.bak.' + time.strftime('%Y%m%d_%H%M'))
    shutil.copy2(TARGET, backup)
    TARGET.write_text(text.replace(MARKER, HOOK.read_text().rstrip() + '\n\n' + MARKER, 1))
    print('已插入，备份：' + str(backup))
    return 0


if __name__ == '__main__':
    sys.exit(main())
