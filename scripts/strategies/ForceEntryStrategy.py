"""Harness strategy: force a long entry so the simulated order path runs.

Unlike the bundled SampleStrategy this needs no indicator signal, so the dry-run
harness can exercise entry, fill, exit and sqlite persistence within seconds. The
ROI/stoploss table then closes the trade like a normal one.

5-minute timeframe with ``process_only_new_candles = False`` means freqtrade
evaluates the strategy on every loop iteration instead of waiting for a candle close.
Nothing here is a real strategy: it must never be used for live trading.
"""

from pandas import DataFrame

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
        dataframe["enter_long"] = 1
        dataframe["enter_tag"] = "forced"
        return dataframe

    def populate_exit_trend(self, dataframe: DataFrame, metadata: dict) -> DataFrame:
        dataframe["exit_long"] = 0
        return dataframe
