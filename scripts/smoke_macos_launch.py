#!/usr/bin/env python3
"""确认打包出来的 macOS app 能起来并渲染出首帧。

为什么需要它：2026-11-23 换 Fluent 基底后，`DesktopPlatform.initialize()` 的
平台守卫被收窄成 `isWindowsDesktop`，macOS 上平台通道从未装配，`NativePlayer`
退回真正的 MethodChannel 并在 1 ms 内抛 `MissingPluginException` —— 包能装、
能双击、进程也在，就是每集都播不起来。单元测试全绿，没有一条用例真的去启动
这个 app。这个脚本补的就是那一步：启动、等首帧、还活着。

用法：
    python3 scripts/smoke_macos_launch.py build/macos/Build/Products/Release/fqapp.app
"""
import os
import pathlib
import subprocess
import sys
import tempfile
import time

MARKER = b'fqapp: first frame rasterized'
DEADLINE_SECONDS = 120

if len(sys.argv) < 2:
    raise SystemExit('usage: smoke_macos_launch.py <path/to/fqapp.app>')

app = pathlib.Path(sys.argv[1]).resolve()
binary = app / 'Contents/MacOS/fqapp'
if not binary.is_file():
    raise SystemExit(f'找不到可执行文件: {binary}')

with tempfile.TemporaryFile() as output:
    runner = subprocess.Popen(
        [str(binary)],
        cwd=str(app.parent),
        # main.dart 只在这个变量下往 stderr 写首帧标记。
        env={**os.environ, 'FQAPP_MACOS_SMOKE': '1'},
        stdout=output,
        stderr=subprocess.STDOUT,
    )
    try:
        for _ in range(DEADLINE_SECONDS):
            if runner.poll() is not None:
                raise SystemExit(
                    f'启动过程中就退出了（exit={runner.returncode}）'
                )
            if MARKER in os.pread(output.fileno(), 1024 * 1024, 0):
                # 首帧出来之后再观察两秒：崩溃往往发生在第一帧渲染之后。
                time.sleep(2)
                if runner.poll() is not None:
                    raise SystemExit(
                        f'首帧之后立刻退出（exit={runner.returncode}）'
                    )
                print('macOS 包启动成功，已渲染首帧')
                break
            time.sleep(1)
        else:
            raise SystemExit(f'{DEADLINE_SECONDS} 秒内没有渲染出首帧')
    finally:
        if runner.poll() is None:
            runner.terminate()
            try:
                runner.wait(timeout=10)
            except subprocess.TimeoutExpired:
                runner.kill()
                runner.wait()
        output.seek(0)
        sys.stdout.write(output.read().decode(errors='replace')[-12000:])
