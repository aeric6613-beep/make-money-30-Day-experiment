"""Harness strategy: one forced long entry, then a forced exit.

Both sides are gated on persisted state rather than on a signal flag:

* entry is signalled only while no trade exists in the database, so exactly one
  round trip is produced per run, even across restarts or strategy re-evaluations;
* exit is signalled only while a trade is actually open, which also avoids emitting
  entry and exit on the same candle (freqtrade ignores entries in that case).

The result is an entry fill followed by a market exit, exercising both sides of the
simulated order path and closing the row in sqlite.

5-minute timeframe with ``process_only_new_candles = False`` means freqtrade
evaluates the strategy on every loop iteration instead of waiting for a candle close.
Nothing here is a real strategy: it must never be used for live trading.
"""

from pandas import DataFrame

from freqtrade.persistence import Trade
from freqtrade.strategy import IStrategy


class ForceEntryStrategy(IStrategy):
    INTERFACE_VERSION = 3
    timeframe = "5m"
    can_short = False
    process_only_new_candles = False
    startup_candle_count = 0
    minimal_roi = {"0": 0.01}
    stoploss = -0.10

    def populate_indicators(self, dataframe: DataFrame, metadata: dict) -> DataFrame:
        return dataframe

    def populate_entry_trend(self, dataframe: DataFrame, metadata: dict) -> DataFrame:
        if not Trade.get_trades_proxy(is_open=None):
            dataframe["enter_long"] = 1
            dataframe["enter_tag"] = "forced"
        return dataframe

    def populate_exit_trend(self, dataframe: DataFrame, metadata: dict) -> DataFrame:
        if Trade.get_open_trade_count() > 0:
            dataframe["exit_long"] = 1
            dataframe["exit_tag"] = "forced_exit"
        return dataframe
