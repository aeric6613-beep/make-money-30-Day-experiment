"""Strategy for the offline stop-loss gate (scripts/freqtrade-dryrun.sh verify-stoploss).

Enters once on the first candle and never signals an exit, so the only way out is the
engine's stop-loss rule. ROI is unreachable on purpose: this run exists to prove the
stop-loss path, not the ROI path (RoiExitStrategy covers that on the live loop).
"""

from pandas import DataFrame

from freqtrade.strategy import IStrategy


class StopLossExitStrategy(IStrategy):
    INTERFACE_VERSION = 3
    timeframe = "5m"
    can_short = False
    startup_candle_count = 0

    # Unreachable ROI, so nothing but the stop can close the trade.
    minimal_roi = {"0": 100.0}
    stoploss = -0.02
    trailing_stop = False

    def populate_indicators(self, dataframe: DataFrame, metadata: dict) -> DataFrame:
        return dataframe

    def populate_entry_trend(self, dataframe: DataFrame, metadata: dict) -> DataFrame:
        # One entry only: the fixed fixture moves adversely right after it, and a
        # second entry would make "exactly one trade" meaningless.
        dataframe["enter_long"] = 0
        dataframe.loc[dataframe.index[0], "enter_long"] = 1
        dataframe["enter_tag"] = "fixture-entry"
        return dataframe

    def populate_exit_trend(self, dataframe: DataFrame, metadata: dict) -> DataFrame:
        return dataframe
