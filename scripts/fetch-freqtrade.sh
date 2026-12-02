#!/usr/bin/env bash
# Materialise the exact freqtrade source pinned in vendor/freqtrade.pin.
#
# Anyone (human or agent) can recreate the vendored engine with:
#   bash scripts/fetch-freqtrade.sh            # source only
#   bash scripts/fetch-freqtrade.sh --install  # source + .venv-freqtrade
#
# The source tree stays out of git (GPL-3.0, see vendor/VENDORING.md); the pin is
# the reproducible part. Fetching by commit SHA needs no tag or branch name, so the
# checkout is identical even after upstream moves on.
#
# Env overrides: DEST (checkout location), default vendor/freqtrade.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PIN="$ROOT/vendor/freqtrade.pin"
DEST="${DEST:-$ROOT/vendor/freqtrade}"
INSTALL=0
[[ "${1:-}" == "--install" ]] && INSTALL=1

REPO="$(sed -n 's/^REPO=//p' "$PIN")"
COMMIT="$(sed -n 's/^COMMIT=//p' "$PIN")"
if [[ -z "$REPO" || -z "$COMMIT" ]]; then
  echo "error: could not read REPO/COMMIT from $PIN" >&2
  exit 1
fi

if [[ -d "$DEST/.git" ]]; then
  CURRENT="$(git -C "$DEST" rev-parse HEAD)"
  if [[ "$CURRENT" == "$COMMIT" ]]; then
    echo "source already at pinned commit ${COMMIT:0:12}"
  else
    echo "pin: $DEST ${CURRENT:0:12} -> ${COMMIT:0:12}"
    git -C "$DEST" fetch --depth 1 origin "$COMMIT"
    git -C "$DEST" -c advice.detachedHead=false checkout --detach FETCH_HEAD
  fi
elif [[ -e "$DEST" ]]; then
  echo "error: $DEST exists but is not a git checkout. Remove it, then re-run." >&2
  exit 1
else
  mkdir -p "$(dirname "$DEST")"
  echo "clone: $REPO @ ${COMMIT:0:12}"
  git init -q "$DEST"
  git -C "$DEST" remote add origin "$REPO"
  git -C "$DEST" fetch --depth 1 origin "$COMMIT"
  git -C "$DEST" -c advice.detachedHead=false checkout -q --detach FETCH_HEAD
fi

if [[ "$INSTALL" -eq 1 ]]; then
  echo "install: $ROOT/.venv-freqtrade"
  python3 -m venv "$ROOT/.venv-freqtrade"
  "$ROOT/.venv-freqtrade/bin/pip" install -q -U pip wheel
  "$ROOT/.venv-freqtrade/bin/pip" install -e "$DEST"
  "$ROOT/.venv-freqtrade/bin/freqtrade" --version | grep -i 'Freqtrade Version'
fi

echo "ok: $(git -C "$DEST" rev-parse HEAD)"
