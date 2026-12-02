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
