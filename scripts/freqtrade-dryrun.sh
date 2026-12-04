#!/usr/bin/env bash
# Dry-run trading harness for the vendored freqtrade engine.
#
# Runs the real bot loop (exchange REST/WS, candle processing, strategy, order
# simulation, sqlite persistence) with dry_run=true against live public market data.
# No exchange account or real funds are involved: freqtrade simulates fills against
# its dry-run wallet.
#
# Usage:
#   bash scripts/freqtrade-dryrun.sh verify [secs]  # forced entry, assert sqlite row (gate)
#   bash scripts/freqtrade-dryrun.sh verify-exit [secs]  # same gate, but closed by the ROI exit
#   bash scripts/freqtrade-dryrun.sh verify-any [secs]  # verify, falling through candidates
#   bash scripts/freqtrade-dryrun.sh verify-stoploss  # offline backtest: fixed candles must hit the stop
#   bash scripts/freqtrade-dryrun.sh summary        # markdown: how the last verify-any went
#   bash scripts/freqtrade-dryrun.sh self-test      # fast gate self-test (no engine, no network)
#   bash scripts/freqtrade-dryrun.sh start          # background (setsid, survives the shell)
#   bash scripts/freqtrade-dryrun.sh status         # pid, uptime, heartbeats, trades, log tail
#   bash scripts/freqtrade-dryrun.sh logs           # follow the log
#   bash scripts/freqtrade-dryrun.sh stop           # graceful SIGINT, then wait
#   bash scripts/freqtrade-dryrun.sh reset          # stop + wipe dry-run state
#   bash scripts/freqtrade-dryrun.sh run [secs]     # start, watch, report, stop
#
#   bash scripts/freqtrade-dryrun.sh live         # LIVE (real funds); needs CONFIRM_LIVE=1
#   bash scripts/freqtrade-dryrun.sh live-status  # live mode: pid, heartbeats, trades, log tail
#   bash scripts/freqtrade-dryrun.sh live-stop    # graceful SIGINT for the live bot
#
# `verify` closes the trade with an exit signal; `verify-exit` (and verify-any, after
# its forced gate passes) closes it through freqtrade's own ROI rule instead, so a
# broken normal exit cannot hide behind the forced-exit path.
#
# `verify-stoploss` is the offline counterpart and is deliberately separate from the
# live gate: it backtests StopLossExitStrategy over a committed candle fixture, where
# the adverse move is guaranteed, so the stop-loss exit is deterministic instead of
# waiting for live prices to trade through the stop (they are not guaranteed to).
#
# --force-entry may be added to start/run to use the forced-entry strategy.
#
# `live` is the opposite of everything above and shares no state with it: its own
# userdir (var/freqtrade-live), config, log, pidfile and sqlite DB, so no dry-run gate
# can read it and `reset` cannot delete a real trade. It starts only with CONFIRM_LIVE=1,
# with exchange credentials in FREQTRADE__EXCHANGE__KEY / FREQTRADE__EXCHANGE__SECRET
# (never in a file) and with LIVE_STRATEGY naming a strategy placed in the live userdir.
# The harness fixtures are refused there: they enter and exit continuously. It also
# refuses to start when stake_amount * max_open_trades * leverage exceeds
# LIVE_MAX_EXPOSURE (USDT, default 100), so the size of the bet is chosen on purpose
# instead of inherited. Live is pinned to spot, so leverage is 1: the engine reads
# leverage from the strategy alone (in futures mode only), which a shell harness cannot
# bound, so any declared leverage above 1 is refused instead of assumed. It also refuses
# FREQTRADE__STAKE_AMOUNT / FREQTRADE__MAX_OPEN_TRADES: the engine merges those over the
# generated config, which would replace the numbers the cap was checked against. For the
# same reason it refuses FREQTRADE__DRY_RUN, which would turn a verified live start into a
# simulation that looks like one.
#
# Exit codes: 0 healthy; 1 startup failure, early exit, logged error or missing
# trade (verify); 2 bad usage; 3 verify-any where every candidate was rejected by
# the ccxt probe, so the gate never ran (geo-block or outage, not a regression).
#
# Env overrides: EXCHANGE PAIR TIMEFRAME STAKE_AMOUNT DRY_RUN_WALLET MAX_OPEN_TRADES
#                READY_TIMEOUT FORCE_ENTRY CANDIDATES VERIFY_ANY_BUDGET
#                CONFIRM_LIVE LIVE_STRATEGY LIVE_USERDIR LIVE_MAX_EXPOSURE (live only)
#
# Prerequisites: bash scripts/fetch-freqtrade.sh --install
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FT="$ROOT/.venv-freqtrade/bin/freqtrade"
FT_PY="$ROOT/.venv-freqtrade/bin/python"
USERDIR="$ROOT/var/freqtrade-dryrun"
CONFIG="$USERDIR/config_dryrun.json"
PIDFILE="$USERDIR/freqtrade.pid"
LOG="$USERDIR/logs/dryrun.log"
DB="$USERDIR/tradesv3.dryrun.sqlite"
ATTEMPTS="$USERDIR/logs/attempts"
RESULTS="$ATTEMPTS/results.tsv"

# Live mode: real funds, and deliberately a completely separate state tree. Nothing in
# the dry-run or backtest paths reads these, and set_live_paths is only called from the
# live subcommands.
LIVE_USERDIR="${LIVE_USERDIR:-$ROOT/var/freqtrade-live}"
LIVE_STRATEGY="${LIVE_STRATEGY:-}"
# Hard ceiling on the capital the live bot may commit at once: stake_amount times
# max_open_trades. Deliberately below the dry-run defaults (100 x 3 = 300 USDT), so
# going live at size is an explicit decision rather than an inherited default.
LIVE_MAX_EXPOSURE="${LIVE_MAX_EXPOSURE:-100}"
# Leverage factor in that product. It exists so the cap arithmetic names the factor
# rather than quietly assuming 1: the engine takes leverage from the strategy's
# leverage() callback and clamps it only to the exchange maximum, and only outside spot
# mode, so a harness ceiling can only be "spot". leverage_guard refuses the rest.
LIVE_MAX_LEVERAGE="${LIVE_MAX_LEVERAGE:-1}"
# Harness fixtures. ForceEntry/RoiExit exist to force an exit inside a 90s gate window,
# StopLossExit sits still until a stop is hit and SampleStrategy is a code example, so
# none of them may ever be started with real funds.
HARNESS_STRATEGIES="ForceEntryStrategy RoiExitStrategy StopLossExitStrategy SampleStrategy"

# Offline stop-loss gate: a backtest over committed candles, no live data and no bot
# loop. Kept in its own scratch dir so it can never touch the live harness state.
BT_USERDIR="$ROOT/var/freqtrade-backtest"
BT_CONFIG="$BT_USERDIR/config_backtest.json"
BT_LOG="$BT_USERDIR/logs/backtest.log"
BT_RESULTS="$BT_USERDIR/backtest_results"
BT_STRATEGY="StopLossExitStrategy"
BT_FIXTURE="$ROOT/scripts/backtest-fixtures/btc_usdt_5m.json"
BT_TIMERANGE="20240101-20240102"
# Market metadata still comes from ccxt even when every candle is local, so a
# geo-blocked venue is retried rather than mistaken for a stop-loss regression.
BT_VENUES="${BT_VENUES:-okx kraken coinbase}"

EXCHANGE_ENV="${EXCHANGE:-}"
EXCHANGE="${EXCHANGE:-okx}"
PAIR="${PAIR:-BTC/USDT}"
TIMEFRAME="${TIMEFRAME:-5m}"
STAKE_AMOUNT="${STAKE_AMOUNT:-100}"
DRY_RUN_WALLET="${DRY_RUN_WALLET:-1000}"
MAX_OPEN_TRADES="${MAX_OPEN_TRADES:-3}"
READY_TIMEOUT="${READY_TIMEOUT:-90}"
FORCE_ENTRY="${FORCE_ENTRY:-0}"
# forced = the strategy signals the exit; roi = freqtrade's ROI rule must close it.
# Set by `verify-exit` and by verify-any's second gate; empty elsewhere.
EXIT_MODE="${EXIT_MODE:-}"
# Whole-invocation wall-clock allowance for verify-any, all candidates together. A
# slow or stalling runner then fails on our own terms with a message that names the
# venues it never reached, instead of being killed at the CI job timeout with no
# useful verdict.
VERIFY_ANY_BUDGET="${VERIFY_ANY_BUDGET:-720}"
# Never start an attempt with less wall clock than this left: a truncated verify
# just reports a misleading entry/exit failure.
MIN_VERIFY_SLICE="${MIN_VERIFY_SLICE:-30}"
STOP_ON_EXIT=0
# Which config write_config emits. "dry" for every command except the live subcommands,
# where set_live_paths flips it in the same call that retargets the paths, so the config
# can never disagree with the state tree about whether real funds are at stake.
HARNESS_MODE=dry

die() { echo "error: $*" >&2; exit 1; }

usage() { sed -n '2,/^set -euo pipefail/p' "${BASH_SOURCE[0]}" | sed -e '$d' -e 's/^# \{0,1\}//'; }

require_engine() {
  [[ -x "$FT" ]] || die "$FT not found. Run: bash scripts/fetch-freqtrade.sh --install"
  [[ -f "$ROOT/vendor/freqtrade/pyproject.toml" ]] || die "vendor/freqtrade missing. Run scripts/fetch-freqtrade.sh"
}

strategy_name() {
  if [[ "$EXIT_MODE" == "roi" ]]; then
    echo "RoiExitStrategy"
  elif [[ "$FORCE_ENTRY" == "1" ]]; then
    echo "ForceEntryStrategy"
  else
    echo "SampleStrategy"
  fi
}

# The exit path a gate run must observe, checked against sqlite: the forced path names
# its own exit tag, the ROI path must show freqtrade's ExitType.ROI.
expected_exit() {
  if [[ "$EXIT_MODE" == "roi" ]]; then echo "roi"; else echo "forced_exit"; fi
}

# One writer for both modes. The dry gates and the live bot differ only in the fields
# real funds require: dry_run/dry_run_wallet, the named strategy, and whether the stop is
# an exchange-side order. Sharing everything else means the gates exercise the order
# types, pricing and timeframe the live bot will actually run with.
write_config() {
  local strategy process_only stoploss_on_exchange bot_name mode_lines
  if [[ "$HARNESS_MODE" == "live" ]]; then
    strategy="$LIVE_STRATEGY"
    process_only="true"
    stoploss_on_exchange="true"
    bot_name="freqtrade-live-harness"
    mode_lines="  \"dry_run\": false,
  \"strategy\": \"$strategy\",
  \"trading_mode\": \"spot\","
  else
    strategy="$(strategy_name)"
    if [[ "$FORCE_ENTRY" == "1" || "$EXIT_MODE" == "roi" ]]; then
      process_only="false"
    else
      process_only="true"
    fi
    stoploss_on_exchange="false"
    bot_name="freqtrade-dryrun-harness"
    mode_lines="  \"dry_run\": true,
  \"dry_run_wallet\": $DRY_RUN_WALLET,"
  fi
  mkdir -p "$USERDIR/logs" "$USERDIR/strategies"
  cat > "$CONFIG" <<JSON
{
  "bot_name": "$bot_name",
  "max_open_trades": $MAX_OPEN_TRADES,
  "stake_currency": "USDT",
  "stake_amount": $STAKE_AMOUNT,
$mode_lines
  "timeframe": "$TIMEFRAME",
  "process_only_new_candles": $process_only,
  "initial_state": "running",
  "exchange": {
    "name": "$EXCHANGE",
    "key": "",
    "secret": "",
    "pair_whitelist": ["$PAIR"],
    "pair_blacklist": []
  },
  "pairlists": [{ "method": "StaticPairList" }],
  "entry_pricing": {
    "price_side": "other",
    "use_order_book": true,
    "order_book_top": 1,
    "price_last_balance": 0.0,
    "check_depth_of_market": { "enabled": false, "bids_to_ask_delta": 1 }
  },
  "exit_pricing": {
    "price_side": "other",
    "use_order_book": true,
    "order_book_top": 1,
    "price_last_balance": 0.0
  },
  "unfilledtimeout": { "entry": 10, "exit": 10, "unit": "minutes" },
  "order_types": {
    "entry": "market",
    "exit": "market",
    "stoploss": "market",
    "stoploss_on_exchange": $stoploss_on_exchange,
    "emergency_exit": "market",
    "force_entry": "market",
    "force_exit": "market"
  },
  "internals": { "process_throttle_secs": 5, "heartbeat_interval": 10 },
  "dataformat_ohlcv": "feather",
  "dataformat_trades": "feather"
}
JSON
  # Only the dry gates stage a strategy: they copy a fixture in, while live requires the
  # operator to have placed a real strategy in the userdir already (live_guard).
  if [[ "$HARNESS_MODE" == "live" ]]; then
    return 0
  fi
  if [[ "$EXIT_MODE" == "roi" ]]; then
    cp -f "$ROOT/scripts/strategies/RoiExitStrategy.py" "$USERDIR/strategies/$strategy.py"
  elif [[ "$FORCE_ENTRY" == "1" ]]; then
    cp -f "$ROOT/scripts/strategies/ForceEntryStrategy.py" "$USERDIR/strategies/$strategy.py"
  else
    # Bundled example strategy: real indicators (TA-Lib / ft-pandas-ta) and signals.
    cp -f "$ROOT/vendor/freqtrade/freqtrade/templates/sample_strategy.py" \
          "$USERDIR/strategies/$strategy.py"
  fi
}

# Point the path globals at the live state. Everything the live bot writes lives under
# $LIVE_USERDIR, so the dry-run gates cannot read, truncate or delete it: `reset` and
# every `verify*` command still address var/freqtrade-dryrun only.
set_live_paths() {
  HARNESS_MODE="live"
  USERDIR="$LIVE_USERDIR"
  CONFIG="$USERDIR/config_live.json"
  PIDFILE="$USERDIR/freqtrade-live.pid"
  LOG="$USERDIR/logs/live.log"
  DB="$USERDIR/tradesv3.live.sqlite"
}

# The live-start guard. Pure, and it takes only presence flags rather than credential
# values, so self-test can pin every refusal without an engine, an exchange, real keys
# or a secret ever being passed around. `key_set`/`secret_set`/`strategy_file` are 1/0.
live_guard() {
  local confirm="$1" key_set="$2" secret_set="$3" strategy="$4" strategy_file="$5"
  local harness
  if [[ "$confirm" != "1" ]]; then
    echo "refusing to start live: set CONFIRM_LIVE=1 to place real orders" >&2
    return 1
  fi
  if [[ "$key_set" != "1" || "$secret_set" != "1" ]]; then
    echo "refusing to start live: FREQTRADE__EXCHANGE__KEY and FREQTRADE__EXCHANGE__SECRET" \
      "must both be set in the environment (the harness never writes keys to a file)" >&2
    return 1
  fi
  if [[ -z "$strategy" ]]; then
    echo "refusing to start live: set LIVE_STRATEGY to the strategy the live bot must run" >&2
    return 1
  fi
  for harness in $HARNESS_STRATEGIES; do
    if [[ "$strategy" == "$harness" ]]; then
      echo "refusing to start live: '$strategy' is a harness fixture (it enters and exits" \
        "continuously, or waits for a fixed clock), not a live strategy" >&2
      return 1
    fi
  done
  if [[ "$strategy_file" != "1" ]]; then
    echo "refusing to start live: strategies/$strategy.py not found in $LIVE_USERDIR;" \
      "place the live strategy there first (the harness never copies a fixture into live)" >&2
    return 1
  fi
  return 0
}


# The guards above only bound what the harness is about to write into the config.
# freqtrade deep-merges FREQTRADE__* over that config (Configuration.load_config), so an
# environment variable can replace the very values that were checked: a sizing override
# would let the cap pass on numbers the bot never runs with, and dry_run would turn a
# verified live start into a simulation that still looks like one. Live refuses those
# overrides outright rather than validating values it will not use. Each argument is a raw
# FREQTRADE__* value, empty when unset.
env_override_guard() {
  local size_env="$1" max_open_env="$2" dry_run_env="$3"
  if [[ -n "$size_env" ]]; then
    echo "refusing to start live: FREQTRADE__STAKE_AMOUNT='$size_env' would override the stake" \
      "the exposure cap was checked against; set STAKE_AMOUNT instead" >&2
    return 1
  fi
  if [[ -n "$max_open_env" ]]; then
    echo "refusing to start live: FREQTRADE__MAX_OPEN_TRADES='$max_open_env' would override the" \
      "trade count the exposure cap was checked against; set MAX_OPEN_TRADES instead" >&2
    return 1
  fi
  if [[ -n "$dry_run_env" ]]; then
    echo "refusing to start live: FREQTRADE__DRY_RUN='$dry_run_env' would override" \
      "dry_run: false and simulate instead of trading; unset it to go live" >&2
    return 1
  fi
  return 0
}

# Leverage is the one exposure factor the config cannot clamp. The engine reads it from
# the strategy's leverage() callback and clamps it only to the exchange maximum, and only
# when trading_mode is not spot (FreqtradeBot._get_valid_enter_price_and_stake). A shell
# harness cannot bound a value that only exists at runtime, so live pins spot (leverage
# 1) and refuses the two ways around that pin: a declared ceiling above 1, and an
# environment override that would switch the mode behind the generated config. Pure, so
# self-test pins every refusal without an engine. `mode_env`/`margin_env` are the raw
# FREQTRADE__TRADING_MODE / FREQTRADE__MARGIN_MODE values, empty when unset.
leverage_guard() {
  local leverage="$1" mode_env="$2" margin_env="$3"
  if ! [[ "$leverage" =~ ^[0-9]+([.][0-9]+)?$ ]] ||
    ! awk -v l="$leverage" 'BEGIN { exit !(l >= 1) }'; then
    echo "refusing to start live: LIVE_MAX_LEVERAGE must be a number >= 1 (got '$leverage')" >&2
    return 1
  fi
  if awk -v l="$leverage" 'BEGIN { exit !(l > 1) }'; then
    echo "refusing to start live: LIVE_MAX_LEVERAGE $leverage > 1 cannot be enforced here -" \
      "freqtrade takes leverage from the strategy and only in futures mode, so live is spot-only" >&2
    echo "  keep LIVE_MAX_LEVERAGE=1 and raise LIVE_MAX_EXPOSURE if the bet should be larger" >&2
    return 1
  fi
  if [[ -n "$mode_env" && "${mode_env,,}" != "spot" ]]; then
    echo "refusing to start live: FREQTRADE__TRADING_MODE='$mode_env' would let the strategy" \
      "set leverage; live mode is pinned to spot" >&2
    return 1
  fi
  if [[ -n "$margin_env" ]]; then
    echo "refusing to start live: FREQTRADE__MARGIN_MODE is set, but live mode is spot-only" >&2
    return 1
  fi
  return 0
}

# Exposure verdict: the most the bot can commit at once is stake_amount times
# max_open_trades times leverage, so that whole product is capped before any real funds
# are involved. A cap that only exists in a doc is not a cap, so live refuses to start
# above it. Pure, so self-test pins the arithmetic and the boundary without an engine or
# an exchange. The leverage factor is the declared ceiling LIVE_MAX_LEVERAGE, which
# leverage_guard keeps at the 1 the spot pin actually guarantees.
exposure_verdict() {
  local stake="$1" max_open="$2" leverage="$3" cap="$4" exposure
  if ! [[ "$stake" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
    echo "refusing to start live: STAKE_AMOUNT must be a number of USDT (got '$stake')" >&2
    return 1
  fi
  if ! [[ "$max_open" =~ ^[0-9]+$ ]]; then
    echo "refusing to start live: MAX_OPEN_TRADES must be a whole number of trades" \
      "(got '$max_open'); unlimited or negative open trades cannot be capped" >&2
    return 1
  fi
  if ! [[ "$leverage" =~ ^[0-9]+([.][0-9]+)?$ ]] ||
    ! awk -v l="$leverage" 'BEGIN { exit !(l >= 1) }'; then
    echo "refusing to start live: LIVE_MAX_LEVERAGE must be a number >= 1 (got '$leverage')" >&2
    return 1
  fi
  if ! [[ "$cap" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
    echo "refusing to start live: LIVE_MAX_EXPOSURE must be a number of USDT (got '$cap')" >&2
    return 1
  fi
  exposure="$(awk -v s="$stake" -v m="$max_open" -v l="$leverage" \
    'BEGIN { printf "%.2f", s * m * l }')"
  if ! awk -v e="$exposure" -v c="$cap" 'BEGIN { exit !(e <= c) }'; then
    echo "refusing to start live: stake $stake x max_open_trades $max_open x leverage $leverage" \
      "= $exposure USDT, above the LIVE_MAX_EXPOSURE cap of $cap USDT" >&2
    echo "  lower STAKE_AMOUNT, MAX_OPEN_TRADES or leverage, or raise LIVE_MAX_EXPOSURE deliberately" >&2
    return 1
  fi
  echo "exposure: $exposure USDT max" \
    "(stake $stake x max_open_trades $max_open x leverage $leverage), cap $cap USDT"
  return 0
}

running_pid() {
  [[ -f "$PIDFILE" ]] || return 1
  local pid
  pid="$(cat "$PIDFILE" 2>/dev/null || true)"
  [[ "$pid" =~ ^[0-9]+$ ]] || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  echo "$pid"
}

error_count() {
  grep -cE ' - ERROR - |Traceback' "${1:-$LOG}" 2>/dev/null || true
}

db_count() {
  [[ -f "$DB" ]] || { echo 0; return 0; }
  local out
  out="$(
    "$FT_PY" - "$DB" <<'PY' 2>/dev/null || true
import sqlite3
import sys

con = sqlite3.connect(f"file:{sys.argv[1]}?mode=ro", uri=True)
try:
    print(con.execute("SELECT COUNT(*) FROM trades").fetchone()[0])
except sqlite3.Error:
    print(0)
PY
  )"
  echo "${out:-0}"
}

db_closed_count() {
  [[ -f "$DB" ]] || { echo 0; return 0; }
  local out
  out="$(
    "$FT_PY" - "$DB" <<'PY' 2>/dev/null || true
import sqlite3
import sys

con = sqlite3.connect(f"file:{sys.argv[1]}?mode=ro", uri=True)
try:
    print(con.execute("SELECT COUNT(*) FROM trades WHERE is_open = 0").fetchone()[0])
except sqlite3.Error:
    print(0)
PY
  )"
  echo "${out:-0}"
}

db_latest_closed() {
  [[ -f "$DB" ]] || { echo "none"; return 0; }
  "$FT_PY" - "$DB" <<'PY' 2>/dev/null || echo "unreadable"
import sqlite3
import sys

con = sqlite3.connect(f"file:{sys.argv[1]}?mode=ro", uri=True)
row = con.execute(
    "SELECT id, pair, exchange, open_rate, close_rate, amount, close_profit_abs, exit_reason, close_date "
    "FROM trades WHERE is_open = 0 ORDER BY id DESC LIMIT 1"
).fetchone()
print(
    f"id={row[0]} pair={row[1]} exchange={row[2]} open_rate={row[3]:.2f} "
    f"close_rate={row[4]:.2f} amount={row[5]:.8f} profit_abs={row[6]:+.4f} "
    f"exit_reason={row[7]} closed_at={row[8]}"
)
PY
}

# The identity fields of that same row as one TSV line, for the assertions below:
# pair, exchange, amount, open_rate, close_rate. Separate from db_latest_closed because
# that one is formatted for humans, and parsing formatted text is how gates go fragile.
db_latest_closed_row() {
  [[ -f "$DB" ]] || { echo "missing"; return 0; }
  "$FT_PY" - "$DB" <<'PY' 2>/dev/null || echo "unreadable"
import sqlite3
import sys

con = sqlite3.connect(f"file:{sys.argv[1]}?mode=ro", uri=True)
row = con.execute(
    "SELECT pair, exchange, amount, open_rate, close_rate "
    "FROM trades WHERE is_open = 0 ORDER BY id DESC LIMIT 1"
).fetchone()
print("\t".join("" if v is None else str(v) for v in row))
PY
}

db_last_exit_reason() {
  [[ -f "$DB" ]] || { echo ""; return 0; }
  local out
  out="$(
    "$FT_PY" - "$DB" <<'PY' 2>/dev/null || true
import sqlite3
import sys

con = sqlite3.connect(f"file:{sys.argv[1]}?mode=ro", uri=True)
try:
    row = con.execute(
        "SELECT exit_reason FROM trades WHERE is_open = 0 ORDER BY id DESC LIMIT 1"
    ).fetchone()
    print(row[0] if row else "")
except sqlite3.Error:
    print("")
PY
  )"
  echo "$out"
}

# Gate verdict: the single place that decides pass/fail for `verify`. Split out from
# cmd_verify so `self-test` can exercise the exact boundary in milliseconds, without
# an engine install or an exchange. `expected`/`actual` are the exit reason the gate
# demanded and the one sqlite recorded; empty `expected` skips that assertion.
verify_verdict() {
  local closed="$1" errors="$2" log="$3" secs="$4" detail="$5"
  local expected="${6:-}" actual="${7:-}"
  if ((closed == 0)); then
    echo "FAIL: no closed trade within ${secs}s (entry and/or exit did not complete)" >&2
    return 1
  fi
  if ((errors > 0)); then
    echo "FAIL: $errors error line(s) in $log" >&2
    grep -E ' - ERROR - |Traceback' "$log" | tail -n 5 >&2 || true
    return 1
  fi
  if [[ -n "$expected" && "$actual" != "$expected" ]]; then
    echo "FAIL: closed trade exited via '${actual:-unknown}', expected '$expected'" >&2
    echo "      (the $expected exit path did not fire, so it is untested even though the row closed)" >&2
    return 1
  fi
  echo "PASS: $closed simulated trade(s) entered and closed in sqlite -> $detail"
  return 0
}

# Row-identity verdict: an exit reason alone does not prove the gate ran the trade it
# configured. A close on the wrong pair, through the wrong venue, with a zero (or
# price-swapped) amount, or at a close price no exit order could have produced would
# all still satisfy the exit-reason check, so they are asserted here. Pure, so
# `self-test` pins each one. `want_stake` is a band, not an equality: the gate cares
# that the amount was filled at roughly the configured stake, not how freqtrade
# rounds a simulated fill.
row_verdict() {
  local want_pair="$1" want_venue="$2" want_stake="$3"
  local pair="$4" venue="$5" amount="$6" open_rate="$7" close_rate="$8"
  if [[ "${pair^^}" != "${want_pair^^}" ]]; then
    echo "FAIL: closed trade is '${pair:-missing}', expected '$want_pair'" >&2
    return 1
  fi
  if [[ "${venue,,}" != "${want_venue,,}" ]]; then
    echo "FAIL: closed trade came from '${venue:-missing}', expected '$want_venue'" >&2
    return 1
  fi
  if ! awk -v a="$amount" -v o="$open_rate" -v s="$want_stake" \
    'BEGIN { exit !(a > 0 && o > 0 && a * o >= 0.5 * s && a * o <= 1.5 * s) }'; then
    echo "FAIL: closed trade filled ${amount:-missing} at ${open_rate:-missing}," \
      "not about the ${want_stake} USDT stake (zero, swapped or unfilled amount)" >&2
    return 1
  fi
  if ! awk -v o="$open_rate" -v c="$close_rate" \
    'BEGIN { exit !(c > 0 && c / o >= 0.9 && c / o <= 1.1) }'; then
    echo "FAIL: close price ${close_rate:-missing} is not within 10% of open price" \
      "${open_rate:-missing} (no exit order could have filled there)" >&2
    return 1
  fi
  return 0
}

# How long a single candidate may run: the per-candidate cap, clamped to whatever is
# left of the verify-any budget. Non-zero return means the budget cannot fit another
# attempt, so the caller fails deterministically rather than starting one.
budget_slice() {
  local deadline="$1" cap="$2" min_slice="$3" remaining
  remaining=$((deadline - SECONDS))
  ((remaining >= min_slice)) || return 1
  if ((remaining < cap)); then echo "$remaining"; else echo "$cap"; fi
  return 0
}

# Exit code for a verify-any walk that verified nothing: 3 when the gate never ran at
# all because every candidate was rejected by the ccxt probe (environment, not a
# regression), otherwise 1. Pure, so self-test can pin the split with no network and
# no engine: the CI geo-block tolerance must not widen to cover a real failure.
unverified_status() {
  local attempted="$1" unspent="$2"
  if ((attempted == 0 && unspent == 0)); then return 3; fi
  return 1
}

# verify-any runs every candidate through the same live log, and cmd_reset truncates
# it, so without archiving only the last venue's log would reach the CI artifact.
archive_attempt() {
  local exchange="$1" note="${2:-}"
  mkdir -p "$ATTEMPTS"
  if [[ -n "$note" ]]; then
    printf '%s\n' "$note" > "$ATTEMPTS/verify-$exchange.log"
  elif [[ -s "$LOG" ]]; then
    cp -f "$LOG" "$ATTEMPTS/verify-$exchange.log"
  fi
}

# One machine-readable line per candidate, so the workflow can publish a run summary
# without downloading the archived logs. Columns: venue, outcome, seconds, detail.
record_attempt() {
  local exchange="$1" outcome="$2" secs="$3" detail="${4:-}"
  mkdir -p "$ATTEMPTS"
  printf '%s\t%s\t%s\t%s\n' "$exchange" "$outcome" "$secs" "$detail" >> "$RESULTS"
}

# Markdown for $GITHUB_STEP_SUMMARY (and for a human reading the terminal): the venue
# that actually verified, then how every other candidate ended.
render_summary() {
  local file="$1"
  if [[ ! -s "$file" ]]; then
    echo "_No verify-any attempt was recorded in this run._"
    return 0
  fi
  local verified
  # One name per venue: the ROI gate adds an `okx (roi)` row for the same venue.
  verified="$(awk -F'\t' '$2 == "verified" { v = $1; sub(/ \(roi\)$/, "", v); if (!(v in seen)) { seen[v] = 1; printf "%s%s", sep, v; sep = ", " } }' "$file")"
  echo "## Dry-run live-loop gate"
  echo
  if [[ -n "$verified" ]]; then
    echo "Verified venue: \`$verified\`"
  else
    echo "Verified venue: none - the gate did not pass"
  fi
  echo
  echo "| Venue | Outcome | Seconds | Detail |"
  echo "| --- | --- | ---: | --- |"
  local exchange outcome secs detail label
  while IFS=$'\t' read -r exchange outcome secs detail; do
    case "$outcome" in
      verified) label="verified" ;;
      probe-skipped) label="probe rejected" ;;
      budget-skipped) label="budget skipped" ;;
      verify-failed) label="**verify failed**" ;;
      *) label="$outcome" ;;
    esac
    printf "| \`%s\` | %s | %s | %s |\n" "$exchange" "$label" "$secs" "$detail"
  done < "$file"
  echo
}

cmd_summary() {
  render_summary "$RESULTS"
}

# Stop the bot if this shell is interrupted or exits mid-gate (CI cancellation,
# Ctrl-C, a `set -e` failure). Without it a cancelled verify leaves a detached
# setsid bot holding the sqlite lock, and the next run fights stale state.
stop_if_running() {
  [[ "$STOP_ON_EXIT" == "1" ]] || return 0
  running_pid >/dev/null || return 0
  cmd_stop >/dev/null 2>&1 || true
}

# EXIT handler for begin_stop_guard: stop the bot, keep this shell's own exit status.
# A function rather than an inline trap body, because a status captured inside one
# trap string is not visible to shellcheck (and reads like a stale global).
on_exit_stop() {
  local rc=$?
  stop_if_running
  exit "$rc"
}

begin_stop_guard() {
  STOP_ON_EXIT=1
  trap on_exit_stop EXIT
  # Stop directly here: the guard flag exists for the EXIT path, so clearing it
  # before calling the guarded helper would make the signal a no-op and leave the
  # bot running until the shell is gone.
  trap 'echo "interrupted; stopping the bot" >&2; cmd_stop >/dev/null 2>&1 || true; STOP_ON_EXIT=0; exit 130' INT TERM
}

# Launch the bot detached, streaming into $LOG, and let it write its own pidfile. Shared
# by both modes: they differ only in the userdir/config/strategy their callers set up.
launch_bot() {
  local strategy="$1"
  # set -m: a background job in a non-interactive shell otherwise inherits SIGINT
  # set to SIG_IGN, which Python preserves, making the bot ignore Ctrl-C/stop.
  # setsid detaches the bot from this shell's process group; the child writes its
  # own PID so the pidfile is correct even if setsid forks.
  set -m
  # The child shell evaluates its own $$/$1/$@, so single quotes are deliberate.
  # shellcheck disable=SC2016
  setsid bash -c 'echo $$ > "$1"; shift; exec "$@"' _ "$PIDFILE" \
    "$FT" trade \
      --userdir "$USERDIR" \
      --config "$CONFIG" \
      --strategy "$strategy" \
      --strategy-path "$USERDIR/strategies" \
      --db-url "sqlite:///$DB" \
      >> "$LOG" 2>&1 < /dev/null &
  set +m
}

# Wait for the bot launch_bot just started, then print its pid. `from` is the number of
# log lines that existed before the launch: the dry run truncates its log and the live
# run appends, so counting only newer lines keeps an old heartbeat from passing as a
# fresh start.
wait_for_ready() {
  local from="$1" pid i
  for ((i = 1; i <= READY_TIMEOUT; i++)); do
    sleep 1
    if ! pid="$(running_pid)"; then
      echo "bot exited during startup; last log lines:" >&2
      tail -n 20 "$LOG" >&2
      return 1
    fi
    if tail -n +"$((from + 1))" "$LOG" 2>/dev/null | grep -q 'Bot heartbeat'; then
      echo "$pid"
      return 0
    fi
  done
  echo "error: no heartbeat within ${READY_TIMEOUT}s; last log lines:" >&2
  tail -n 20 "$LOG" >&2
  return 1
}

cmd_start() {
  require_engine
  local pid
  if pid="$(running_pid)"; then
    echo "already running (pid $pid)"
    return 0
  fi
  write_config
  : > "$LOG"
  launch_bot "$(strategy_name)"
  pid="$(wait_for_ready 0)" || return 1
  echo "started: pid $pid, $(strategy_name), $EXCHANGE $PAIR $TIMEFRAME, dry-run wallet $DRY_RUN_WALLET USDT"
  echo "log: $LOG"
}

cmd_status() {
  local pid
  if ! pid="$(running_pid)"; then
    echo "status: stopped"
    echo "trades in db: $(db_count)"
    [[ -f "$LOG" ]] && { echo "--- last log lines ---"; tail -n 5 "$LOG"; }
    return 1
  fi
  echo "status: running (pid $pid)"
  echo "uptime: $(ps -o etime= -p "$pid" | tr -d ' ')"
  echo "heartbeats: $(grep -c 'Bot heartbeat' "$LOG" 2>/dev/null || true)"
  echo "trade signals: $(grep -cE 'Buy signal|Long signal|Short signal|signal found' "$LOG" 2>/dev/null || true)"
  echo "trades in db: $(db_count) (closed: $(db_closed_count))"
  echo "errors: $(error_count)"
  echo "--- last log lines ---"
  tail -n 8 "$LOG"
}

cmd_stop() {
  local pid
  if ! pid="$(running_pid)"; then
    rm -f "$PIDFILE"
    echo "not running"
    return 0
  fi
  echo "stopping pid $pid (SIGINT)"
  kill -INT "$pid" 2>/dev/null || true
  local i
  for ((i = 1; i <= 8; i++)); do
    kill -0 "$pid" 2>/dev/null || { rm -f "$PIDFILE"; echo "stopped"; return 0; }
    sleep 1
  done
  echo "no exit after SIGINT, sending SIGTERM" >&2
  kill -TERM "$pid" 2>/dev/null || true
  for ((i = 1; i <= 10; i++)); do
    kill -0 "$pid" 2>/dev/null || { rm -f "$PIDFILE"; echo "stopped"; return 0; }
    sleep 1
  done
  echo "warning: pid $pid did not exit; leaving it alone (inspect $LOG)" >&2
  return 1
}

cmd_reset() {
  cmd_stop || true
  mkdir -p "$USERDIR/logs"
  rm -f "$DB" "$DB-shm" "$DB-wal" "$PIDFILE"
  : > "$LOG"
  echo "dry-run state wiped ($USERDIR)"
}

# Live mode. Real orders, so every precondition is checked before anything is written:
# an explicit confirmation, credentials present in the environment (and therefore never
# on disk), a named strategy that is neither a harness fixture nor missing, and an
# exposure the operator chose. Then it uses the same config writer and launcher as the
# dry-run start, which is the point: live must not be a second, untested code path. The
# log is appended to rather than truncated, because a restart must not destroy the
# record of orders that actually executed.
cmd_live_start() {
  local key_set=0 secret_set=0 strategy_file=0
  if [[ -n "${FREQTRADE__EXCHANGE__KEY:-}" ]]; then key_set=1; fi
  if [[ -n "${FREQTRADE__EXCHANGE__SECRET:-}" ]]; then secret_set=1; fi
  if [[ -n "$LIVE_STRATEGY" && -f "$LIVE_USERDIR/strategies/$LIVE_STRATEGY.py" ]]; then
    strategy_file=1
  fi
  # Before require_engine: a missing confirmation, missing keys or an oversized bet is
  # the answer the operator needs, and the guards must hold even where the engine is
  # installed badly.
  live_guard "${CONFIRM_LIVE:-0}" "$key_set" "$secret_set" "$LIVE_STRATEGY" "$strategy_file" ||
    return 1
  env_override_guard "${FREQTRADE__STAKE_AMOUNT:-}" "${FREQTRADE__MAX_OPEN_TRADES:-}" \
    "${FREQTRADE__DRY_RUN:-}" || return 1
  leverage_guard "$LIVE_MAX_LEVERAGE" "${FREQTRADE__TRADING_MODE:-}" \
    "${FREQTRADE__MARGIN_MODE:-}" || return 1
  exposure_verdict "$STAKE_AMOUNT" "$MAX_OPEN_TRADES" "$LIVE_MAX_LEVERAGE" "$LIVE_MAX_EXPOSURE" ||
    return 1
  require_engine

  set_live_paths
  local pid
  if pid="$(running_pid)"; then
    echo "live bot already running (pid $pid)"
    return 0
  fi
  # The live log is appended to, so readiness must ignore lines a previous run wrote.
  local from=0
  if [[ -f "$LOG" ]]; then from="$(wc -l < "$LOG")"; fi
  write_config
  echo "WARNING: live mode places REAL orders on $EXCHANGE for $PAIR ($TIMEFRAME)"
  echo "  userdir: $USERDIR"
  echo "  db:      $DB"
  echo "  log:     $LOG"
  echo "  keys:    FREQTRADE__EXCHANGE__KEY/SECRET from the environment, never from a file"
  launch_bot "$LIVE_STRATEGY"
  pid="$(wait_for_ready "$from")" || return 1
  echo "started: pid $pid, LIVE $EXCHANGE $PAIR $TIMEFRAME, strategy $LIVE_STRATEGY"
  echo "log: $LOG"
}

cmd_live_status() {
  set_live_paths
  echo "mode: live (real funds) - userdir $USERDIR"
  cmd_status
}

# Reads the live pidfile only, so it can never signal the dry-run bot (and `stop`
# cannot signal the live one).
cmd_live_stop() {
  set_live_paths
  echo "mode: live (real funds) - userdir $USERDIR"
  cmd_stop
}

cmd_run() {
  local secs="${1:-120}"
  begin_stop_guard
  cmd_start
  echo "watching the loop for ${secs}s..."
  local i
  for ((i = 10; i <= secs; i += 10)); do
    sleep 10
    if ! running_pid >/dev/null; then
      echo "bot exited during the run; last log lines:" >&2
      tail -n 20 "$LOG" >&2
      cmd_stop >/dev/null 2>&1 || true
      return 1
    fi
    printf '  %ss: heartbeats=%s trades=%s errors=%s\n' "$i" \
      "$(grep -c 'Bot heartbeat' "$LOG" 2>/dev/null || true)" \
      "$(db_count)" \
      "$(error_count)"
  done
  if ((secs % 10 != 0)); then sleep $((secs % 10)); fi

  local errors
  errors="$(error_count)"
  cmd_status || true
  cmd_stop

  if ((errors > 0)); then
    echo "FAIL: $errors error line(s) in $LOG" >&2
    grep -E ' - ERROR - |Traceback' "$LOG" | tail -n 5 >&2
    return 1
  fi
  echo "PASS: loop healthy, 0 errors"
  return 0
}

cmd_verify() {
  local secs="${1:-90}"
  local expected
  expected="$(expected_exit)"
  begin_stop_guard
  FORCE_ENTRY=1
  cmd_reset >/dev/null
  cmd_start
  local closed=0 deadline=$((SECONDS + secs))
  while ((SECONDS < deadline)); do
    sleep 5
    closed="$(db_closed_count)"
    ((closed > 0)) && break
    if ! running_pid >/dev/null; then
      echo "bot exited while waiting for a closed trade; last log lines:" >&2
      tail -n 20 "$LOG" >&2
      cmd_stop >/dev/null 2>&1 || true
      return 1
    fi
  done

  local errors detail actual row row_pair row_venue row_amount row_open row_close
  errors="$(error_count)"
  detail="$(db_latest_closed)"
  actual="$(db_last_exit_reason)"
  row="$(db_latest_closed_row)"
  cmd_status || true
  cmd_stop

  # Identity first, so a broken row is named as such instead of as a wrong exit path.
  # Skipped when nothing closed: verify_verdict explains that case better.
  if ((closed > 0)); then
    IFS=$'\t' read -r row_pair row_venue row_amount row_open row_close <<<"$row"
    row_verdict "$PAIR" "$EXCHANGE" "$STAKE_AMOUNT" \
      "$row_pair" "$row_venue" "$row_amount" "$row_open" "$row_close" || return 1
  fi

  verify_verdict "$closed" "$errors" "$LOG" "$secs" "$detail" "$expected" "$actual"
}

# The same gate, but the trade must close through freqtrade's ROI rule rather than the
# strategy's exit signal, so a broken normal exit fails the gate too.
cmd_verify_exit() {
  EXIT_MODE=roi
  cmd_verify "${1:-90}"
}

# CI gate: try each candidate until the real verify gate passes on one of them.
# A venue can survive the ccxt probe and still be rejected by freqtrade (unsupported
# exchange, pair restrictions) or hit a transient outage, so probe failures and
# verify failures both fall through. Red only when every candidate fails.
cmd_verify_any() {
  local secs="${1:-120}"
  local candidates="${CANDIDATES:-okx kraken bybit gateio kucoin coinbase}"
  if [[ -n "$EXCHANGE_ENV" && -z "${CANDIDATES:-}" ]]; then
    candidates="$EXCHANGE_ENV"
  fi

  [[ "$VERIFY_ANY_BUDGET" =~ ^[0-9]+$ ]] ||
    die "VERIFY_ANY_BUDGET must be a whole number of seconds (got '$VERIFY_ANY_BUDGET')"
  [[ "$MIN_VERIFY_SLICE" =~ ^[0-9]+$ ]] ||
    die "MIN_VERIFY_SLICE must be a whole number of seconds (got '$MIN_VERIFY_SLICE')"

  local budget="$VERIFY_ANY_BUDGET"
  local deadline=$((SECONDS + budget))
  local exchange slice
  local failed=()
  local unspent=()
  local attempted=0 started=0 elapsed=0
  echo "verify-any: ${budget}s budget for [${candidates// /, }], ${secs}s per candidate"
  # Fresh attempt logs and results per invocation, so an artifact never mixes venues
  # from an earlier local run.
  rm -f "$ATTEMPTS"/*.log "$RESULTS"
  for exchange in $candidates; do
    started=$SECONDS
    # The probe below is not free either, so the slice is taken only after checking
    # that enough of the budget is left to make an attempt worth starting.
    if ! slice="$(budget_slice "$deadline" "$secs" "$MIN_VERIFY_SLICE")"; then
      echo "budget: ${budget}s spent before $exchange; not starting another attempt" >&2
      archive_attempt "$exchange" "skipped: verify-any ${budget}s time budget exhausted"
      record_attempt "$exchange" budget-skipped 0 "not started: ${budget}s budget exhausted"
      unspent+=("$exchange")
      continue
    fi
    echo "=== verify-any: $exchange (${slice}s) ==="
    # Cheap gate first, same ccxt the engine uses: skips geo-blocked venues in
    # seconds instead of burning a full verify timeout on a dead endpoint.
    if ! PAIR="$PAIR" EXCHANGE="$exchange" bash "$ROOT/scripts/freqtrade-pick-exchange.sh" > /dev/null; then
      echo "skip $exchange: unreachable from this host (probe failed)" >&2
      archive_attempt "$exchange" "skipped: ccxt probe failed on this host"
      record_attempt "$exchange" probe-skipped "$((SECONDS - started))" \
        "ccxt probe rejected the venue (geo-block or outage)"
      failed+=("$exchange: probe")
      continue
    fi
    local rc=0
    attempted=1
    ( EXCHANGE="$exchange"; cmd_verify "$slice" ) || rc=$?
    archive_attempt "$exchange"
    elapsed=$((SECONDS - started))
    if ((rc == 0)); then
      record_attempt "$exchange" verified "$elapsed" "forced exit closed a trade, 0 errors"
      echo "PASS: forced-exit gate verified on $exchange"

      # Second gate on the venue that just proved it can run: the forced exit above
      # signals its own way out, so it never exercises freqtrade's ROI/stoploss exit
      # decision. A regression there would still pass CI without this run. No
      # fall-through: the venue works, so a failure here is engine/strategy logic.
      if ! slice="$(budget_slice "$deadline" "$secs" "$MIN_VERIFY_SLICE")"; then
        record_attempt "$exchange (roi)" budget-skipped 0 \
          "not started: ${budget}s budget exhausted by the forced gate"
        echo "FAIL: budget exhausted before the ROI exit gate on $exchange" >&2
        return 1
      fi
      started=$SECONDS
      rc=0
      ( EXIT_MODE=roi; cmd_verify "$slice" ) || rc=$?
      archive_attempt "$exchange-roi"
      elapsed=$((SECONDS - started))
      if ((rc != 0)); then
        record_attempt "$exchange (roi)" verify-failed "$elapsed" \
          "ROI exit gate failed (trade not closed by the ROI rule, or errors)"
        echo "FAIL: ROI exit gate failed on $exchange" >&2
        return 1
      fi
      record_attempt "$exchange (roi)" verified "$elapsed" "ROI exit closed a trade, 0 errors"
      echo "PASS: ROI exit verified on $exchange"
      return 0
    fi
    record_attempt "$exchange" verify-failed "$elapsed" \
      "probe ok, gate failed (no closed trade or logged error)"
    echo "fallthrough: $exchange failed verify, trying next candidate" >&2
    failed+=("$exchange: verify")
  done

  local status=0
  unverified_status "$attempted" "${#unspent[@]}" || status=$?
  local summary="${failed[*]:-}"
  [[ -n "$summary" ]] || summary="no candidate attempted"
  if ((${#unspent[@]})); then
    summary+=" | not reached in ${budget}s budget: ${unspent[*]}"
  fi
  if ((status == 3)); then
    # Environment limit (US geo-block, venue outage), not a regression in the harness
    # or the engine: CI keeps this one non-blocking while a verify failure stays red.
    echo "SKIP: the verify gate never ran; every candidate was rejected by the ccxt probe ($summary)" >&2
    return 3
  fi
  echo "FAIL: live loop did not verify on any candidate ($summary)" >&2
  return 1
}

# Backtest setup for the offline stop-loss gate. The fixture is the market: freqtrade's
# json handler reads positional rows [date_ms, open, high, low, close, volume] from
# data/<exchange>/<pair>-<timeframe>.json, so the file is copied under the venue whose
# market metadata the engine loads.
write_backtest_setup() {
  local venue="$1"
  mkdir -p "$BT_USERDIR/logs" "$BT_USERDIR/strategies" "$BT_USERDIR/data/$venue"
  cp -f "$ROOT/scripts/strategies/$BT_STRATEGY.py" "$BT_USERDIR/strategies/$BT_STRATEGY.py"
  cp -f "$BT_FIXTURE" "$BT_USERDIR/data/$venue/BTC_USDT-5m.json"
  cat > "$BT_CONFIG" <<JSON
{
  "bot_name": "freqtrade-stoploss-backtest",
  "max_open_trades": 1,
  "stake_currency": "USDT",
  "stake_amount": 100,
  "dry_run": true,
  "dry_run_wallet": 1000,
  "timeframe": "5m",
  "process_only_new_candles": false,
  "exchange": {
    "name": "$venue",
    "key": "",
    "secret": "",
    "pair_whitelist": ["BTC/USDT"],
    "pair_blacklist": []
  },
  "pairlists": [{ "method": "StaticPairList" }],
  "entry_pricing": { "price_side": "same", "use_order_book": false },
  "exit_pricing": { "price_side": "same", "use_order_book": false },
  "dataformat_ohlcv": "json",
  "internals": { "process_throttle_secs": 5 }
}
JSON
}

# Offline stop-loss verdict. Pure, so self-test can pin it without the engine: one
# trade, closed by the stop, at roughly the fixture's stop distance (a break-even or
# profitable "stop_loss" row would mean the stop was placed on the wrong side), and a
# log with no error lines.
stoploss_verdict() {
  local trades="$1" reasons="$2" profit="$3" log="$4" errors
  if [[ "$trades" != "1" ]]; then
    echo "FAIL: backtest produced ${trades:-no} trade(s), expected exactly 1" >&2
    return 1
  fi
  if [[ "$reasons" != "stop_loss" ]]; then
    echo "FAIL: backtest exit reason(s) '${reasons:-none}', expected 'stop_loss'" >&2
    echo "      (the fixture drops through the stop, so any other exit means the stop-loss path is broken)" >&2
    return 1
  fi
  errors="$(error_count "$log")"
  if ((errors > 0)); then
    echo "FAIL: $errors error line(s) in $log" >&2
    grep -E ' - ERROR - |Traceback' "$log" | tail -n 5 >&2 || true
    return 1
  fi
  if ! awk -v p="$profit" 'BEGIN { exit !(p <= -1.5 && p >= -3.0) }'; then
    echo "FAIL: stop-loss trade closed at ${profit}% (expected about -2%, the fixture's stop distance)" >&2
    return 1
  fi
  echo "PASS: backtest opened 1 trade and closed it via stop_loss at ${profit}% (fixed candles, no live data)"
  return 0
}

# Deterministic stop-loss coverage, kept out of the live gate on purpose: every candle
# comes from the committed fixture, so the stop is hit by construction instead of by a
# real adverse move (live data cannot guarantee one). It still exercises the engine
# path a live stop-loss would: adjust_stop_loss -> ft_stoploss_reached ->
# ExitType.STOP_LOSS -> closed row in the exported summary.
cmd_verify_stoploss() {
  require_engine
  local venue rc=0 unavailable=""
  for venue in $BT_VENUES; do
    write_backtest_setup "$venue"
    rm -rf "$BT_RESULTS"
    : > "$BT_LOG"
    rc=0
    "$FT" backtesting \
      --userdir "$BT_USERDIR" \
      --config "$BT_CONFIG" \
      --strategy "$BT_STRATEGY" \
      --strategy-path "$BT_USERDIR/strategies" \
      --timerange "$BT_TIMERANGE" \
      --cache none \
      >> "$BT_LOG" 2>&1 || rc=$?
    ((rc == 0)) && break
    # The engine loads venue market metadata (pair precision) even for a backtest, so
    # a geo-blocked venue is an environment problem, not a stop-loss failure.
    if grep -q "Could not load markets" "$BT_LOG"; then
      echo "note: $venue could not serve market metadata; trying the next venue" >&2
      unavailable+=" $venue"
      continue
    fi
    echo "FAIL: backtest failed on $venue (exit $rc); last log lines:" >&2
    tail -n 20 "$BT_LOG" >&2
    return 1
  done
  if ((rc != 0)); then
    echo "SKIP: no venue served market metadata, so the offline stop-loss gate never ran (${unavailable# })" >&2
    return 3
  fi

  local out trades reasons profit
  out="$("$FT_PY" - "$BT_RESULTS" "$BT_STRATEGY" <<'PY'
import json
import sys
import zipfile
from pathlib import Path

results = Path(sys.argv[1])
strategy = sys.argv[2]
latest = json.loads((results / ".last_result.json").read_text())["latest_backtest"]
with zipfile.ZipFile(results / latest) as archive:
    name = next(
        n for n in archive.namelist() if n.endswith(".json") and not n.endswith("_config.json")
    )
    result = json.loads(archive.read(name))
summary = result["strategy"][strategy]
rows = [r for r in summary.get("exit_reason_summary", []) if r["key"] != "TOTAL"]
total = summary["total_trades"]
reasons = ",".join(r["key"] for r in rows) if rows else "none"
profit = sum(r["profit_mean_pct"] * r["trades"] for r in rows) / total if total else 0.0
print(total)
print(reasons)
print(f"{profit:.2f}")
PY
)" || {
    echo "FAIL: could not read the backtest export in $BT_RESULTS" >&2
    return 1
  }
  trades="$(sed -n '1p' <<<"$out")"
  reasons="$(sed -n '2p' <<<"$out")"
  profit="$(sed -n '3p' <<<"$out")"
  stoploss_verdict "$trades" "$reasons" "$profit" "$BT_LOG"
}

# Fast gate self-test: no engine, no network, no exchange. Proves the verdict that
# guards CI still fails on an injected ` - ERROR - ` line and still passes a closed
# trade, so a broken pattern or a refactor cannot quietly turn the gate into a
# rubber stamp.
cmd_self_test() {
  # Global, not local: the EXIT trap runs after this function's scope is gone.
  SELF_TEST_TMP="$(mktemp -d)"
  trap 'rm -rf "${SELF_TEST_TMP:-}"' EXIT
  local tmp="$SELF_TEST_TMP"
  local log="$tmp/dryrun.log"
  local rc=0 out

  printf '%s\n' \
    '2026-12-03 00:00:00,000 - freqtrade.freqtradebot - INFO - Bot heartbeat' \
    '2026-12-03 00:00:05,000 - freqtrade.freqtradebot - INFO - Long signal found' \
    > "$log"

  # 1. a clean log with one closed trade must pass
  out="$(verify_verdict 1 0 "$log" 90 'id=1 exit_reason=forced_exit' 2>&1)" || rc=$?
  if ((rc != 0)); then
    echo "FAIL: self-test expected PASS for a clean log with a closed trade (exit $rc)" >&2
    echo "$out" >&2
    return 1
  fi

  # 2. the same log plus one injected ERROR line must fail, for that reason
  cp -f "$log" "$tmp/injected.log"
  echo '2026-12-03 00:00:10,000 - freqtrade.freqtradebot - ERROR - injected failure' \
    >> "$tmp/injected.log"
  rc=0
  out="$(verify_verdict 1 "$(error_count "$tmp/injected.log")" "$tmp/injected.log" 90 'id=1' 2>&1)" || rc=$?
  if ((rc == 0)); then
    echo "FAIL: self-test gate passed a log containing an ERROR line" >&2
    return 1
  fi
  case "$out" in
    *"FAIL: 1 error line"*) ;;
    *) echo "FAIL: self-test gate failed for the wrong reason: $out" >&2; return 1 ;;
  esac
  case "$out" in
    *"injected failure"*) ;;
    *) echo "FAIL: self-test did not surface the injected line: $out" >&2; return 1 ;;
  esac

  # 3. a traceback counts as an error too
  printf 'Traceback (most recent call last):\n' > "$tmp/traceback.log"
  if [[ "$(error_count "$tmp/traceback.log")" != "1" ]]; then
    echo "FAIL: self-test did not count a Traceback as an error" >&2
    return 1
  fi

  # 4. no closed trade is still a failure, even with a clean log
  rc=0
  out="$(verify_verdict 0 0 "$log" 90 'none' 2>&1)" || rc=$?
  if ((rc == 0)); then
    echo "FAIL: self-test gate passed with no closed trade" >&2
    return 1
  fi

  # 5. the global budget caps a candidate, shrinks to the time left, and refuses an
  # attempt it cannot fit (the deterministic exit the CI job timeout cannot give us)
  out="$(budget_slice $((SECONDS + 1000)) 120 30)" ||
    { echo "FAIL: self-test budget refused a candidate with plenty of time left" >&2; return 1; }
  if [[ "$out" != "120" ]]; then
    echo "FAIL: self-test budget did not cap a candidate at 120s (got '$out')" >&2
    return 1
  fi
  out="$(budget_slice $((SECONDS + 45)) 120 30)" ||
    { echo "FAIL: self-test budget refused a candidate with 45s left" >&2; return 1; }
  if [[ ! "$out" =~ ^[0-9]+$ ]] || ((out > 45 || out < 40)); then
    echo "FAIL: self-test budget did not clamp to the time left (got '$out')" >&2
    return 1
  fi
  if out="$(budget_slice $((SECONDS - 1)) 120 30)"; then
    echo "FAIL: self-test budget allowed an attempt with no time left (got '$out')" >&2
    return 1
  fi

  # 6. probe-only rejections exit 3 (CI tolerates them as a geo-block) while anything
  # that actually reached the gate, or was cut off by our own budget, exits 1 — so the
  # tolerance cannot silently widen into a rubber stamp for real failures.
  rc=0; unverified_status 0 0 || rc=$?
  if ((rc != 3)); then
    echo "FAIL: self-test probe-only walk exited $rc, expected 3" >&2
    return 1
  fi
  rc=0; unverified_status 1 0 || rc=$?
  if ((rc != 1)); then
    echo "FAIL: self-test verify failure exited $rc, expected 1 (must not be tolerated as a geo-block)" >&2
    return 1
  fi
  rc=0; unverified_status 0 1 || rc=$?
  if ((rc != 1)); then
    echo "FAIL: self-test budget-truncated walk exited $rc, expected 1 (our own limit, not the venue's)" >&2
    return 1
  fi
  rc=0; unverified_status 1 2 || rc=$?
  if ((rc != 1)); then
    echo "FAIL: self-test mixed failure/budget walk exited $rc, expected 1" >&2
    return 1
  fi

  # 7. the exit-reason assertion: a closed row is not enough, the gate must see the
  # exit path it asked for, and must fail when it sees a different one.
  rc=0; out="$(verify_verdict 1 0 "$log" 90 'id=1' roi roi 2>&1)" || rc=$?
  if ((rc != 0)); then
    echo "FAIL: self-test rejected a trade closed by the expected exit path: $out" >&2
    return 1
  fi
  rc=0; out="$(verify_verdict 1 0 "$log" 90 'id=1' roi forced_exit 2>&1)" || rc=$?
  if ((rc == 0)); then
    echo "FAIL: self-test passed a trade that exited via the wrong path" >&2
    return 1
  fi
  case "$out" in
    *"exited via 'forced_exit', expected 'roi'"*) ;;
    *) echo "FAIL: self-test exit-path failure did not name both reasons: $out" >&2; return 1 ;;
  esac

  # 8. the offline stop-loss verdict: one trade closed by stop_loss at a loss passes;
  # a different exit path, a missing trade or a break-even "stop" fails (the last one
  # would mean the stop sat on the winning side of the price and only pretend-tested).
  rc=0; out="$(stoploss_verdict 1 stop_loss -2.29 "$log" 2>&1)" || rc=$?
  if ((rc != 0)); then
    echo "FAIL: self-test rejected a single stop_loss trade at -2.29%: $out" >&2
    return 1
  fi
  rc=0; out="$(stoploss_verdict 1 roi -2.29 "$log" 2>&1)" || rc=$?
  if ((rc == 0)); then
    echo "FAIL: self-test stop-loss gate passed a trade that exited via ROI" >&2
    return 1
  fi
  case "$out" in
    *"expected 'stop_loss'"*) ;;
    *) echo "FAIL: self-test stop-loss failure did not name the expected path: $out" >&2; return 1 ;;
  esac
  rc=0; out="$(stoploss_verdict 0 none 0.00 "$log" 2>&1)" || rc=$?
  if ((rc == 0)); then
    echo "FAIL: self-test stop-loss gate passed a backtest with no trade" >&2
    return 1
  fi
  rc=0; out="$(stoploss_verdict 1 stop_loss -0.05 "$log" 2>&1)" || rc=$?
  if ((rc == 0)); then
    echo "FAIL: self-test stop-loss gate passed a break-even stop (stop on the wrong side)" >&2
    return 1
  fi

  # 9. the row-identity assertions: a matching row passes, while a wrong pair, a wrong
  # venue, a zero/unfilled amount or an implausible close price fails even though the
  # closed row and its exit reason are fine — which is all the gate checked before.
  rc=0; out="$(row_verdict BTC/USDT okx 100 BTC/USDT OKX 0.0016860 59212.10 59220.30 2>&1)" || rc=$?
  if ((rc != 0)); then
    echo "FAIL: self-test rejected a matching row: $out" >&2
    return 1
  fi
  rc=0; out="$(row_verdict BTC/USDT okx 100 ETH/USDT okx 0.05 2000.00 1999.00 2>&1)" || rc=$?
  if ((rc == 0)); then
    echo "FAIL: self-test row gate passed a trade on the wrong pair" >&2
    return 1
  fi
  case "$out" in
    *"closed trade is 'ETH/USDT', expected 'BTC/USDT'"*) ;;
    *) echo "FAIL: self-test wrong-pair failure did not name both pairs: $out" >&2; return 1 ;;
  esac
  rc=0; out="$(row_verdict BTC/USDT okx 100 BTC/USDT kraken 0.0016860 59212.10 59220.30 2>&1)" || rc=$?
  if ((rc == 0)); then
    echo "FAIL: self-test row gate passed a trade from the wrong venue" >&2
    return 1
  fi
  case "$out" in
    *"came from 'kraken', expected 'okx'"*) ;;
    *) echo "FAIL: self-test wrong-venue failure did not name both venues: $out" >&2; return 1 ;;
  esac
  rc=0; out="$(row_verdict BTC/USDT okx 100 BTC/USDT okx 0 59212.10 59220.30 2>&1)" || rc=$?
  if ((rc == 0)); then
    echo "FAIL: self-test row gate passed a zero-amount row (entry never filled)" >&2
    return 1
  fi
  rc=0; out="$(row_verdict BTC/USDT okx 100 BTC/USDT okx 0.0016860 59212.10 0 2>&1)" || rc=$?
  if ((rc == 0)); then
    echo "FAIL: self-test row gate passed a zero close price" >&2
    return 1
  fi

  # 10. live mode cannot be started by accident or into the dry-run state: no
  # confirmation, missing credentials, a harness fixture or a missing strategy file is
  # refused, and the generated live config is dry-run-free and credential-free.
  rc=0; out="$(live_guard 0 1 1 LiveTrendStrategy 1 2>&1)" || rc=$?
  if ((rc == 0)); then
    echo "FAIL: self-test live guard started live without CONFIRM_LIVE=1" >&2
    return 1
  fi
  case "$out" in
    *"CONFIRM_LIVE=1"*) ;;
    *) echo "FAIL: self-test live refusal did not name the confirmation flag: $out" >&2; return 1 ;;
  esac
  rc=0; out="$(live_guard 1 0 0 LiveTrendStrategy 1 2>&1)" || rc=$?
  if ((rc == 0)); then
    echo "FAIL: self-test live guard started live with no exchange credentials" >&2
    return 1
  fi
  case "$out" in
    *"FREQTRADE__EXCHANGE__KEY"*) ;;
    *) echo "FAIL: self-test live refusal did not name the credential variables: $out" >&2; return 1 ;;
  esac
  rc=0; out="$(live_guard 1 1 0 LiveTrendStrategy 1 2>&1)" || rc=$?
  if ((rc == 0)); then
    echo "FAIL: self-test live guard started live with a key but no secret" >&2
    return 1
  fi
  rc=0; out="$(live_guard 1 1 1 '' 1 2>&1)" || rc=$?
  if ((rc == 0)); then
    echo "FAIL: self-test live guard started live with no LIVE_STRATEGY" >&2
    return 1
  fi
  rc=0; out="$(live_guard 1 1 1 ForceEntryStrategy 1 2>&1)" || rc=$?
  if ((rc == 0)); then
    echo "FAIL: self-test live guard accepted a harness fixture as the live strategy" >&2
    return 1
  fi
  case "$out" in
    *"harness fixture"*) ;;
    *) echo "FAIL: self-test live refusal did not name the fixture: $out" >&2; return 1 ;;
  esac
  rc=0; out="$(live_guard 1 1 1 LiveTrendStrategy 0 2>&1)" || rc=$?
  if ((rc == 0)); then
    echo "FAIL: self-test live guard started live without the strategy file" >&2
    return 1
  fi
  rc=0; out="$(live_guard 1 1 1 LiveTrendStrategy 1 2>&1)" || rc=$?
  if ((rc != 0)); then
    echo "FAIL: self-test live guard refused a complete, confirmed live start: $out" >&2
    return 1
  fi

  # Live state must never share the dry-run userdir, db or log: `reset` deletes the dry
  # db, and a live bot restarted afterwards must still find its trade history.
  # self-test is its own one-shot process, so retargeting the path globals here is
  # harmless: nothing after this point reads the dry-run paths.
  local live_userdir live_db live_cfg dry_userdir="$USERDIR" dry_db="$DB"
  LIVE_USERDIR="$tmp/live"
  set_live_paths
  live_userdir="$USERDIR"
  live_db="$DB"
  if [[ "$live_userdir" == "$dry_userdir" || "$live_db" == "$dry_db" || "$live_db" != *.live.sqlite ]]; then
    echo "FAIL: self-test live state shares the dry-run userdir/db ($live_userdir, $live_db)" >&2
    return 1
  fi

  # ...and the config it writes must reference credentials, never contain them. The fake
  # values exist only so the test can prove they do not reach the file; this process
  # never starts a bot, and nothing here prints them.
  mkdir -p "$USERDIR/strategies"
  : > "$USERDIR/strategies/LiveTrendStrategy.py"
  local fake_key="selftest-key-must-not-leak" fake_secret="selftest-secret-must-not-leak"
  FREQTRADE__EXCHANGE__KEY="$fake_key"
  FREQTRADE__EXCHANGE__SECRET="$fake_secret"
  write_config > /dev/null
  live_cfg="$CONFIG"
  if [[ ! -s "$live_cfg" ]]; then
    echo "FAIL: self-test live config was not written" >&2
    return 1
  fi
  if ! grep -q '"dry_run": false' "$live_cfg"; then
    echo "FAIL: self-test live config does not set dry_run false" >&2
    return 1
  fi
  if grep -q 'dry_run_wallet' "$live_cfg"; then
    echo "FAIL: self-test live config still carries a dry-run wallet" >&2
    return 1
  fi
  # Spot is what makes the leverage factor below 1 rather than a promise, so the config
  # the harness writes must say so instead of inheriting the engine default.
  if ! grep -q '"trading_mode": "spot"' "$live_cfg"; then
    echo "FAIL: self-test live config does not pin trading_mode spot" >&2
    return 1
  fi
  if ! grep -q '"stoploss_on_exchange": true' "$live_cfg"; then
    echo "FAIL: self-test live config does not place the stop-loss on the exchange" >&2
    return 1
  fi
  if ! grep -q '"key": ""' "$live_cfg"; then
    echo "FAIL: self-test live config does not leave the key empty for the environment" >&2
    return 1
  fi
  if grep -qE "$fake_key|$fake_secret" "$live_cfg"; then
    echo "FAIL: self-test live config wrote an exchange credential into a file" >&2
    return 1
  fi

  # 11. the hard exposure cap: stake_amount x max_open_trades x leverage must stay under
  # LIVE_MAX_EXPOSURE, so the dry-run defaults (100 x 3) refuse to start live until the
  # operator picks a size, while the boundary itself passes.
  rc=0; out="$(exposure_verdict 100 3 1 100 2>&1)" || rc=$?
  if ((rc == 0)); then
    echo "FAIL: self-test exposure cap allowed 100 x 3 above a 100 USDT cap" >&2
    return 1
  fi
  case "$out" in
    *"300.00 USDT"*"cap of 100 USDT"*) ;;
    *) echo "FAIL: self-test exposure refusal did not name the exposure and the cap: $out" >&2; return 1 ;;
  esac
  rc=0; out="$(exposure_verdict 100 1 1 100 2>&1)" || rc=$?
  if ((rc != 0)); then
    echo "FAIL: self-test exposure cap rejected exposure exactly at the cap: $out" >&2
    return 1
  fi
  if [[ "$out" != *"100.00 USDT"* ]]; then
    echo "FAIL: self-test exposure pass did not report the exposure: $out" >&2
    return 1
  fi
  rc=0; out="$(exposure_verdict 50 2 1 100 2>&1)" || rc=$?
  if ((rc != 0)); then
    echo "FAIL: self-test exposure cap rejected exposure under the cap: $out" >&2
    return 1
  fi
  rc=0; out="$(exposure_verdict 100.5 1 1 100 2>&1)" || rc=$?
  if ((rc == 0)); then
    echo "FAIL: self-test exposure cap allowed exposure a fraction above the cap" >&2
    return 1
  fi
  rc=0; out="$(exposure_verdict 100 -1 1 1000 2>&1)" || rc=$?
  if ((rc == 0)); then
    echo "FAIL: self-test exposure cap accepted unlimited (negative) max_open_trades" >&2
    return 1
  fi
  rc=0; out="$(exposure_verdict abc 3 1 100 2>&1)" || rc=$?
  if ((rc == 0)); then
    echo "FAIL: self-test exposure cap accepted a non-numeric stake" >&2
    return 1
  fi

  # leverage is part of the product, not a footnote: 50 x 1 x 2 sits exactly at a 100
  # cap, while 100 x 2 x 2 = 400 fails and a leverage ceiling below 1 is not a ceiling.
  rc=0; out="$(exposure_verdict 50 1 2 100 2>&1)" || rc=$?
  if ((rc != 0)); then
    echo "FAIL: self-test exposure cap ignored leverage (50 x 1 x 2 should fit a 100 cap): $out" >&2
    return 1
  fi
  if [[ "$out" != *"100.00 USDT"* ]]; then
    echo "FAIL: self-test exposure pass did not multiply by leverage: $out" >&2
    return 1
  fi
  rc=0; out="$(exposure_verdict 100 2 2 100 2>&1)" || rc=$?
  if ((rc == 0)); then
    echo "FAIL: self-test exposure cap ignored leverage (100 x 2 x 2 over a 100 cap)" >&2
    return 1
  fi
  case "$out" in
    *"leverage 2 = 400.00 USDT"*) ;;
    *) echo "FAIL: self-test leverage exposure refusal did not name the product: $out" >&2; return 1 ;;
  esac
  rc=0; out="$(exposure_verdict 100 1 0.5 100 2>&1)" || rc=$?
  if ((rc == 0)); then
    echo "FAIL: self-test exposure cap accepted a leverage ceiling below 1" >&2
    return 1
  fi
  rc=0; out="$(exposure_verdict 100 1 nan 100 2>&1)" || rc=$?
  if ((rc == 0)); then
    echo "FAIL: self-test exposure cap accepted a non-numeric leverage ceiling" >&2
    return 1
  fi

  # 12. the leverage ceiling: live is pinned to spot (leverage 1), so a declared ceiling
  # above 1 is refused instead of assumed, and so is an environment override that would
  # switch the engine into futures behind the generated config. Spot itself passes.
  rc=0; out="$(leverage_guard 1 '' '' 2>&1)" || rc=$?
  if ((rc != 0)); then
    echo "FAIL: self-test leverage guard rejected spot leverage 1: $out" >&2
    return 1
  fi
  rc=0; out="$(leverage_guard 1 spot '' 2>&1)" || rc=$?
  if ((rc != 0)); then
    echo "FAIL: self-test leverage guard rejected an explicit spot trading mode: $out" >&2
    return 1
  fi
  rc=0; out="$(leverage_guard 2 '' '' 2>&1)" || rc=$?
  if ((rc == 0)); then
    echo "FAIL: self-test leverage guard accepted LIVE_MAX_LEVERAGE 2" >&2
    return 1
  fi
  case "$out" in
    *"LIVE_MAX_LEVERAGE 2"*"spot-only"*) ;;
    *) echo "FAIL: self-test leverage refusal did not name the ceiling and spot: $out" >&2; return 1 ;;
  esac
  rc=0; out="$(leverage_guard 1 futures '' 2>&1)" || rc=$?
  if ((rc == 0)); then
    echo "FAIL: self-test leverage guard allowed a futures trading mode override" >&2
    return 1
  fi
  case "$out" in
    *"FREQTRADE__TRADING_MODE='futures'"*) ;;
    *) echo "FAIL: self-test leverage refusal did not name the trading-mode override: $out" >&2; return 1 ;;
  esac
  rc=0; out="$(leverage_guard 1 '' isolated 2>&1)" || rc=$?
  if ((rc == 0)); then
    echo "FAIL: self-test leverage guard allowed a margin-mode override" >&2
    return 1
  fi
  case "$out" in
    *"FREQTRADE__MARGIN_MODE"*) ;;
    *) echo "FAIL: self-test leverage refusal did not name the margin-mode override: $out" >&2; return 1 ;;
  esac
  rc=0; out="$(leverage_guard 0.5 '' '' 2>&1)" || rc=$?
  if ((rc == 0)); then
    echo "FAIL: self-test leverage guard accepted a ceiling below 1" >&2
    return 1
  fi
  rc=0; out="$(leverage_guard abc '' '' 2>&1)" || rc=$?
  if ((rc == 0)); then
    echo "FAIL: self-test leverage guard accepted a non-numeric ceiling" >&2
    return 1
  fi

  # 13. environment overrides: the cap is computed from STAKE_AMOUNT and MAX_OPEN_TRADES,
  # and dry_run is what makes this the live mode, so an env var in any of those config keys
  # would override the check after it ran. Unset is fine; each override is refused, naming
  # the harness variable to set instead.
  rc=0; out="$(env_override_guard '' '' '' 2>&1)" || rc=$?
  if ((rc != 0)); then
    echo "FAIL: self-test override guard rejected an unset environment: $out" >&2
    return 1
  fi
  rc=0; out="$(env_override_guard 500 '' '' 2>&1)" || rc=$?
  if ((rc == 0)); then
    echo "FAIL: self-test override guard allowed a FREQTRADE__STAKE_AMOUNT override" >&2
    return 1
  fi
  case "$out" in
    *"FREQTRADE__STAKE_AMOUNT='500'"*"STAKE_AMOUNT"*) ;;
    *) echo "FAIL: self-test stake override refusal did not name both variables: $out" >&2; return 1 ;;
  esac
  rc=0; out="$(env_override_guard '' 50 '' 2>&1)" || rc=$?
  if ((rc == 0)); then
    echo "FAIL: self-test override guard allowed a FREQTRADE__MAX_OPEN_TRADES override" >&2
    return 1
  fi
  case "$out" in
    *"FREQTRADE__MAX_OPEN_TRADES='50'"*"MAX_OPEN_TRADES"*) ;;
    *) echo "FAIL: self-test trade-count override refusal did not name both variables: $out" >&2; return 1 ;;
  esac
  rc=0; out="$(env_override_guard '' '' true 2>&1)" || rc=$?
  if ((rc == 0)); then
    echo "FAIL: self-test override guard allowed a FREQTRADE__DRY_RUN override" >&2
    return 1
  fi
  case "$out" in
    *"FREQTRADE__DRY_RUN='true'"*"dry_run: false"*) ;;
    *) echo "FAIL: self-test dry_run override refusal did not name the variable and the config value: $out" >&2; return 1 ;;
  esac
  # false is still an override: the engine would merge it over the config's dry_run: false,
  # so the harness refuses the variable rather than judging the value.
  rc=0; out="$(env_override_guard '' '' false 2>&1)" || rc=$?
  if ((rc == 0)); then
    echo "FAIL: self-test override guard allowed an explicit FREQTRADE__DRY_RUN=false override" >&2
    return 1
  fi

  echo "PASS: self-test (closed trade passes; injected ERROR, missing trade, exhausted budget, verify-vs-probe exits, wrong exit path, a wrong-side stop and a mismatched row fail; live start is refused without CONFIRM_LIVE=1, keys, a real strategy, a leverage ceiling the spot pin can honour, a sizing or dry_run env override, or an exposure under LIVE_MAX_EXPOSURE, and keeps its own spot-only, dry-run-free, credential-free state)"
  return 0
}

COMMAND=""
SECONDS_ARG=""
for arg in "$@"; do
  case "$arg" in
    --force-entry) FORCE_ENTRY=1 ;;
    start | status | logs | stop | reset | run | verify | verify-exit | verify-any | verify-stoploss | summary | self-test | live | live-status | live-stop) COMMAND="$arg" ;;
    '' | *[!0-9]*) echo "unknown argument: $arg" >&2; usage >&2; exit 2 ;;
    *) SECONDS_ARG="$arg" ;;
  esac
done

case "$COMMAND" in
  start) cmd_start ;;
  status) cmd_status ;;
  logs) tail -f "$LOG" ;;
  stop) cmd_stop ;;
  reset) cmd_reset ;;
  run) cmd_run "${SECONDS_ARG:-120}" ;;
  verify) cmd_verify "${SECONDS_ARG:-90}" ;;
  verify-exit) cmd_verify_exit "${SECONDS_ARG:-90}" ;;
  verify-any) cmd_verify_any "${SECONDS_ARG:-120}" ;;
  verify-stoploss) cmd_verify_stoploss ;;
  summary) cmd_summary ;;
  self-test) cmd_self_test ;;
  live) cmd_live_start ;;
  live-status) cmd_live_status ;;
  live-stop) cmd_live_stop ;;
  *) usage; exit 2 ;;
esac
