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
# Exit codes: 0 healthy; 1 startup failure, early exit, logged error or missing
# trade (verify); 2 bad usage; 3 verify-any where every candidate was rejected by
# the ccxt probe, so the gate never ran (geo-block or outage, not a regression).
#
# Env overrides: EXCHANGE PAIR TIMEFRAME STAKE_AMOUNT DRY_RUN_WALLET MAX_OPEN_TRADES
#                READY_TIMEOUT FORCE_ENTRY CANDIDATES VERIFY_ANY_BUDGET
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

write_config() {
  local strategy process_only
  strategy="$(strategy_name)"
  if [[ "$FORCE_ENTRY" == "1" || "$EXIT_MODE" == "roi" ]]; then
    process_only="false"
  else
    process_only="true"
  fi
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
  # The child shell evaluates its own $$/$1/$@, so single quotes are deliberate.
  # shellcheck disable=SC2016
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

  echo "PASS: self-test (closed trade passes; injected ERROR, missing trade, exhausted budget, verify-vs-probe exits, wrong exit path, a wrong-side stop and a mismatched row fail)"
  return 0
}

COMMAND=""
SECONDS_ARG=""
for arg in "$@"; do
  case "$arg" in
    --force-entry) FORCE_ENTRY=1 ;;
    start | status | logs | stop | reset | run | verify | verify-exit | verify-any | verify-stoploss | summary | self-test) COMMAND="$arg" ;;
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
  *) usage; exit 2 ;;
esac
