#!/usr/bin/env bash
# Removes top-level `#Preview { ... }` blocks from the app sources.
#
# Why: the #Preview macro ships with the Xcode SDK (PreviewsMacros plugin).
# Building with the open-source toolchain + Command Line Tools SDK only has no
# such plugin, so every #Preview fails to expand. Previews are an editor-only
# convenience; stripping them keeps `swift build` working. Idempotent.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

python3 - "$ROOT_DIR/Sources" <<'PY'
import pathlib
import sys

root = pathlib.Path(sys.argv[1])
changed = []

for path in sorted(root.rglob("*.swift")):
    lines = path.read_text(encoding="utf-8").splitlines(keepends=True)
    out = []
    index = 0
    modified = False
    while index < len(lines):
        line = lines[index]
        if line.startswith("#Preview"):
            modified = True
            index += 1
            # Skip until the block's closing brace at column zero.
            while index < len(lines) and lines[index].rstrip("\n") != "}":
                index += 1
            index += 1  # consume the closing brace
            # Drop a single blank line that used to separate the block.
            if out and out[-1].strip() == "":
                out.pop()
            continue
        out.append(line)
        index += 1
    if modified:
        path.write_text("".join(out), encoding="utf-8")
        changed.append(str(path.relative_to(root)))

if changed:
    print("Stripped #Preview from:")
    for name in changed:
        print(f"  {name}")
else:
    print("No #Preview blocks found.")
PY