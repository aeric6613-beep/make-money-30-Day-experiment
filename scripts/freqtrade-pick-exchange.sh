#!/usr/bin/env bash
# Print the first exchange this machine can actually trade against, for CI.
#
# GitHub runners are US-hosted and several venues geo-block US IPs (OKX may, Binance
# answers 451). Reachability of a homepage proves nothing, so each candidate is
# probed through the same ccxt the engine uses: load markets and fetch recent
# candles for the pair. The first success is printed on stdout; per-candidate
# failures go to stderr for triage.
#
# Usage:
#   bash scripts/freqtrade-pick-exchange.sh            # auto: first usable candidate
#   EXCHANGE=kraken bash scripts/freqtrade-pick-exchange.sh   # probe one exchange
#   CANDIDATES="okx kraken" bash scripts/freqtrade-pick-exchange.sh
#
# Exit codes: 0 (prints exchange id), 1 (none usable).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FT_PY="$ROOT/.venv-freqtrade/bin/python"
PAIR="${PAIR:-BTC/USDT}"
CANDIDATES="${CANDIDATES:-okx kraken bybit gateio kucoin coinbase}"

# An explicit EXCHANGE pins the probe to one venue (used by the repo variable).
if [[ -n "${EXCHANGE:-}" ]]; then
  CANDIDATES="$EXCHANGE"
fi

[[ -x "$FT_PY" ]] || { echo "error: $FT_PY not found. Run scripts/fetch-freqtrade.sh --install" >&2; exit 1; }

probe() {
  "$FT_PY" - "$1" "$PAIR" <<'PY'
import sys

import ccxt

exchange_id, pair = sys.argv[1], sys.argv[2]
try:
    exchange = getattr(ccxt, exchange_id)({"enableRateLimit": True, "timeout": 15000})
    exchange.load_markets()
    if pair not in exchange.markets:
        raise RuntimeError(f"{pair} not listed")
    candles = exchange.fetch_ohlcv(pair, "5m", limit=5)
    if not candles:
        raise RuntimeError("no candles returned")
    print(f"{exchange_id}: ok, {len(candles)} candles for {pair}", file=sys.stderr)
except Exception as exc:  # noqa: BLE001 - any failure means "unusable here"
    print(f"{exchange_id}: {type(exc).__name__}: {exc}", file=sys.stderr)
    raise SystemExit(1)
PY
}

for exchange in $CANDIDATES; do
  if probe "$exchange"; then
    echo "$exchange"
    exit 0
  fi
  echo "exchange $exchange unusable, trying next" >&2
done

echo "error: no usable exchange among: $CANDIDATES" >&2
exit 1
