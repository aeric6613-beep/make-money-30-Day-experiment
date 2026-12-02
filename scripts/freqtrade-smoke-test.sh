#!/usr/bin/env bash
# Smoke test for the vendored freqtrade engine.
#
# Downloads real OHLCV from a reachable exchange (Binance is geo-blocked on this
# host, Kraken's ccxt adapter serves no historic klines here) and backtests the
# bundled SampleStrategy against it, so we know the engine, its indicator stack
# (TA-Lib / ft-pandas-ta) and its data layer actually run on this machine.
#
# Prerequisites:
#   bash scripts/fetch-freqtrade.sh          # materialise vendor/freqtrade
#   python3 -m venv .venv-freqtrade
#   .venv-freqtrade/bin/pip install -e vendor/freqtrade
#
# Usage: bash scripts/freqtrade-smoke-test.sh
# Env overrides: EXCHANGE PAIR TIMEFRAME TIMERANGE
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FT="$ROOT/.venv-freqtrade/bin/freqtrade"
USERDIR="$ROOT/var/freqtrade"
EXCHANGE="${EXCHANGE:-okx}"
PAIR="${PAIR:-BTC/USDT}"
TIMEFRAME="${TIMEFRAME:-1h}"
TIMERANGE="${TIMERANGE:-20260601-20261201}"

if [[ ! -x "$FT" ]]; then
  echo "error: $FT not found. Create the venv and install vendor/freqtrade first." >&2
  exit 1
fi
if [[ ! -f "$ROOT/vendor/freqtrade/pyproject.toml" ]]; then
  echo "error: vendor/freqtrade missing. Run scripts/fetch-freqtrade.sh first." >&2
  exit 1
fi

mkdir -p "$USERDIR/strategies" "$USERDIR/data"
echo "freqtrade: $("$FT" --version | grep -i 'Freqtrade Version' || "$FT" --version)"

# Always regenerate: the file is scratch state derived from the env overrides.
cat > "$USERDIR/config_smoke.json" <<JSON
{
  "max_open_trades": 3,
  "stake_currency": "USDT",
  "stake_amount": 100,
  "dry_run": true,
  "dry_run_wallet": 1000,
  "timeframe": "$TIMEFRAME",
  "exchange": {
    "name": "$EXCHANGE",
    "key": "",
    "secret": "",
    "pair_whitelist": ["$PAIR"],
    "pair_blacklist": []
  },
  "pairlists": [{ "method": "StaticPairList" }],
  "entry_pricing": {
    "price_side": "same",
    "use_order_book": true,
    "order_book_top": 1,
    "price_last_balance": 0.0,
    "check_depth_of_market": { "enabled": false, "bids_to_ask_delta": 1 }
  },
  "exit_pricing": {
    "price_side": "same",
    "use_order_book": true,
    "order_book_top": 1,
    "price_last_balance": 0.0
  },
  "unfilledtimeout": { "entry": 10, "exit": 10, "unit": "minutes" },
  "dataformat_ohlcv": "feather",
  "dataformat_trades": "feather"
}
JSON

# The bundled sample strategy is a loadable IStrategy with indicators and buy/sell logic.
cp -f "$ROOT/vendor/freqtrade/freqtrade/templates/sample_strategy.py" \
      "$USERDIR/strategies/SampleStrategy.py"

echo "--- download-data $EXCHANGE $PAIR $TIMEFRAME $TIMERANGE ---"
"$FT" download-data \
  --userdir "$USERDIR" \
  --config "$USERDIR/config_smoke.json" \
  --timeframes "$TIMEFRAME" \
  --timerange "$TIMERANGE" \
  --erase

echo "--- backtesting SampleStrategy $TIMERANGE ---"
"$FT" backtesting \
  --userdir "$USERDIR" \
  --config "$USERDIR/config_smoke.json" \
  --strategy SampleStrategy \
  --timerange "$TIMERANGE" \
  --cache none
