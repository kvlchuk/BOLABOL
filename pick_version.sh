#!/bin/zsh
# Picks the newest tag of a GitHub repo whose Package.swift tools-version is <= 6.0.
# Usage: ./pick_version.sh apple/mlx-swift [max_count]
set -u
repo="$1"
max="${2:-15}"
tags=$(curl -s "https://api.github.com/repos/$repo/tags?per_page=100" | python3 -c "
import sys,json
try:
    print(' '.join(t['name'] for t in json.load(sys.stdin)))
except Exception:
    print('')
")
for t in ${=tags}; do
  # skip prerelease-ish tags
  case "$t" in *beta*|*alpha*|*rc*) continue;; esac
  tv=$(curl -s "https://raw.githubusercontent.com/$repo/$t/Package.swift" | head -1 | grep -oE '[0-9]+\.[0-9]+')
  [[ -z "$tv" ]] && continue
  major=${tv%%.*}; minor=${tv##*.}
  if (( major == 6 && minor <= 0 )) || (( major < 6 )); then
    echo "$t (tools $tv)"
    (( max -= 1 ))
    (( max <= 0 )) && break
  fi
done
