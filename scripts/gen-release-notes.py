#!/usr/bin/env python3
"""
Generate structured GitHub Release Notes for PinClip from:
  1. Optional curated highlights in `docs/releases/<tag>.md`
  2. Categorized Conventional Commits between the previous `v*` tag and `<tag>`
     (or recent commits since branch divergence / repo start if this is the first tag)
  3. Asset download guide & Full Changelog compare link

Usage:
  python3 scripts/gen-release-notes.py --tag v0.2.0 --repo huaweikai/PinClip --output release-notes.md
"""

from __future__ import annotations

import argparse
import pathlib
import re
import subprocess
import sys
from collections import OrderedDict

ROOT = pathlib.Path(__file__).resolve().parent.parent
RELEASES_DIR = ROOT / "docs" / "releases"

CONVENTIONAL_RE = re.compile(
    r"^(?P<type>[a-zA-Z]+)(?:\((?P<scope>[^)]+)\))?(?P<breaking>!)?:\s*(?P<subject>.+)$"
)

CATEGORY_DEFS: list[tuple[str, str, set[str]]] = [
    ("feat", "✨ Features / 新特性", {"feat"}),
    ("perf", "⚡ Performance / 性能优化", {"perf"}),
    ("fix", "🐛 Bug Fixes / 问题修复", {"fix"}),
    ("style", "🎨 UI & Refactor / 界面与重构", {"style", "refactor"}),
    ("build", "🔧 Build, CI & Docs / 构建与文档", {"ci", "build", "chore", "docs", "test"}),
    ("other", "📦 Other Changes / 其他变更", set()),
]


def run_git(*args: str) -> str:
    proc = subprocess.run(
        ["git", *args],
        cwd=ROOT,
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        return ""
    return proc.stdout.strip()


def resolve_ref(tag: str) -> str:
    """Returns the git ref to inspect (`tag` if it exists locally, otherwise HEAD)."""
    if run_git("rev-parse", "--verify", "--quiet", f"refs/tags/{tag}"):
        return tag
    if run_git("rev-parse", "--verify", "--quiet", tag):
        return tag
    return "HEAD"


def find_previous_tag(current_tag: str, target_ref: str) -> str | None:
    """Finds the nearest ancestor `v*` tag strictly before `target_ref`."""
    # Prefer `git describe` on parent commit so branch topology is respected.
    prev = run_git(
        "describe",
        "--tags",
        "--abbrev=0",
        "--match",
        "v*",
        f"{target_ref}^",
    )
    if prev and prev != current_tag:
        return prev

    # Fallback: version-sorted tags excluding current_tag
    all_tags = [
        t.strip()
        for t in run_git("tag", "-l", "v*", "--sort=-v:refname").splitlines()
        if t.strip() and t.strip() != current_tag
    ]
    return all_tags[0] if all_tags else None


def collect_commits(prev_tag: str | None, target_ref: str) -> list[tuple[str, str, str]]:
    """Returns [(full_sha, short_sha, subject)] in reverse chronological order."""
    rev_range = f"{prev_tag}..{target_ref}" if prev_tag else target_ref
    raw = run_git("log", "--no-merges", "--pretty=format:%H%x1f%h%x1f%s", rev_range)
    commits: list[tuple[str, str, str]] = []
    for line in raw.splitlines():
        parts = line.split("\x1f")
        if len(parts) != 3:
            continue
        full_sha, short_sha, subject = parts[0].strip(), parts[1].strip(), parts[2].strip()
        if not full_sha or not subject:
            continue
        commits.append((full_sha, short_sha, subject))
    return commits


def categorize_commits(
    commits: list[tuple[str, str, str]],
    repo: str,
) -> OrderedDict[str, list[str]]:
    buckets: OrderedDict[str, list[str]] = OrderedDict(
        (title, []) for _, title, _ in CATEGORY_DEFS
    )
    type_to_title: dict[str, str] = {}
    fallback_title = CATEGORY_DEFS[-1][1]
    for _, title, types in CATEGORY_DEFS:
        for t in types:
            type_to_title[t] = title

    for full_sha, short_sha, subject in commits:
        commit_link = f"[`{short_sha}`](https://github.com/{repo}/commit/{full_sha})"
        m = CONVENTIONAL_RE.match(subject)
        if m:
            ctype = m.group("type").lower()
            scope = m.group("scope")
            breaking = " **[BREAKING]**" if m.group("breaking") else ""
            desc = m.group("subject").strip()
            title = type_to_title.get(ctype, fallback_title)
            if scope:
                entry = f"- **{scope}**:{breaking} {desc} ({commit_link})"
            else:
                entry = f"-{breaking} {desc} ({commit_link})"
        else:
            title = fallback_title
            entry = f"- {subject} ({commit_link})"
        buckets[title].append(entry)

    return buckets


def build_release_notes(tag: str, repo: str) -> str:
    clean_tag = tag.strip()
    version = clean_tag.lstrip("vV")
    target_ref = resolve_ref(clean_tag)
    prev_tag = find_previous_tag(clean_tag, target_ref)
    commits = collect_commits(prev_tag, target_ref)
    buckets = categorize_commits(commits, repo)

    sections: list[str] = []

    # 1. Optional curated release highlights (`docs/releases/<tag>.md`)
    curated_path = RELEASES_DIR / f"{clean_tag}.md"
    if curated_path.exists():
        curated = curated_path.read_text(encoding="utf-8").strip()
        if curated:
            sections.append(curated)

    # 2. Download guide
    sections.append(
        "\n".join(
            [
                "## 📦 Downloads / 安装包说明",
                "",
                "| Platform | File | Notes |",
                "|---|---|---|",
                f"| **macOS (Apple Silicon & Intel · Full)** | `PinClip-{version}-macos-universal.dmg` | macOS 13.0+ Universal Binary (arm64 + x86_64), bundles `ocr-ppocr` & `privacy-ner` packs / 完整版（内置 OCR 与隐私增强能力包） |",
                f"| **macOS (Apple Silicon & Intel · Lite)** | `PinClip-{version}-macos-universal-lite.dmg` | ~17 MB macOS 13.0+ Universal Binary without bundled packs (import optional packs below as needed) / 轻量版，可按需导入下方能力包 |",
                f"| **Windows x64 (Installer)** | `PinClip-{version}-windows-x64-setup.exe` | Self-contained installer with bundled capability packs / 一键安装（内置运行时与全部能力包） |",
                f"| **Windows x64 (Portable)** | `PinClip-{version}-windows-x64.zip` | Self-contained portable archive with bundled capability packs / 解压即用（内置运行时与全部能力包） |",
                f"| **Windows x64 (Lite)** | `PinClip-{version}-windows-x64-lite.exe` | ~7 MB single-file EXE (requires .NET 10 Desktop Runtime; import optional packs below as needed) / 轻量单文件版，可按需导入下方能力包 |",
                f"| **Capability Pack · Local OCR (Win)** | `pinclip-ocr-ppocr-{version}-windows-x64.zip` | Optional PP-OCRv5 Mobile ONNX pack for Windows Lite / Windows Lite 本地高精度 OCR 能力包 |",
                f"| **Capability Pack · Local OCR (macOS)** | `pinclip-ocr-ppocr-{version}-macos-universal.zip` | Optional PP-OCRv5 Mobile ONNX pack for macOS / macOS 本地高精度 OCR 能力包 |",
                f"| **Capability Pack · Privacy NER (Win)** | `pinclip-privacy-ner-{version}-windows-x64.zip` | Optional AstrLink Guard int8 PII NER pack for Windows Lite / Windows Lite 隐私识别增强能力包 |",
                f"| **Capability Pack · Privacy NER (macOS)** | `pinclip-privacy-ner-{version}-macos-universal.zip` | Optional AstrLink Guard int8 PII NER pack for macOS / macOS 隐私识别增强能力包 |",
                "| **Checksums** | `SHA256SUMS.txt` | SHA-256 verification checksums |",
            ]
        )
    )

    # 3. Categorized Commit Log
    commit_lines: list[str] = []
    if commits:
        range_label = f"`{prev_tag}..{clean_tag}`" if prev_tag else f"`{clean_tag}`"
        commit_lines.append(f"## 📝 Commit Log / 提交记录 ({len(commits)} commits · {range_label})")
        commit_lines.append("")
        for title, items in buckets.items():
            if not items:
                continue
            commit_lines.append(f"### {title}")
            commit_lines.append("")
            commit_lines.extend(items)
            commit_lines.append("")
    else:
        commit_lines.append("## 📝 Commit Log / 提交记录")
        commit_lines.append("")
        commit_lines.append("_No new commits found in range._")
        commit_lines.append("")

    # 4. Full Changelog compare link
    if prev_tag:
        compare_url = f"https://github.com/{repo}/compare/{prev_tag}...{clean_tag}"
        commit_lines.append(f"**Full Changelog**: [{prev_tag}...{clean_tag}]({compare_url})")
    else:
        commits_url = f"https://github.com/{repo}/commits/{clean_tag}"
        commit_lines.append(f"**Full Commit History**: [{clean_tag}]({commits_url})")

    sections.append("\n".join(commit_lines).strip())
    return "\n\n---\n\n".join(sections) + "\n"


def main() -> int:
    parser = argparse.ArgumentParser(description="Generate PinClip GitHub Release Notes")
    parser.add_argument("--tag", required=True, help="Release tag name (e.g. v0.2.0)")
    parser.add_argument("--repo", default="huaweikai/PinClip", help="GitHub owner/repo")
    parser.add_argument("--output", help="Output Markdown file path (prints to stdout if omitted)")
    args = parser.parse_args()

    notes = build_release_notes(tag=args.tag, repo=args.repo)
    if args.output:
        out_path = pathlib.Path(args.output)
        out_path.parent.mkdir(parents=True, exist_ok=True)
        out_path.write_text(notes, encoding="utf-8")
        print(f"[gen-release-notes] wrote {len(notes)} bytes to {out_path}")
    else:
        sys.stdout.write(notes)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
