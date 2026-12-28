"""Every notes overwrite the huddle ships must pass --force.

bd 1.4 refuses `bd update <id> --notes <value>` over existing notes unless
--force is given. That stops rotation after it has created the new daily bead and
before it repoints the root, so this scans every shipped script and skill rather
than testing the call sites we know about.
"""

import re
from pathlib import Path

import pytest

ROOT = Path(__file__).parent.parent
SHIPPED = ("bin", "hooks", "lib", "skills")

# `bd update <args> --notes <value>`. Requiring something after --notes skips
# prose that only names the flag (`bd update --notes`), and --append-notes does
# not match.
OVERWRITE = re.compile(r"\bbd update\b[^`;&|\n]*?\s--notes[= ]")


def unforced_overwrites(text: str) -> list[str]:
    joined = re.sub(r"\\\n\s*", " ", text)
    return [
        line.strip()
        for line in joined.splitlines()
        if OVERWRITE.search(line) and not re.search(r"\s--force\b", line)
    ]


def test_shipped_notes_overwrites_pass_force() -> None:
    offenders = {}
    for directory in SHIPPED:
        for path in sorted((ROOT / directory).rglob("*")):
            if path.is_file():
                found = unforced_overwrites(path.read_text(errors="replace"))
                if found:
                    offenders[str(path.relative_to(ROOT))] = found
    assert not offenders, f"add --force to these notes overwrites: {offenders}"


@pytest.mark.parametrize(
    "command",
    [
        'bd update "$ROOT_ID" --notes "$new_notes"',
        "bd update <OLD_TODAY> --notes '<json-array>'",
        'bd update PP-1 --notes="x" >/dev/null 2>&1',
        'bd update "$id" \\\n    --notes "$value"',
    ],
)
def test_detects_an_unforced_overwrite(command: str) -> None:
    assert unforced_overwrites(command)


@pytest.mark.parametrize(
    "command",
    [
        'bd update "$ROOT_ID" --notes "$new_notes" --force',
        'bd update PP-1 --force --notes "x"',
        'bd update PP-1 --append-notes "x"',
        "`bd note`, `bd update --notes`, and `bd update --append-notes`",
    ],
)
def test_allows_forced_writes_appends_and_prose(command: str) -> None:
    assert not unforced_overwrites(command)
