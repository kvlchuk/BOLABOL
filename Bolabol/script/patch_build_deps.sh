#!/bin/zsh
# Правки зависимостей под сборку без Xcode (Command Line Tools +tuлчейн с swift.org):
#  1. ArgmaxCore (WhisperKit) использует MLMultiArrayDataType.int8, который есть только
#     в SDK macOS 26+. Без Xcode берётся SDK из CLT, поэтому ветка отключается флагом.
# Скрипт идемпотентен: повторный запуск ничего не ломает.
set -u

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CHECKOUTS="$ROOT_DIR/.build/checkouts"

patch_argmax() {
  local file="$CHECKOUTS/argmax-oss-swift/Sources/ArgmaxCore/MLMultiArrayExtensions.swift"
  [[ -f "$file" ]] || return 0
  if grep -q "BOLABOL_SDK_HAS_INT8" "$file"; then
    echo "argmax-oss-swift: уже пропатчен"
    return 0
  fi
  python3 - "$file" <<'PY'
import sys
path = sys.argv[1]
text = open(path).read()
old = "            #if compiler(>=6.2)\n            case .int8:"
new = "            #if compiler(>=6.2) && BOLABOL_SDK_HAS_INT8\n            case .int8:"
if old not in text:
    print("argmax-oss-swift: паттерн не найден (возможно, уже обновился)")
    sys.exit(0)
open(path, "w").write(text.replace(old, new, 1))
print("argmax-oss-swift: пропатчен (ветка .int8 отключена)")
PY
}

chmod -R u+w "$CHECKOUTS/argmax-oss-swift/Sources" 2>/dev/null || true
patch_argmax
