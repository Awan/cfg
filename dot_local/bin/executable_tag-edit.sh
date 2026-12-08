#!/usr/bin/env bash
set -euo pipefail

if (($# == 0)); then
    printf 'Usage: %s AUDIO_FILE [AUDIO_FILE ...]\n' "${0##*/}" >&2
    exit 2
fi

if ! python3 -c 'import mutagen' >/dev/null 2>&1; then
    printf 'Missing dependency: python-mutagen\nInstall it with: sudo pacman -S python-mutagen\n' >&2
    exit 1
fi

python_script=$(mktemp "${TMPDIR:-/tmp}/tag-edit.XXXXXX")
trap 'rm -f "$python_script"' EXIT
cat > "$python_script" <<'PY'
from __future__ import annotations

import os
import shlex
import shutil
import subprocess
import sys
import tempfile
from datetime import datetime
from pathlib import Path
from typing import Any

from mutagen import File

FIELDS = (
    "title",
    "artist",
    "album",
    "albumartist",
    "tracknumber",
    "discnumber",
    "date",
    "genre",
    "composer",
)


def tag_values(tags: Any, key: str) -> list[str]:
    try:
        value = tags.get(key, [])
    except (KeyError, TypeError):
        return []
    if value is None:
        return []
    if isinstance(value, (list, tuple)):
        return [str(item) for item in value]
    return [str(value)]


def display_value(values: list[str]) -> str:
    # An unchanged field is left untouched, preserving any multi-value tags.
    return "; ".join(value.replace("\n", " ").replace("\r", " ") for value in values)


def make_template(tags: Any) -> str:
    lines = [
        "# Audio tag editor. Edit the values after '=' and save the file.",
        "# Leave a value empty to remove that tag. Lines beginning with # are ignored.",
        "# Supported fields: title, artist, album, albumartist, tracknumber,",
        "# discnumber, date, genre, composer.",
        "# Existing multi-value fields are shown separated by '; '. If unchanged,",
        "# their original values are preserved. Editing one makes it a single value.",
        "",
    ]
    for key in FIELDS:
        lines.append(f"{key}={display_value(tag_values(tags, key))}")
    return "\n".join(lines) + "\n"


def parse_template(text: str) -> dict[str, str]:
    result: dict[str, str] = {}
    allowed = set(FIELDS)
    for number, raw_line in enumerate(text.splitlines(), 1):
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        if "=" not in raw_line:
            raise ValueError(f"Line {number}: expected field=value")
        key, value = raw_line.split("=", 1)
        key = key.strip().lower()
        if key not in allowed:
            raise ValueError(f"Line {number}: unknown field '{key}'")
        if key in result:
            raise ValueError(f"Line {number}: duplicate field '{key}'")
        result[key] = value.strip()
    missing = allowed - result.keys()
    if missing:
        raise ValueError("Missing fields: " + ", ".join(sorted(missing)))
    return result


def open_editor(path: str) -> None:
    editor = os.environ.get("VISUAL") or os.environ.get("EDITOR") or "vim"
    command = shlex.split(editor)
    if not command or shutil.which(command[0]) is None:
        raise RuntimeError(f"Editor not found: {editor!r}")
    subprocess.run([*command, path], check=True)


def edit_file(filename: str) -> None:
    path = Path(filename).expanduser()
    if not path.is_file():
        raise FileNotFoundError(f"Not a regular file: {path}")
    path = path.resolve()

    audio = File(str(path), easy=True)
    if audio is None or not hasattr(audio, "tags") or audio.tags is None:
        raise RuntimeError("Mutagen could not read editable audio tags from this file")

    original = {key: display_value(tag_values(audio.tags, key)) for key in FIELDS}
    fd, temporary_name = tempfile.mkstemp(prefix="tag-edit-", suffix=".txt")
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as stream:
            stream.write(make_template(audio.tags))

        open_editor(temporary_name)
        edited = parse_template(Path(temporary_name).read_text(encoding="utf-8"))
        changes = {
            key: value
            for key, value in edited.items()
            if value != original[key]
        }
        if not changes:
            print(f"No changes: {path}")
            return

        print(f"\nFile: {path}")
        print("Proposed changes:")
        for key, value in changes.items():
            print(f"  {key}: {original[key]!r} -> {value!r}")
        answer = input("Write these changes? [y/N] ").strip().lower()
        if answer not in {"y", "yes"}:
            print("Cancelled; file left unchanged.")
            return

        timestamp = datetime.now().strftime("%Y%m%d-%H%M%S-%f")
        backup = path.with_name(f"{path.name}.bak.{timestamp}")
        shutil.copy2(path, backup)

        try:
            for key, value in changes.items():
                if value:
                    audio[key] = [value]
                elif key in audio.tags:
                    del audio[key]
            audio.save()

            verification = File(str(path), easy=True)
            if verification is None or verification.tags is None:
                raise RuntimeError("Could not reopen the file to verify saved tags")
            mismatches = []
            for key, value in changes.items():
                expected = [value] if value else []
                actual = tag_values(verification.tags, key)
                if actual != expected:
                    mismatches.append(f"{key}: expected {expected!r}, found {actual!r}")
            if mismatches:
                raise RuntimeError("Tag verification failed: " + "; ".join(mismatches))
        except Exception:
            shutil.copy2(backup, path)
            raise

        print(f"Saved successfully. Backup: {backup}")
    finally:
        try:
            os.unlink(temporary_name)
        except FileNotFoundError:
            pass


def main() -> int:
    failures = 0
    for filename in sys.argv[1:]:
        try:
            edit_file(filename)
        except (OSError, RuntimeError, ValueError, subprocess.CalledProcessError, EOFError) as error:
            failures += 1
            print(f"Error: {filename}: {error}", file=sys.stderr)
    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
PY
python3 "$python_script" "$@"
