"""Exercise real BAT -> system 5.1 -> selected pwsh argument/exit forwarding.

Only downstream PS1 receivers are substituted; no synthetic executables are used.
"""
from __future__ import annotations

import json
import os
import shutil
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
RECEIVER = r"""
param(
    [string]$Mode,
    [Parameter(Position=0,ValueFromRemainingArguments=$true)][string[]]$DroppedPaths
)
[pscustomobject]@{
    Mode=$Mode
    Paths=@($DroppedPaths)
    Home=$PSHOME
    Version=$PSVersionTable.PSVersion.ToString()
} | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $env:BOOKCONVERTER_TEST_RESULT -Encoding utf8
exit 23
"""


def main() -> None:
    selected = Path(os.environ.get('BOOKCONVERTER_PWSH') or shutil.which('pwsh.exe') or '')
    assert selected.is_absolute(), 'Run with a supported pwsh on PATH or BOOKCONVERTER_PWSH'
    with tempfile.TemporaryDirectory(prefix='bookconv-launch-') as temporary:
        folder = Path(temporary) / "日本語 空白 & 'quote'; !"
        scripts = folder / 'scripts'
        scripts.mkdir(parents=True)
        for name in ('Start-BookConverter.ps1', 'BookConverter-Runtime.ps1'):
            shutil.copy2(ROOT / 'scripts' / name, scripts / name)
        for name in ('Start-BookConverter-Terminal.ps1', 'Update-BookConverter.ps1'):
            (scripts / name).write_text(RECEIVER, encoding='utf-8')
        result_file = folder / 'result.json'
        paths = [r"C:\漫画 空白\a&b; $(throw 'INJECTION') ! [1].cbz",
                 r'\\server\share\日本語\第02巻.cbz']
        env = dict(os.environ, BOOKCONVERTER_PWSH=str(selected),
                   BOOKCONVERTER_TEST_RESULT=str(result_file))
        for bat, mode in [('Convert-Manga.bat', 'Manga'), ('Convert-Manga-Magazine.bat', 'Magazine'),
                          ('MangaSplit.bat', 'Split'), ('Update-BookConverter.bat', '')]:
            shutil.copy2(ROOT / bat, folder / bat)
            # One cmd evaluation, with an outer quote pair for /s /c. No CALL reparsing.
            command = '"' + subprocess.list2cmdline([str(folder / bat), *paths]) + '"'
            run = subprocess.run('cmd.exe /d /s /c ' + command, env=env, input='\n',
                                 capture_output=True, text=True, encoding='utf-8', errors='replace', timeout=60)
            assert run.returncode == 23, (bat, run.returncode, run.stdout, run.stderr)
            data = json.loads(result_file.read_text(encoding='utf-8-sig'))
            assert data['Mode'] == mode, data
            assert data['Paths'] == paths, data
            assert Path(data['Home']) == selected.parent, data
            result_file.unlink()
        # Bad explicit selection must stop before any product script is invoked.
        env['BOOKCONVERTER_PWSH'] = str(folder / 'missing.exe')
        system_host = Path(os.environ['SystemRoot']) / 'System32/WindowsPowerShell/v1.0/powershell.exe'
        run = subprocess.run([str(system_host), '-NoProfile', '-ExecutionPolicy', 'Bypass',
                              '-File', str(scripts / 'Start-BookConverter.ps1'), '-Mode', 'Manga'],
                             env=env, capture_output=True, timeout=30)
        assert run.returncode == 1 and not result_file.exists(), run
    print('PASS: four real BATs, 5.1 bootstrap, exact pwsh, literal paths and exit codes')


if __name__ == '__main__':
    main()
