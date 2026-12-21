#!/usr/bin/env python3
"""Verify that extracted App Intents metadata registers Centtrail App Shortcuts."""

import json
import pathlib
import sys


EXPECTED_BY_PLATFORM = {
    "mac": {"AddExpenseIntent", "RecordEntryIntent", "AskSpendingIntent"},
    "ios": {"AddExpenseIntent", "RecordEntryIntent"},
}


def main(argv: list[str]) -> int:
    if len(argv) != 3 or argv[1] not in EXPECTED_BY_PLATFORM:
        print(
            "Usage: verify-app-shortcuts.py <mac|ios> <path/to/extract.actionsdata>",
            file=sys.stderr,
        )
        return 2

    platform = argv[1]
    path = pathlib.Path(argv[2])
    data = json.loads(path.read_text(encoding="utf-8"))
    provider = data.get("autoShortcutProviderMangledName")
    ids = {item["actionIdentifier"] for item in data.get("autoShortcuts", [])}
    expected = EXPECTED_BY_PLATFORM[platform]

    if not provider or not expected.issubset(ids):
        print(
            f"Missing {platform} App Shortcuts metadata in {path}: "
            f"provider={provider!r}, autoShortcuts={sorted(ids)}, expected={sorted(expected)}",
            file=sys.stderr,
        )
        return 1

    print(
        f"Verified {platform} App Shortcuts: provider={provider}, actions={sorted(ids)}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
