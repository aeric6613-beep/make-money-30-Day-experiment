# Vendored engine: freqtrade

Third-party crypto trading engine, cloned into `vendor/freqtrade/` so it can be driven
directly (backtesting, hyperopt, dry-run trading, REST API) without depending on a
PyPI release.

## Provenance

| Field | Value |
| --- | --- |
| Upstream | https://github.com/freqtrade/freqtrade |
| Commit | `e0ccc1c9e514cd6fa7720ccc632f1160ae872e3c` |
| Commit date | 2026-11-30 |
| Commit subject | `fix(ci): release flow trigger on stable push` |
| Version string | `2026.11-dev-e0ccc1c` |
| Python | `>=3.12` (this host: 3.12.3) |
| Source size | ~37 MB working tree |

The pin lives in `vendor/freqtrade.pin` (tracked). `vendor/freqtrade/` itself is
**not** tracked, so the pin file is the source of truth.

## Reproducing

```bash
bash scripts/fetch-freqtrade.sh            # source at the pinned commit
bash scripts/fetch-freqtrade.sh --install  # + .venv-freqtrade editable install
```

The script fetches by commit SHA, so the checkout is identical even after upstream's
`develop` branch moves. It is idempotent: an existing checkout at the pin is left
alone, a drifted one is moved back to the pin.

Equivalent by hand:

```bash
git init vendor/freqtrade
git -C vendor/freqtrade remote add origin https://github.com/freqtrade/freqtrade.git
git -C vendor/freqtrade fetch --depth 1 origin <COMMIT>
git -C vendor/freqtrade checkout --detach FETCH_HEAD
python3 -m venv .venv-freqtrade
.venv-freqtrade/bin/pip install -e vendor/freqtrade
```

The install needs no system `ta-lib`: `TA-Lib==0.8.3.post1` ships a manylinux wheel
with the C library bundled. Full install takes roughly two minutes and ~250 MB in
`.venv-freqtrade/`.

## Smoke test (verified on this host)

```bash
bash scripts/freqtrade-smoke-test.sh
```

It writes scratch state under `var/freqtrade/` (gitignored), downloads real OHLCV and
backtests the bundled `SampleStrategy`. Observed run on 2026-12-02:

- Exchange `okx`, `BTC/USDT`, `1h`, 4,437 candles, timerange `20260601-20261201`
- 20 trades, 17 win / 3 loss (85% win rate), total profit **−1.38%** (−13.83 USDT on a
  1,000 USDT dry-run wallet), avg trade duration 3d 17h
- Exits: 17 ROI, 3 stop-loss

So the engine, its indicator stack (TA-Lib / ft-pandas-ta) and the data layer all work
here. The sample strategy is a code example, not a profitable system — the negative
result is expected and says nothing about the engine's correctness.

Exchange notes for this host: Binance API returns HTTP 451 (geo-blocked); Kraken's
ccxt adapter refuses historic klines unless you use `--dl-trades`; OKX works and
supplies ~180 days of 1h candles. Override with
`EXCHANGE=... PAIR=... TIMEFRAME=... TIMERANGE=...`.

## Dry-run trading harness (live loop, no funds)

```bash
bash scripts/freqtrade-dryrun.sh verify 90   # forced entry, asserts sqlite row, gates on errors
bash scripts/freqtrade-dryrun.sh verify-exit 90  # same gate, trade must close via the ROI rule
bash scripts/freqtrade-dryrun.sh start       # background bot, detached (setsid)
bash scripts/freqtrade-dryrun.sh status      # pid, uptime, heartbeats, signals, errors, trades, log tail
bash scripts/freqtrade-dryrun.sh logs        # follow the log
bash scripts/freqtrade-dryrun.sh stop        # graceful SIGINT, escalates to SIGTERM
bash scripts/freqtrade-dryrun.sh run 120     # start, watch for N seconds, report, stop
bash scripts/freqtrade-dryrun.sh reset       # stop + wipe sqlite DB and log
bash scripts/freqtrade-dryrun.sh summary     # markdown table of the last verify-any
bash scripts/freqtrade-dryrun.sh self-test   # gate self-test: no engine, no network
```

`verify` is the CI-style gate: it resets state, runs the harness strategy
`scripts/strategies/ForceEntryStrategy.py`, polls the sqlite DB until a **closed**
trade row appears, stops the bot, then exits 0 only if both order sides completed
(`is_open = 0` with `close_rate` and `exit_reason` populated), the log shows no
errors, and the trade exited through the path the gate asked for
(`exit_reason=forced_exit`). It also checks the row's identity, not just its exit
reason: `pair` must be the configured pair, `exchange` the venue the run was pointed
at, `amount` filled at roughly the configured stake, and `close_rate` within 10% of
`open_rate`. A closed row with the right exit reason could otherwise still be the
wrong trade — another pair, a stale venue, an unfilled amount or a nonsense fill
price — and the gate would call it a pass (`row_verdict`). The harness strategy enters
once (only while no trade exists) and exits only while a trade is open, which also
avoids freqtrade ignoring entries that arrive on the same candle as an exit signal. `run` also exits non-zero
when the bot logged a ` - ERROR - ` line or a traceback during the window, and when
the process dies early. Both commands print the captured error count.

`verify-exit` is the same gate with a different exit path: it runs
`scripts/strategies/RoiExitStrategy.py`, which never sets an exit signal, and requires
`exit_reason=roi`. So a closed row is not enough — a regression that stops freqtrade's
ROI rule from closing a trade fails the gate instead of hiding behind the forced exit.
ROI is the only normal exit path the live gate can prove; the stop-loss path is covered
by the separate offline backtest gate (`verify-stoploss`, see below) because on live
data it cannot be made deterministic.

All harness orders use market order types, so dry-run fills happen immediately instead
of waiting for a limit price to cross. Freqtrade rejects market orders unless both
pricing blocks use `price_side: "other"`, so the generated config sets that. This is
simulation only: `dry_run: true`, no keys, no funds.

`--force-entry` is accepted by `start` and `run` too, for when the order path itself
is the thing being exercised.

This exercises the parts a backtest cannot: worker startup, live candle streaming,
strategy evaluation in `RUNNING` state, the trade simulator and sqlite persistence.
No keys are set and `dry_run: true`, so every fill is simulated against the
`DRY_RUN_WALLET` (default 1,000 USDT).

Observed run on 2026-12-02: `verify 90` produced one simulated OKX `BTC/USDT` trade
that both opened and closed in sqlite — `id=1`, `open_rate=59212.10`,
`close_rate=59220.30`, `exit_reason=forced_exit`, `profit_abs=-0.2862` (fees only,
0.01% round trip), `is_open=0` — with both `entry_fill` and `exit_fill` events in the
log, 0 errors and exit code 0. `run 45` showed state `RUNNING`, five heartbeats at
10s intervals, 0 errors, a clean SIGINT stop and no leftover process.

Harness details worth knowing:

- Scratch state is `var/freqtrade-dryrun/` (gitignored): generated config, copied
  strategy, log, pidfile and `tradesv3.dryrun.sqlite`. The offline stop-loss gate keeps
  its own state in `var/freqtrade-backtest/` (config, copied fixture and strategy,
  `logs/backtest.log`, `backtest_results/`), so it never touches live state and its
  results cannot leak into the live gate.
- `initial_state: "running"` is set explicitly; freqtrade otherwise defaults to
  `STOPPED` when the key is absent, and the loop only idles there.
- The launcher enables job control (`set -m`) before backgrounding, because a
  background job in a non-interactive shell inherits `SIGINT`/`SIGQUIT` as ignored and
  Python keeps that, which makes the bot ignore `stop`/Ctrl-C.
- `internals.heartbeat_interval` defaults to 60s; the harness sets 10s so short runs
  visibly prove liveness. `process_throttle_secs` stays at 5s.
- Env overrides: `EXCHANGE PAIR TIMEFRAME STAKE_AMOUNT DRY_RUN_WALLET
  MAX_OPEN_TRADES READY_TIMEOUT VERIFY_ANY_BUDGET`.
- `verify-any` exits 3 when it never reached the gate at all: every candidate was
  rejected by the ccxt probe. That separates "this host cannot see the venue" from
  "the loop is broken", which is what lets the OKX CI job stay non-blocking for a
  geo-block while a verify failure still fails the run. A budget-truncated run exits
  1, because the harness, not the environment, stopped it.
- `verify-any` runs under one wall clock for all candidates: `VERIFY_ANY_BUDGET`
  (default 720s). Each candidate gets `min(secs, time left)`, and once fewer than
  `MIN_VERIFY_SLICE` (default 30s) remain no further attempt is started — the
  remaining venues are archived as `skipped: verify-any <n>s time budget exhausted`
  and the run exits 1 with `not reached in <n>s budget: ...`. A slow runner therefore
  reports which venues it never tried, instead of being killed at the CI job timeout
  with no verdict.
- The ROI gate's determinism comes from the strategy, not from the market: the ROI
  threshold is negative (`minimal_roi = {"0": -0.01}`), and freqtrade's
  `min_roi_reached()` is `current_profit > roi`, so the engine's ROI exit fires on the
  first evaluation after entry regardless of price direction. A price-dependent
  threshold would turn the CI gate into a coin flip. It still exercises the real path
  (ROI bookkeeping, exit scheduling, market exit order), unlike a stop-loss test which
  needs a 10% move.
- Stop-loss exits are **not** part of the live gate, because against live public data
  they cannot be made deterministic. The engine always places the stop on the losing
  side of the price —
  `Trade.adjust_stop_loss()` computes `current_price * (1 - abs(stoploss / leverage))`
  rounded up to a tick for a long, a `custom_stoploss` value goes through the same
  `abs()` formula (and a `0.0` return is dropped by the truthiness check in
  `ft_stoploss_adjust()`), and `ft_stoploss_reached()` only fires when
  `trade.stop_loss >= current_rate`. No strategy or config can put the stop at or above
  the entry price, so the exit can only happen once the market trades through the stop.
  Measured on this host with `stoploss = -0.0002` (0.02%), `minimal_roi` unreachable and
  no exit signal: three 40s runs produced `exit_reason=stop_loss` twice and a
  still-open trade once. Same config, same venue, same window, different outcome — such
  a gate would be flaky rather than red when the exit is broken.
- The stop-loss path is covered instead by `verify-stoploss`, an offline backtest kept
  outside the live gate. `scripts/backtest-fixtures/btc_usdt_5m.json` holds five
  positional `[date_ms, open, high, low, close, volume]` candles (synthetic, so the
  adverse move is guaranteed rather than downloaded): the first candle is flat at 100,
  entry fills at the second candle's open (100.20), and the third candle's low (97.00)
  trades through the 98.20 stop. `StopLossExitStrategy` enters once, never signals an
  exit and sets an unreachable ROI (100), so a closed trade can only come from the
  stop. The gate asserts the exported summary holds exactly one trade, that its only
  exit reason is `stop_loss`, that the trade lost about 2% (a break-even "stop" would
  mean the stop sat on the winning side) and that the run logged no ERROR lines. A
  broken stop-loss path fails here instead of going untested, and the live gate stays
  deterministic. The engine still loads venue market metadata through ccxt even for a
  backtest, so the gate tries `okx kraken coinbase` and exits 3 (CI warns, does not
  fail) when none is reachable; every price it trades is local, so the verdict and the
  exit reason do not depend on the venue or on where the market moves. Venue precision
  can shift the recorded loss by a few basis points (0.02% on OKX, 0.025% on Kraken in
  local runs), which is why the gate checks a band around the fixture's stop distance
  rather than one exact percentage.
- `verify-any` requires both gates from the venue it selects: forced entry/exit first,
  then the ROI gate on that same venue. It does not fall through after an ROI failure,
  because the forced run already proved the venue works — a failure there is engine or
  strategy logic, and retrying a different venue would only mask it.
- Signals depend on candle closes; a 45s window may legitimately show zero entries.
  Use `reset` between experiments so simulated trades and wallet history do not carry
  over. This is still not a profitability test.
- `verify-any` archives every attempt to
  `var/freqtrade-dryrun/logs/attempts/verify-<exchange>.log`, because all candidates
  share (and `cmd_reset` truncates) one live log — without the archive a red run would
  keep only the last venue's evidence. Venues skipped by the probe get a one-line note
  instead of a log. The directory is cleared at the start of each `verify-any`.
- The same directory holds `results.tsv`, one line per candidate (`venue`, outcome,
  seconds, detail) with outcomes `verified`, `verify-failed`, `probe-skipped` and
  `budget-skipped`. The accepted venue gets a second line labelled `<venue> (roi)` for
  its ROI-gate run. `summary` renders it as Markdown naming the venue that verified;
  the workflow appends that to `$GITHUB_STEP_SUMMARY`, so a green run is auditable
  from the run page without opening the artifact.
- `run` and `verify` (so every `verify-any` candidate) install an `EXIT`/`INT`/`TERM`
  trap that stops the bot. A cancelled CI job or a Ctrl-C therefore cannot leave a
  detached `setsid` process holding the sqlite lock for the next run to trip over;
  the harness exits 130 with `interrupted; stopping the bot` on the signal path.
- `self-test` exercises the gate's verdict function and error matcher against
  temporary logs: a clean log plus a closed trade must pass, the same log with an
  injected ` - ERROR - ` or `Traceback` must fail and quote that line, and a missing
  closed trade must fail. It needs no engine, network or exchange, and CI runs it
  before the install so a broken matcher fails in seconds instead of after 15 minutes.
  It also pins the two things CI's tolerance is built on, both pure and network-free:
  `budget_slice` (cap, clamp to the time left, refuse an attempt it cannot fit) and
  `unverified_status` (probe-only rejections are 3; a walk that reached the gate and
  failed, or was cut off by our own budget, is 1). That keeps the OKX job's geo-block
  tolerance from quietly widening into a pass for a genuine primary-venue failure. It
  also pins the offline stop-loss verdict (`stoploss_verdict`): one `stop_loss` trade at
  -2.29% passes, while an ROI exit, no trade at all, or a -0.05% break-even "stop"
  fails, so the backtest gate cannot decay into a green run that proves nothing. The
  row-identity assertions are pinned the same way: a matching row passes, while a wrong
  pair, a wrong venue, a zero amount and a zero/implausible close price each fail.

## Live mode (real funds, gated)

`bash scripts/freqtrade-dryrun.sh live` runs the same engine with `dry_run: false`: real
orders, real funds. It is scaffolding, not a recommendation — nothing about the harness
strategies, the risk settings or this repo's supervision makes live trading safe, and it
is refused unless it is asked for explicitly:

```bash
export FREQTRADE__EXCHANGE__KEY=...      # environment only, never a file
export FREQTRADE__EXCHANGE__SECRET=...
export LIVE_STRATEGY=MyLiveStrategy      # must exist in var/freqtrade-live/strategies/
export LIVE_MAX_EXPOSURE=100             # USDT: stake x max_open_trades x leverage
export LIVE_MAX_LEVERAGE=1               # spot only; see the leverage ceiling below
CONFIRM_LIVE=1 bash scripts/freqtrade-dryrun.sh live
bash scripts/freqtrade-dryrun.sh live-status
bash scripts/freqtrade-dryrun.sh live-stop
```

- Separate state: `var/freqtrade-live/` (gitignored) holds `config_live.json`,
  `logs/live.log`, `freqtrade-live.pid` and `tradesv3.live.sqlite` — a different
  userdir, log, pidfile and DB from the dry-run harness. `reset` deletes only the
  dry-run DB, so it cannot erase a real trade; no dry-run gate can read or truncate the
  live log. The live log is appended to rather than truncated, because a restart must
  not destroy the record of orders that actually executed.
- Keys come from the environment only. The engine merges `FREQTRADE__*` variables over
  the loaded config and validates afterwards (`Configuration.load_config`), so
  `FREQTRADE__EXCHANGE__KEY` / `__SECRET` (plus `__PASSWORD` on venues that need an API
  passphrase) are enough and `freqtrade` never needs a key in the file. The generated
  live config carries `"key": ""` and `"secret": ""`; the guard refuses to start when
  either variable is empty, and it holds only presence flags, so no key value is ever
  printed or passed around.
- Three refusals before anything starts, all in `live_guard`: `CONFIRM_LIVE=1` must be
  set; both credential variables must be non-empty; `LIVE_STRATEGY` must be set, must
  not be one of the harness fixtures (`ForceEntryStrategy`, `RoiExitStrategy`,
  `StopLossExitStrategy`, `SampleStrategy` — they enter and exit continuously or wait
  for a fixed clock), and its `.py` must already exist in the live userdir. The harness
  never copies a fixture into live.
- Hard exposure cap, checked after `live_guard`: `stake_amount x max_open_trades x
  leverage` must not exceed `LIVE_MAX_EXPOSURE` (USDT, default 100), so the dry-run
  defaults (100 x 3 x 1 = 300) refuse to start live until the operator picks a size.
  The refusal names the whole product and the cap. `exposure_verdict` is pure and
  self-tested: exactly at the cap passes, a cent over fails, leverage multiplies (50 x
  1 x 2 = 100 fits a 100 cap, 100 x 2 x 2 = 400 does not), and a non-numeric stake, a
  non-numeric or sub-1 leverage ceiling, or a negative/unlimited `MAX_OPEN_TRADES` is
  rejected instead of multiplied.
- Leverage ceiling, `LIVE_MAX_LEVERAGE`, checked before the cap because it decides the
  factor the cap uses. The engine takes leverage from the strategy's `leverage()`
  callback and clamps it only to the exchange maximum, and only outside spot mode
  (`FreqtradeBot._get_valid_enter_price_and_stake`); there is no config value it could
  be clamped to, so a shell harness cannot bound it at runtime. Live therefore writes
  `"trading_mode": "spot"` (leverage structurally 1) and `leverage_guard` refuses the
  two ways around that pin: a declared `LIVE_MAX_LEVERAGE` above 1, and
  `FREQTRADE__TRADING_MODE` / `FREQTRADE__MARGIN_MODE` overrides, which would otherwise
  switch the engine into futures behind the generated config. The refusal says so and
  points at `LIVE_MAX_EXPOSURE` for sizing instead. A strategy cannot multiply real
  exposure past the cap because it never gets leverage to multiply with.
- Environment overrides refused: the checks above bound what the harness writes, but
  freqtrade deep-merges `FREQTRADE__*` over the config it loads, so a variable in the
  operator's environment replaces the checked value after the check.
  `FREQTRADE__STAKE_AMOUNT` / `FREQTRADE__MAX_OPEN_TRADES` would leave the cap passing on
  numbers the bot never runs with, and `FREQTRADE__DRY_RUN` would turn a verified live
  start into a simulation that still looks live (even `false` is refused: the harness
  judges the variable, not the value). `env_override_guard` refuses all three when set,
  names the variable and the generated config value it would replace, and points at the
  harness variable to set instead; self-test 13 covers it alongside the cap and leverage
  cases. Credentials (`FREQTRADE__EXCHANGE__KEY` / `__SECRET`) are the one part of the
  environment the live path is meant to read, and the only values it never writes.
- One implementation, not two: `write_config` emits both configs, switched by
  `HARNESS_MODE`, which `set_live_paths` sets in the same call that retargets the paths,
  and `launch_bot` + `wait_for_ready` start both bots. The only branches are the fields
  real funds require, so the dry-run gates exercise the same order types, pricing,
  startup and readiness path the live bot uses. The dry config is byte-identical to what
  the gates wrote before live mode existed.
- Config differences from dry-run beyond `dry_run: false`: no `dry_run_wallet`, and
  `stoploss_on_exchange: true`, so the stop is an exchange-side order instead of a
  process that has to stay up. Market order types, the `other` pricing side and the 10s
  heartbeat are shared with the dry-run config.
- `live-status` and `live-stop` read the live pidfile, so they cannot signal the dry-run
  bot (`status`/`stop` cannot signal the live one either). Readiness ignores log lines
  from earlier launches, since the live log is appended, not truncated.
- `self-test` pins the live guard with no engine and no keys: no confirmation, missing
  key/secret, no strategy, a harness fixture and a missing strategy file are each
  refused, a complete start passes, the live paths differ from the dry-run paths, and
  the config it writes has `dry_run: false`, no dry-run wallet, an exchange-side stop
  and no credential in it (injected fake values must not appear). It also pins the
  exposure cap's boundary arithmetic (including the leverage factor) and its refusals,
  and the leverage guard (spot passes; a ceiling above 1, a futures trading-mode
  override, a margin-mode override and a non-numeric or sub-1 ceiling are refused), so
  the cap cannot quietly become advisory.
- Still not covered by any gate, and outside this scaffold: a real order path,
  reconciliation against the exchange, alerting, and a kill switch beyond `live-stop`.
  No CI job runs live mode.

## CI

`.github/workflows/dryrun-verify.yml` runs the gate on pull requests and pushes that
touch the harness, the pin, or the vendoring docs, on manual dispatch, and **nightly at
04:17 UTC** (`schedule`), because nothing else fires without a commit: an exchange
endpoint can drift and break the live loop while every gate stays green on the last
commit that touched it. Scheduled runs get their own concurrency group, so a push
neither cancels the nightly gate nor is cancelled by it:

All four jobs run on every trigger:

`shellcheck` (runs in seconds): `shellcheck -x` over the four harness scripts
(`fetch-freqtrade.sh`, `freqtrade-dryrun.sh`, `freqtrade-pick-exchange.sh`,
`freqtrade-smoke-test.sh`). Legacy `scripts/publish-registry.sh` and the one-off
submission helpers are excluded on purpose — they predate this gate and one of them
still `cd`s into another machine's home. The harness has no suppressions except one
`SC2016` on the intentional single-quoted `setsid bash -c` payload, where the child
shell must expand `$$`/`$1`/`$@` itself.

`verify-live-loop` (the required job):

1. `scripts/freqtrade-dryrun.sh self-test` first, before anything is installed: it
   proves the error matcher still fails on an injected ` - ERROR - ` line, so a broken
   pattern cannot silently turn the gate into a rubber stamp
2. `scripts/fetch-freqtrade.sh --install` on Python 3.12 (pip downloads cached, venv
   rebuilt every run so a stale editable install cannot mask a bad checkout)
3. `scripts/freqtrade-dryrun.sh verify-any 120` walks the candidate list in order
   (`CANDIDATES`, default `okx kraken bybit gateio kucoin coinbase`). Each candidate is first
   probed through the engine's own ccxt (load markets, fetch five real candles for the
   pair) and then put through the full verify gate, so a venue is only accepted if
   freqtrade itself can run the loop there. The venue that passes is then put through
   the ROI gate as well, so both the forced and the normal exit path are covered by a
   green run
4. probe failures (US geo-block) and verify failures (freqtrade-level rejection,
   transient outage) both fall through to the next candidate; the job goes red only
   when every candidate fails, and the failure names the stage for each one
5. the whole walk runs under `VERIFY_ANY_BUDGET=720` (12 minutes), so a runner that is
   slow or stuck exits 1 with the venues it never reached instead of dying at the
   20-minute `timeout-minutes`
6. uploads the live log and `var/freqtrade-dryrun/logs/attempts/` as an artifact,
   always — one archived log (or probe-skip note) per candidate, so a red run explains
   every venue it rejected rather than only the one that ran last
7. writes a step summary (`if: always()`), regardless of how the gate exited: which
   venue verified (or that none did), then a row per candidate with its outcome,
   seconds spent and why it ended — the run page alone answers "what actually ran?"

`verify-primary-venue`: the same install and `verify-any 120` with `EXCHANGE=okx`,
which pins the candidate list to the one venue and disables fall-through, plus its own
`freqtrade-dryrun-log-okx` artifact. The job above only proves that *some* venue
works, so without this one a regression that breaks OKX — the harness default and what
local runs use — would go unnoticed as long as a fallback venue still passed.

It is stage-aware rather than blanket non-blocking. `verify-any` exits 3 only when no
candidate ever reached the gate because every venue was rejected by the ccxt probe
(geo-block or outage); the workflow turns that one code into a `::warning` and exits
0. Any other non-zero code — probe fine but no closed trade, an ` - ERROR - ` line, a
bad budget — fails the job, so a genuine primary-venue regression turns the run red
instead of hiding behind a green fallback. There is no `continue-on-error` on the job:
a blanket tolerance would have swallowed exactly the failure this job exists to catch.
It also writes its own step summary, so the OKX row shows whether the venue verified
or merely warned as probe-blocked.

`verify-stoploss-backtest` covers the exit path the live gate cannot prove
deterministically. It installs the same engine, then runs
`scripts/freqtrade-dryrun.sh verify-stoploss`: a backtest of `StopLossExitStrategy`
over `scripts/backtest-fixtures/btc_usdt_5m.json`, a committed five-candle fixture
whose third candle trades 3% below the entry, so the stop is hit by construction. The
gate requires exactly one trade, `stop_loss` as its only exit reason, a loss of about
2% and no ERROR lines; anything else fails the job. It is a separate job on purpose:
the live gate must not depend on market luck, and this one must not depend on a
working live loop. Market metadata still comes from ccxt, so `verify-stoploss` tries
`okx kraken coinbase`, and exit 3 (no venue reachable) becomes a `::warning` rather
than a red run — the same environment tolerance as the OKX job, with every price it
trades coming from the fixture either way. A stop that never fires is not silently
accepted: the backtest's closing `force_exit` at the end of the fixture fails the
exit-reason assertion.

GitHub runners are US-hosted and venues geo-block US IPs (Binance answers 451 from
this host), so CI must not hardcode one exchange. The repo variable
`FREQTRADE_DRYRUN_PAIR` (default `BTC/USDT`) changes the pair. Setting
`FREQTRADE_DRYRUN_EXCHANGE` pins CI to a single venue and deliberately disables
fall-through, for when a specific exchange is what is being tested.

Fallback paths verified end to end on 2026-12-02:

- `CANDIDATES="binance kraken"`: the probe rejected Binance (`ExchangeNotAvailable`,
  HTTP 451) and Kraken passed the full gate — one simulated trade entered at 59,340.60
  and closed at 59,339.60, stored with `exchange=kraken`, `exit_reason=forced_exit`,
  0 errors, exit code 0. The alternate venue works through freqtrade, not just ccxt.
- verify-level fall-through: an injected ` - ERROR - ` line failed OKX's verify
  (`fallthrough: okx failed verify`), Kraken then passed and `verify-any` exited 0.
  Injecting errors into both candidates produced exit 1 with
  `(okx: verify kraken: verify)`, so the gate only goes green when a real loop runs.
- Coinbase sits last in the candidate order because freqtrade does not officially
  list it as supported, but it does pass the full gate here (entry 59,321.63, exit
  59,294.51, closed row in sqlite, 0 errors) and was reached as the fallback with
  `CANDIDATES="binance coinbase"` after Binance was skipped (HTTP 451).

## Updating

```bash
git -C vendor/freqtrade fetch --depth 1 origin develop
git -C vendor/freqtrade log -1 --format='%H %ci %s' origin/develop
# write the new commit into vendor/freqtrade.pin, then:
bash scripts/fetch-freqtrade.sh --install
bash scripts/freqtrade-smoke-test.sh
```

Update the provenance table above when the pin changes.

## License

freqtrade is **GPL-3.0-only** (`vendor/freqtrade/LICENSE`). It is deliberately kept
out of this repository's git history: committing and redistributing the source would
make the combined distribution subject to the GPL. Shipping the pinned source
reference and letting each machine fetch it keeps our own code separate, while
calling the engine over CLI/REST keeps the boundary clean at runtime.

If it is ever committed, `LICENSE` must travel with it and the project's own license
terms need review first.

## Git

`.gitignore` excludes `vendor/freqtrade/`, `.venv-freqtrade/` and `var/freqtrade/`, so
the loop's auto-commits (see `run.sh`) cannot sweep the third-party tree, the venv or
backtest data into a push. `vendor/VENDORING.md` and `vendor/freqtrade.pin` are tracked.
