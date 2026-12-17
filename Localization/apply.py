#!/usr/bin/env python3
"""Apply Localization/ko.py to a synced Localizable.xcstrings and lint it.

Usage: apply.py CATALOG
Fails when a source string has no Korean translation, when a translation no
longer matches any source string, or when a translation's format arguments
differ from the source string's.
"""
import json
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from ko import DO_NOT_TRANSLATE, EN_ONE, KO  # noqa: E402

SPECIFIER = re.compile(r"%(?:(\d+)\$)?(@|lld|ld|d|f)")


def arguments(text):
    """Map argument position to type, honoring positional specifiers."""
    found = {}
    sequential = 0
    for match in SPECIFIER.finditer(text.replace("%%", "")):
        if match.group(1):
            position = int(match.group(1))
        else:
            sequential += 1
            position = sequential
        found[position] = match.group(2)
    return found


def unit(value):
    return {"stringUnit": {"state": "translated", "value": value}}


def main(path):
    catalog_path = Path(path)
    catalog = json.loads(catalog_path.read_text())
    strings = catalog["strings"]
    problems = []

    for key in list(strings):
        if strings[key].get("extractionState") == "stale":
            del strings[key]

    for key, entry in strings.items():
        if key in DO_NOT_TRANSLATE or not SPECIFIER.sub("", key).strip(" →[]"):
            entry.clear()
            entry["shouldTranslate"] = False
            continue
        if key not in KO:
            problems.append(f"missing Korean translation: {key!r}")
            continue
        for language, text in [("ko", KO[key])] + ([("en", EN_ONE[key])] if key in EN_ONE else []):
            if arguments(text) != arguments(key):
                problems.append(f"{language} arguments differ from source: {key!r} -> {text!r}")
        localizations = {"ko": unit(KO[key])}
        if key in EN_ONE:
            localizations["en"] = {
                "variations": {"plural": {"one": unit(EN_ONE[key]), "other": unit(key)}}
            }
        entry.pop("extractionState", None)
        entry["localizations"] = localizations

    for key in sorted(set(KO) - set(strings)):
        problems.append(f"translation for a string the source no longer uses: {key!r}")
    for key in sorted(set(EN_ONE) - set(strings)):
        problems.append(f"plural for a string the source no longer uses: {key!r}")

    catalog_path.write_text(
        json.dumps(catalog, ensure_ascii=False, indent=2, sort_keys=True) + "\n"
    )
    for problem in problems:
        print(f"error: {problem}", file=sys.stderr)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1]))
