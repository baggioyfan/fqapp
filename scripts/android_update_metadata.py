"""Emit the mandatory V2 comment consumed by AndroidRelease.parse.

Run with Python 3 from a full Git checkout (including tags):
  python3 scripts/android_update_metadata.py VERSION TAG ANDROID_SHA RUN_ID
Reads verified android-code-<abi> files and out/app-<abi>-release.apk.
The Flutter contract test requires Git with SHA-1 object format support and
Python 3 on PATH (python3, python or the Windows py launcher).
"""

import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys


def check_apk_size(size):
    if not 0 < size <= 512 * 1024 * 1024:
        raise ValueError('APK exceeds the supported update size or is empty')


def generate(version, tag, revision, run, root=Path('.')):
    number = r'(?:0|[1-9][0-9]{0,8})'
    if (not re.fullmatch(rf'{number}\.{number}\.{number}', version)
            or (tag != 'preview' and not tag.startswith(f'v{version}'))
            or not re.fullmatch('[0-9a-f]{40}', revision)
            or not re.fullmatch('[1-9][0-9]{0,17}', run)):
        raise ValueError('Invalid Android release identity')

    def git(*args):
        return subprocess.check_output(['git', *args], cwd=root, text=True).strip()

    # Use the APK-producing commit even if another platform was rebuilt later.
    parents = git('rev-list', '--first-parent', '--skip=1', '--max-count=64', revision).splitlines()
    stable = f'refs/tags/v{version}'
    if tag == 'preview' and git('tag', '--list', f'v{version}'):
        base = git('rev-parse', f'{stable}^{{commit}}')
        ancestor = subprocess.run(['git', 'merge-base', '--is-ancestor', base, revision], cwd=root)
        if ancestor.returncode not in (0, 1):
            ancestor.check_returncode()
        if base != revision and base not in parents and ancestor.returncode == 0:
            parents.append(base)
    metadata = dict(version=version, tag=tag, revision=revision, run=run, parents=parents, assets={})
    for abi in ('arm64-v8a',):
        code = int((root / f'android-code-{abi}').read_text(encoding='ascii'))
        if not 0 < code <= 2100000000:
            raise ValueError(f'Invalid Android version code for {abi}')
        path = root / 'out' / f'app-{abi}-release.apk'
        check_apk_size(path.stat().st_size)
        with path.open('rb') as apk:
            digest = hashlib.sha256()
            for chunk in iter(lambda: apk.read(1024 * 1024), b''):
                digest.update(chunk)
        metadata['assets'][abi] = dict(code=code, sha256=digest.hexdigest())
    payload = json.dumps(metadata, separators=(',', ':'))
    if len(payload) > 8192 or len(parents) > 65 or any(
            p == revision or not re.fullmatch('[0-9a-f]{40}', p) for p in parents):
        raise ValueError('Invalid Android ancestry or oversized V2 metadata')
    return '<!-- fqapp-android-v2 ' + payload + ' -->'


if __name__ == '__main__':
    print(generate(*sys.argv[1:]))
