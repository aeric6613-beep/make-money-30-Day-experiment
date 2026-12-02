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
#   bash scripts/freqtrade-dryrun.sh verify-any [secs]  # verify, falling through candidates
#   bash scripts/freqtrade-dryrun.sh start          # background (setsid, survives the shell)
#   bash scripts/freqtrade-dryrun.sh status         # pid, uptime, heartbeats, trades, log tail
#   bash scripts/freqtrade-dryrun.sh logs           # follow the log
#   bash scripts/freqtrade-dryrun.sh stop           # graceful SIGINT, then wait
#   bash scripts/freqtrade-dryrun.sh reset          # stop + wipe dry-run state
#   bash scripts/freqtrade-dryrun.sh run [secs]     # start, watch, report, stop
#
# --force-entry may be added to start/run to use the forced-entry strategy.
#
# Exit codes: 0 healthy; 1 startup failure, early exit, logged error or missing
# trade (verify); 2 bad usage.
#
# Env overrides: EXCHANGE PAIR TIMEFRAME STAKE_AMOUNT DRY_RUN_WALLET MAX_OPEN_TRADES
#                READY_TIMEOUT FORCE_ENTRY CANDIDATES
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

EXCHANGE_ENV="${EXCHANGE:-}"
EXCHANGE="${EXCHANGE:-okx}"
PAIR="${PAIR:-BTC/USDT}"
TIMEFRAME="${TIMEFRAME:-5m}"
STAKE_AMOUNT="${STAKE_AMOUNT:-100}"
DRY_RUN_WALLET="${DRY_RUN_WALLET:-1000}"
MAX_OPEN_TRADES="${MAX_OPEN_TRADES:-3}"
READY_TIMEOUT="${READY_TIMEOUT:-90}"
FORCE_ENTRY="${FORCE_ENTRY:-0}"

die() { echo "error: $*" >&2; exit 1; }

usage() { sed -n '2,/^set -euo pipefail/p' "${BASH_SOURCE[0]}" | sed -e '$d' -e 's/^# \{0,1\}//'; }

require_engine() {
  [[ -x "$FT" ]] || die "$FT not found. Run: bash scripts/fetch-freqtrade.sh --install"
  [[ -f "$ROOT/vendor/freqtrade/pyproject.toml" ]] || die "vendor/freqtrade missing. Run scripts/fetch-freqtrade.sh"
}

strategy_name() {
  if [[ "$FORCE_ENTRY" == "1" ]]; then echo "ForceEntryStrategy"; else echo "SampleStrategy"; fi
}

write_config() {
  local strategy process_only
  strategy="$(strategy_name)"
  if [[ "$FORCE_ENTRY" == "1" ]]; then process_only="false"; else process_only="true"; fi
  mkdir -p "$USERDIR/logs" "$USERDIR/strategies"
  cat > "$CONFIG" <<JSON
{
  "bot_name": "freqtrade-dryrun-harness",
  "max_open_trades": $MAX_OPEN_TRADES,
  "stake_currency": "USDT",
  "stake_amount": $STAKE_AMOUNT,
  "dry_run": true,
  "dry_run_wallet": $DRY_RUN_WALLET,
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
    "stoploss_on_exchange": false,
    "emergency_exit": "market",
    "force_entry": "market",
    "force_exit": "market"
  },
  "internals": { "process_throttle_secs": 5, "heartbeat_interval": 10 },
  "dataformat_ohlcv": "feather",
  "dataformat_trades": "feather"
}
JSON
  if [[ "$FORCE_ENTRY" == "1" ]]; then
    cp -f "$ROOT/scripts/strategies/ForceEntryStrategy.py" "$USERDIR/strategies/$strategy.py"
  else
    # Bundled example strategy: real indicators (TA-Lib / ft-pandas-ta) and signals.
    cp -f "$ROOT/vendor/freqtrade/freqtrade/templates/sample_strategy.py" \
          "$USERDIR/strategies/$strategy.py"
  fi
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
  grep -cE ' - ERROR - |Traceback' "$LOG" 2>/dev/null || true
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
    "SELECT id, pair, open_rate, close_rate, amount, close_profit_abs, exit_reason, close_date "
    "FROM trades WHERE is_open = 0 ORDER BY id DESC LIMIT 1"
).fetchone()
print(
    f"id={row[0]} pair={row[1]} open_rate={row[2]:.2f} close_rate={row[3]:.2f} "
    f"amount={row[4]:.8f} profit_abs={row[5]:+.4f} exit_reason={row[6]} closed_at={row[7]}"
)
PY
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
  # set -m: a background job in a non-interactive shell otherwise inherits SIGINT
  # set to SIG_IGN, which Python preserves, making the bot ignore Ctrl-C/stop.
  # setsid detaches the bot from this shell's process group; the child writes its
  # own PID so the pidfile is correct even if setsid forks.
  set -m
  setsid bash -c 'echo $$ > "$1"; shift; exec "$@"' _ "$PIDFILE" \
    "$FT" trade \
      --userdir "$USERDIR" \
      --config "$CONFIG" \
      --strategy "$(strategy_name)" \
      --db-url "sqlite:///$DB" \
      >> "$LOG" 2>&1 < /dev/null &
  set +m

  local i
  for ((i = 1; i <= READY_TIMEOUT; i++)); do
    sleep 1
    if ! pid="$(running_pid)"; then
      echo "bot exited during startup; last log lines:" >&2
      tail -n 20 "$LOG" >&2
      return 1
    fi
    if grep -q 'Bot heartbeat' "$LOG" 2>/dev/null; then
      echo "started: pid $pid, $(strategy_name), $EXCHANGE $PAIR $TIMEFRAME, dry-run wallet $DRY_RUN_WALLET USDT"
      echo "log: $LOG"
      return 0
    fi
  done
  echo "error: no heartbeat within ${READY_TIMEOUT}s; last log lines:" >&2
  tail -n 20 "$LOG" >&2
  return 1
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

cmd_run() {
  local secs="${1:-120}"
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

  local errors detail
  errors="$(error_count)"
  detail="$(db_latest_closed)"
  cmd_status || true
  cmd_stop

  if ((closed == 0)); then
    echo "FAIL: no closed trade within ${secs}s (entry and/or exit did not complete)" >&2
    return 1
  fi
  if ((errors > 0)); then
    echo "FAIL: $errors error line(s) in $LOG" >&2
    grep -E ' - ERROR - |Traceback' "$LOG" | tail -n 5 >&2
    return 1
  fi
  echo "PASS: $closed simulated trade(s) entered and closed in sqlite -> $detail"
  return 0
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

  local exchange
  local failed=()
  for exchange in $candidates; do
    echo "=== verify-any: $exchange ==="
    # Cheap gate first, same ccxt the engine uses: skips geo-blocked venues in
    # seconds instead of burning a full verify timeout on a dead endpoint.
    if ! PAIR="$PAIR" EXCHANGE="$exchange" bash "$ROOT/scripts/freqtrade-pick-exchange.sh" > /dev/null; then
      echo "skip $exchange: unreachable from this host (probe failed)" >&2
      failed+=("$exchange: probe")
      continue
    fi
    if ( EXCHANGE="$exchange"; cmd_verify "$secs" ); then
      echo "PASS: live loop verified on $exchange"
      return 0
    fi
    echo "fallthrough: $exchange failed verify, trying next candidate" >&2
    failed+=("$exchange: verify")
  done

  echo "FAIL: live loop did not verify on any candidate (${failed[*]:-no candidates})" >&2
  return 1
}

COMMAND=""
SECONDS_ARG=""
for arg in "$@"; do
  case "$arg" in
    --force-entry) FORCE_ENTRY=1 ;;
    start | status | logs | stop | reset | run | verify | verify-any) COMMAND="$arg" ;;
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
  verify-any) cmd_verify_any "${SECONDS_ARG:-120}" ;;
  *) usage; exit 2 ;;
esac
