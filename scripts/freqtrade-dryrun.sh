#!/usr/bin/env bash
# Dry-run trading harness for the vendored freqtrade engine.
#
# Runs the real bot loop (exchange websockets/REST, candle processing, strategy,
# order simulation, persistence) with dry_run=true against live public market data.
# No exchange account or real funds are involved: freqtrade simulates fills against
# its dry-run wallet.
#
# Usage:
#   bash scripts/freqtrade-dryrun.sh start       # background (setsid, survives the shell)
#   bash scripts/freqtrade-dryrun.sh status      # pid, uptime, heartbeat, log tail
#   bash scripts/freqtrade-dryrun.sh logs        # follow the log
#   bash scripts/freqtrade-dryrun.sh stop        # graceful SIGINT, then wait
#   bash scripts/freqtrade-dryrun.sh reset       # stop + wipe dry-run state
#   bash scripts/freqtrade-dryrun.sh run [secs]  # start, watch, report, stop (default 120)
#
# Env overrides: EXCHANGE PAIR TIMEFRAME STAKE_AMOUNT DRY_RUN_WALLET MAX_OPEN_TRADES
#                READY_TIMEOUT
#
# Prerequisites: bash scripts/fetch-freqtrade.sh --install
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FT="$ROOT/.venv-freqtrade/bin/freqtrade"
USERDIR="$ROOT/var/freqtrade-dryrun"
CONFIG="$USERDIR/config_dryrun.json"
STRATEGY="SampleStrategy"
PIDFILE="$USERDIR/freqtrade.pid"
LOG="$USERDIR/logs/dryrun.log"
DB="$USERDIR/tradesv3.dryrun.sqlite"

EXCHANGE="${EXCHANGE:-okx}"
PAIR="${PAIR:-BTC/USDT}"
TIMEFRAME="${TIMEFRAME:-5m}"
STAKE_AMOUNT="${STAKE_AMOUNT:-100}"
DRY_RUN_WALLET="${DRY_RUN_WALLET:-1000}"
MAX_OPEN_TRADES="${MAX_OPEN_TRADES:-3}"
READY_TIMEOUT="${READY_TIMEOUT:-90}"

die() { echo "error: $*" >&2; exit 1; }

require_engine() {
  [[ -x "$FT" ]] || die "$FT not found. Run: bash scripts/fetch-freqtrade.sh --install"
  [[ -f "$ROOT/vendor/freqtrade/pyproject.toml" ]] || die "vendor/freqtrade missing. Run scripts/fetch-freqtrade.sh"
}

write_config() {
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
  "process_only_new_candles": true,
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
  "internals": { "process_throttle_secs": 5, "heartbeat_interval": 10 },
  "dataformat_ohlcv": "feather",
  "dataformat_trades": "feather"
}
JSON
  # Bundled example strategy: real indicators (TA-Lib / ft-pandas-ta) and signals.
  cp -f "$ROOT/vendor/freqtrade/freqtrade/templates/sample_strategy.py" \
        "$USERDIR/strategies/$STRATEGY.py"
}

running_pid() {
  [[ -f "$PIDFILE" ]] || return 1
  local pid
  pid="$(cat "$PIDFILE" 2>/dev/null || true)"
  [[ "$pid" =~ ^[0-9]+$ ]] || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  echo "$pid"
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
      --strategy "$STRATEGY" \
      --db-url "sqlite:///$DB" \
      > "$LOG" 2>&1 < /dev/null &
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
      echo "started: pid $pid, $EXCHANGE $PAIR $TIMEFRAME, dry-run wallet $DRY_RUN_WALLET USDT"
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
    [[ -f "$LOG" ]] && { echo "--- last log lines ---"; tail -n 5 "$LOG"; }
    return 1
  fi
  echo "status: running (pid $pid)"
  echo "uptime: $(ps -o etime= -p "$pid" | tr -d ' ')"
  echo "heartbeats: $(grep -c 'Bot heartbeat' "$LOG" 2>/dev/null || true)"
  echo "trade signals: $(grep -cE 'Buy signal|Long signal|Short signal|signal found' "$LOG" 2>/dev/null || true)"
  echo "errors: $(grep -cE ' - ERROR - |Traceback' "$LOG" 2>/dev/null || true)"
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
  for ((i = 1; i <= 15; i++)); do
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
    printf '  %ss: heartbeats=%s errors=%s\n' "$i" \
      "$(grep -c 'Bot heartbeat' "$LOG" 2>/dev/null || true)" \
      "$(grep -cE ' - ERROR - |Traceback' "$LOG" 2>/dev/null || true)"
  done
  if ((secs % 10 != 0)); then sleep $((secs % 10)); fi
  cmd_status || true
  cmd_stop
}

case "${1:-}" in
  start) cmd_start ;;
  status) cmd_status ;;
  logs) tail -f "$LOG" ;;
  stop) cmd_stop ;;
  reset) cmd_reset ;;
  run) cmd_run "${2:-120}" ;;
  *)
    sed -n '2,20p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
    exit 2
    ;;
esac
