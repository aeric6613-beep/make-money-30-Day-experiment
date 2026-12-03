"""Harness strategy: one forced long entry, then a normal ROI exit.

The entry side is the same DB-state-gated signal as ``ForceEntryStrategy``: it fires
only while no trade exists, so exactly one round trip is produced per run, even across
restarts or strategy re-evaluations.

The exit side is deliberately *not* a signal. ``populate_exit_trend`` never sets an
exit flag, so the trade can only close through freqtrade's own exit machinery, and
``minimal_roi`` holds a negative threshold: ``min_roi_reached()`` is
``current_profit > roi``, so the ROI exit fires on the first evaluation after entry
and the row is closed with ``exit_reason=roi``.

A negative ROI is a "release as soon as profit is above -1%" rule, not a profit
target. It still goes through the real ROI path (ROI price/time bookkeeping, exit
signal evaluation, market exit order), while being independent of which way the price
moves in the few seconds the trade is open — a price-dependent threshold would make
the CI gate a coin flip.

5-minute timeframe with ``process_only_new_candles = False`` means freqtrade evaluates
the strategy on every loop iteration. Nothing here is a real strategy: it must never be
used for live trading.
"""

from pandas import DataFrame

from freqtrade.persistence import Trade
from freqtrade.strategy import IStrategy


class RoiExitStrategy(IStrategy):
    INTERFACE_VERSION = 3
    timeframe = "5m"
    can_short = False
    process_only_new_candles = False
    startup_candle_count = 0
    minimal_roi = {"0": -0.01}
    stoploss = -0.10

    def populate_indicators(self, dataframe: DataFrame, metadata: dict) -> DataFrame:
        return dataframe

    def populate_entry_trend(self, dataframe: DataFrame, metadata: dict) -> DataFrame:
        if not Trade.get_trades_proxy(is_open=None):
            dataframe["enter_long"] = 1
            dataframe["enter_tag"] = "forced"
        return dataframe

    def populate_exit_trend(self, dataframe: DataFrame, metadata: dict) -> DataFrame:
        # No exit signal on purpose: the ROI rule must be what closes the trade.
        return dataframe
