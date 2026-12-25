#!/usr/bin/env python3
"""Line-oriented UT2004 INI merger that preserves duplicate keys and ordering.

Python's built-in configparser deduplicates keys within a section, which breaks
Unreal Engine 2 INI files (multiple Paths=, ServerPackages=, Map=, GameConfig=).
"""

import argparse
import os
import re
import sys
import tempfile
from collections import OrderedDict
from typing import Dict, List, Tuple

SECTION_RE = re.compile(r"^\s*\[([^\]]+)\]\s*$")
KV_RE = re.compile(r"^\s*([^=;\r\n]+?)=(.*)$")

# (section_lower, key_lower) pairs whose existing occurrences should be replaced
# entirely by the ordered list of values from the override file.
MULTI_VALUE_REPLACE_KEYS = {
    ("xvoting.xvotinghandler", "gameconfig"),
    ("ipdrv.tcpnetdriver", "downloadmanagers"),
}


def detect_newline(text: str) -> str:
    return "\r\n" if "\r\n" in text else "\n"


def parse_ini_sections(lines: List[str]) -> Tuple[List[str], List[Tuple[str, List[str]]]]:
    """Split INI lines into preamble lines and an ordered list of (section, body_lines)."""
    preamble: List[str] = []
    sections: List[Tuple[str, List[str]]] = []
    current_name = None
    current_body: List[str] = []

    for line in lines:
        m = SECTION_RE.match(line)
        if m:
            if current_name is not None:
                sections.append((current_name, current_body))
            current_name = m.group(1).strip()
            current_body = []
        elif current_name is None:
            preamble.append(line)
        else:
            current_body.append(line)

    if current_name is not None:
        sections.append((current_name, current_body))

    return preamble, sections


def parse_overrides(lines: List[str]) -> "OrderedDict[str, OrderedDict[str, List[Tuple[str, str]]]]":
    """Return {section_name: {key_lower: [(orig_key, raw_line_no_eol), ...]}}."""
    overrides: "OrderedDict[str, OrderedDict[str, List[Tuple[str, str]]]]" = OrderedDict()
    current_section = None

    for raw in lines:
        line = raw.rstrip("\r\n")
        stripped = line.strip()
        if not stripped or stripped.startswith(";") or stripped.startswith("#"):
            continue
        sm = SECTION_RE.match(line)
        if sm:
            current_section = sm.group(1).strip()
            overrides.setdefault(current_section, OrderedDict())
            continue
        if current_section is None:
            continue
        km = KV_RE.match(line)
        if km:
            key = km.group(1).strip()
            value = km.group(2)
            overrides[current_section].setdefault(key.lower(), []).append((key, f"{key}={value}"))

    return overrides


def apply_section_overrides(
    section_name: str,
    body_lines: List[str],
    sec_overrides: "OrderedDict[str, List[Tuple[str, str]]]",
    eol: str,
) -> List[str]:
    sec_lower = section_name.lower()
    remaining_keys = set(sec_overrides.keys())
    new_body: List[str] = []
    emitted_keys = set()

    for line in body_lines:
        stripped = line.strip()
        if not stripped or stripped.startswith(";") or stripped.startswith("#"):
            new_body.append(line)
            continue
        km = KV_RE.match(line)
        if not km:
            new_body.append(line)
            continue
        key_lower = km.group(1).strip().lower()
        if key_lower not in sec_overrides:
            new_body.append(line)
            continue

        if (sec_lower, key_lower) in MULTI_VALUE_REPLACE_KEYS:
            if key_lower not in emitted_keys:
                for _, entry_text in sec_overrides[key_lower]:
                    new_body.append(entry_text + eol)
                emitted_keys.add(key_lower)
                remaining_keys.discard(key_lower)
            # Skip all original occurrences of this multi-value key
            continue

        # Single-value key: replace first occurrence, drop duplicates of same key
        if key_lower not in emitted_keys:
            _, entry_text = sec_overrides[key_lower][-1]
            new_body.append(entry_text + eol)
            emitted_keys.add(key_lower)
            remaining_keys.discard(key_lower)

    # Append any override keys that didn't already exist in this section.
    # Keep trailing blank lines at the end of the section for clean formatting.
    if remaining_keys:
        trailing_blanks: List[str] = []
        while new_body and new_body[-1].strip() == "":
            trailing_blanks.insert(0, new_body.pop())

        for key_lower, entries in sec_overrides.items():
            if key_lower not in remaining_keys:
                continue
            if (sec_lower, key_lower) in MULTI_VALUE_REPLACE_KEYS:
                for _, entry_text in entries:
                    new_body.append(entry_text + eol)
            else:
                _, entry_text = entries[-1]
                new_body.append(entry_text + eol)

        new_body.extend(trailing_blanks)

    return new_body


def merge_server_packages(
    sections: List[Tuple[str, List[str]]],
    packages: List[str],
    eol: str,
) -> List[Tuple[str, List[str]]]:
    cleaned: List[str] = []
    seen_input = set()
    for pkg in packages:
        p = pkg.strip()
        if not p or p.startswith("#") or p.startswith(";"):
            continue
        pl = p.lower()
        if pl not in seen_input:
            cleaned.append(p)
            seen_input.add(pl)

    if not cleaned:
        return sections

    target_idx = None
    for idx, (name, _) in enumerate(sections):
        if name.lower() == "engine.gameengine":
            target_idx = idx
            break

    if target_idx is None:
        if sections and sections[-1][1] and sections[-1][1][-1].strip() != "":
            sections[-1][1].append(eol)
        body = [f"ServerPackages={p}{eol}" for p in cleaned]
        sections.append(("Engine.GameEngine", body))
        return sections

    name, body = sections[target_idx]
    existing_pkgs = set()
    for line in body:
        km = KV_RE.match(line)
        if km and km.group(1).strip().lower() == "serverpackages":
            existing_pkgs.add(km.group(2).strip().lower())

    missing = [p for p in cleaned if p.lower() not in existing_pkgs]
    if not missing:
        return sections

    trailing_blanks: List[str] = []
    while body and body[-1].strip() == "":
        trailing_blanks.insert(0, body.pop())

    # Insert right after the last existing ServerPackages= line if present
    last_sp_idx = -1
    for i, line in enumerate(body):
        km = KV_RE.match(line)
        if km and km.group(1).strip().lower() == "serverpackages":
            last_sp_idx = i

    add_lines = [f"ServerPackages={p}{eol}" for p in missing]
    if last_sp_idx >= 0:
        body = body[: last_sp_idx + 1] + add_lines + body[last_sp_idx + 1 :]
    else:
        body.extend(add_lines)

    body.extend(trailing_blanks)
    sections[target_idx] = (name, body)
    return sections


def atomic_write(path: str, content: str) -> None:
    target_dir = os.path.dirname(os.path.abspath(path))
    os.makedirs(target_dir, exist_ok=True)
    fd, tmp_path = tempfile.mkstemp(prefix=".ut2004-ini-", dir=target_dir)
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="") as f:
            f.write(content)
        os.replace(tmp_path, path)
    except Exception:
        if os.path.exists(tmp_path):
            os.unlink(tmp_path)
        raise


def main() -> int:
    parser = argparse.ArgumentParser(description="Merge UT2004 INI overrides cleanly.")
    parser.add_argument("--base", required=True, help="Base UT2004.ini or Default.ini path")
    parser.add_argument("--overrides", required=True, help="Overrides INI path")
    parser.add_argument("--output", required=True, help="Output INI path")
    parser.add_argument(
        "--server-packages-file",
        default="",
        help="Optional newline-delimited file of custom ServerPackages to ensure exist",
    )
    parser.add_argument(
        "--add-server-package",
        action="append",
        default=[],
        help="Optional extra ServerPackage name (repeatable)",
    )
    args = parser.parse_args()

    with open(args.base, "r", encoding="latin-1", newline="") as f:
        base_text = f.read()
    eol = detect_newline(base_text)
    base_lines = base_text.splitlines(keepends=True)
    if base_lines and not base_lines[-1].endswith(("\n", "\r")):
        base_lines[-1] = base_lines[-1] + eol

    with open(args.overrides, "r", encoding="utf-8", newline="") as f:
        override_lines = f.read().splitlines()

    preamble, sections = parse_ini_sections(base_lines)
    overrides = parse_overrides(override_lines)

    # Map lowercase section name -> index for case-insensitive lookup
    section_index: Dict[str, int] = {name.lower(): idx for idx, (name, _) in enumerate(sections)}

    for ov_sec_name, sec_overrides in overrides.items():
        ov_key = ov_sec_name.lower()
        if ov_key in section_index:
            idx = section_index[ov_key]
            orig_name, body = sections[idx]
            sections[idx] = (orig_name, apply_section_overrides(orig_name, body, sec_overrides, eol))
        else:
            if sections and sections[-1][1] and sections[-1][1][-1].strip() != "":
                sections[-1][1].append(eol)
            elif not sections and preamble and preamble[-1].strip() != "":
                preamble.append(eol)
            new_body = apply_section_overrides(ov_sec_name, [], sec_overrides, eol)
            new_body.append(eol)
            sections.append((ov_sec_name, new_body))
            section_index[ov_key] = len(sections) - 1

    extra_packages: List[str] = list(args.add_server_package)
    if args.server_packages_file and os.path.isfile(args.server_packages_file):
        with open(args.server_packages_file, "r", encoding="utf-8") as f:
            extra_packages.extend(f.read().splitlines())

    sections = merge_server_packages(sections, extra_packages, eol)

    out_parts: List[str] = list(preamble)
    for name, body in sections:
        out_parts.append(f"[{name}]{eol}")
        out_parts.extend(body)

    atomic_write(args.output, "".join(out_parts))
    return 0


if __name__ == "__main__":
    sys.exit(main())
