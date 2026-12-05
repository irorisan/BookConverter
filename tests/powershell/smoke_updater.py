"""Offline Windows PowerShell 7.6 smoke test for private main-branch updater."""
from __future__ import annotations

import os
import shutil
import subprocess
import tempfile
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]

def run_updater(folder: Path, archive: Path, *, bootstrap: bool = False) -> subprocess.CompletedProcess[str]:
    host = (str(Path(os.environ['SystemRoot']) / 'System32/WindowsPowerShell/v1.0/powershell.exe')
            if bootstrap else os.environ.get('BOOKCONVERTER_PWSH', 'pwsh.exe'))
    return subprocess.run(
        [
            host, "-NoLogo", "-NoProfile",
            "-ExecutionPolicy", "Bypass", "-File",
            str(folder / "scripts" / ('Start-BookConverter.ps1' if bootstrap else 'Update-BookConverter.ps1')),
            *(['-Mode', 'Update'] if bootstrap else []),
            "-ArchivePath", str(archive),
        ],
        capture_output=True, text=True, encoding="utf-8", errors="replace",
        timeout=120, check=False,
    )


def main() -> None:
    if os.name != "nt":
        raise SystemExit("Requires Windows PowerShell 7.6")

    with tempfile.TemporaryDirectory(prefix="bookconv-updater-") as tmp:
        temp = Path(tmp)
        destination = temp / "BookConverter 日本語"
        destination.mkdir()
        (destination / "scripts").mkdir()
        (destination / "tools").mkdir()
        (destination / "tools" / "ffmpeg.exe").write_bytes(b"my ffmpeg binary")
        (destination / "tools" / "avifenc.exe").write_bytes(b"my avifenc binary")
        (destination / "my-notes.txt").write_text("leave this unchanged", encoding="utf-8")
        (destination / "README.md").write_text("OUTDATED", encoding="utf-8")
        shutil.copy2(
            ROOT / "scripts" / "Update-BookConverter.ps1",
            destination / "scripts" / "Update-BookConverter.ps1",
        )
        for name in ('BookConverter-Runtime.ps1', 'Start-BookConverter.ps1'):
            shutil.copy2(ROOT / 'scripts' / name, destination / 'scripts' / name)

        # A validation failure must occur before modifying any project files.
        corrupt = temp / "invalid-main.zip"
        with zipfile.ZipFile(corrupt, "w") as z:
            z.writestr("BookConverter-main/README.md", "invalid")
        invalid = run_updater(destination, corrupt)
        assert invalid.returncode != 0, (invalid.stdout, invalid.stderr)
        assert (destination / "README.md").read_text(encoding="utf-8") == "OUTDATED"

        fixture = temp / "main.zip"
        with zipfile.ZipFile(fixture, "w", compression=zipfile.ZIP_DEFLATED) as z:
            for source in ROOT.rglob("*"):
                if not source.is_file():
                    continue
                relative = source.relative_to(ROOT)
                if ".git" in relative.parts or "tools" in relative.parts:
                    continue
                z.write(source, Path("BookConverter-main") / relative)

        incomplete = temp / 'missing-runtime.zip'
        with zipfile.ZipFile(fixture) as source, zipfile.ZipFile(incomplete, 'w') as target:
            for member in source.infolist():
                if member.filename != 'BookConverter-main/scripts/BookConverter-Runtime.ps1':
                    target.writestr(member, source.read(member))
        rejected = run_updater(destination, incomplete)
        assert rejected.returncode != 0, (rejected.stdout, rejected.stderr)
        assert (destination / 'README.md').read_text(encoding='utf-8') == 'OUTDATED'

        # Snapshot of main before this fix: it can deploy new files only on 7.6.
        legacy = temp / 'legacy-install'
        (legacy / 'scripts').mkdir(parents=True)
        shutil.copy2(ROOT / 'tests/fixtures/legacy-updater-7.6.txt',
                     legacy / 'scripts/Update-BookConverter.ps1')
        old_result = run_updater(legacy, fixture)
        host = os.environ.get('BOOKCONVERTER_PWSH', 'pwsh.exe')
        version = subprocess.check_output([host, '-NoProfile', '-Command',
                                           '$PSVersionTable.PSVersion.Minor'], text=True).strip()
        if version == '6':
            assert old_result.returncode == 0, (old_result.stdout, old_result.stderr)
            assert (legacy / 'scripts/Start-BookConverter.ps1').is_file()
            migrated = run_updater(legacy, fixture, bootstrap=True)
            assert migrated.returncode == 0, (migrated.stdout, migrated.stderr)
        else:
            assert old_result.returncode != 0, 'Old updater unexpectedly accepted 7.7+'
            assert not (legacy / 'scripts/Start-BookConverter.ps1').exists()

        # Use the same system-5.1 -> selected-pwsh path as the new updater BAT.
        result = run_updater(destination, fixture, bootstrap=True)
        assert result.returncode == 0, (result.stdout, result.stderr)
        assert (destination / "README.md").read_bytes() == (ROOT / "README.md").read_bytes()
        assert (destination / "scripts" / "Convert-Manga.ps1").is_file()
        assert (destination / "scripts" / "GPU-Functions.ps1").is_file()
        assert (destination / "Update-BookConverter.bat").is_file()
        assert (destination / "Convert-Manga.bat").is_file()
        assert (destination / "Convert-Manga-Magazine.bat").is_file()
        for name in ('BookConverter-Runtime.ps1', 'Start-BookConverter.ps1'):
            assert (destination / 'scripts' / name).read_bytes() == (ROOT / 'scripts' / name).read_bytes()
        # The updater replaces itself and must remain usable for a second update.
        again = run_updater(destination, fixture, bootstrap=True)
        assert again.returncode == 0, (again.stdout, again.stderr)
        command = '"' + subprocess.list2cmdline([
            str(destination / 'Update-BookConverter.bat'), '-ArchivePath', str(fixture)]) + '"'
        via_bat = subprocess.run('cmd.exe /d /s /c ' + command, input='\n',
                                 capture_output=True, text=True, encoding='utf-8', errors='replace', timeout=120)
        assert via_bat.returncode == 0, (via_bat.stdout, via_bat.stderr)
        assert (destination / "tools" / "ffmpeg.exe").read_bytes() == b"my ffmpeg binary"
        assert (destination / "tools" / "avifenc.exe").read_bytes() == b"my avifenc binary"
        assert (destination / "my-notes.txt").read_text(encoding="utf-8") == "leave this unchanged"
        print("PASS: offline main updater, tools/data retention, invalid archive protection")


if __name__ == "__main__":
    main()
