#!/bin/sh
# Run every smoke test, or just the ones given. NVIM selects the binary.
#
# The trailing cquit matters: a test that errors before h.finish() would
# otherwise leave Neovim idling until the timeout, hiding the real error.
cd "$(dirname "$0")/.." || exit 1
[ $# -gt 0 ] || set -- tests/smoke_*.lua
failed=0
for f in "$@"; do
  echo "=== $f ==="
  timeout 30 "${NVIM:-nvim}" --headless -u NONE -c "luafile $f" -c "cquit 1" 2>&1 || {
    echo "FAILED: $f"
    failed=1
  }
  echo
done
exit $failed
