# Intraday Gold/Silver Strategy Specification

This document describes an algorithmic intraday trading strategy for Gold (XAUUSD) and Silver (XAGUSD). The system combines liquidity concepts, market structure, and volume-weighted price references to capture one high-probability trade per day while enforcing strict risk management.

## 1. Inputs and Parameters

| Parameter | Description |
| --- | --- |
| `Instrument` | Trading symbol, e.g., `XAUUSD` or `XAGUSD`. |
| `Timeframe` | Primary chart timeframe for signal evaluation (e.g., 5-minute), with optional lower timeframe for entries (e.g., 1-minute). |
| `Risk_Per_Trade_Percent` | Percentage of account equity risked per trade (default 1%). Position size ensures the loss on stop-out approximates this percentage. |
| `Max_Daily_Loss_Percent` | Daily drawdown cap (default 3%). Trading halts once cumulative daily losses reach the cap. |
| `Trading_Session_Start` / `Trading_Session_End` | GMT-based window when new trades are allowed (e.g., 07:00–16:00 GMT). |
| `Max_Trades_Per_Day` | Trade count limit per day (default 1). |
| `Use_Asia_Session_Range` | Boolean that toggles capturing Asian session high/low as liquidity references. |
| `VWAP_Source` | Session VWAP definition used for directional filter (e.g., VWAP reset at daily open). |
| Optional toggles | Parameters controlling order-block confluence, partial profit management, and time-based exits. |

## 2. Indicators and Data Requirements

* **Price Data (OHLC):** Intraday feed for calculating highs, lows, structure shifts, and price patterns.
* **Session Levels:** Previous day's high (PDH) and low (PDL) plus configurable session highs/lows (e.g., Asia 00:00–05:00 GMT) for liquidity pools.
* **VWAP:** Real-time calculation from session open for filtering trade direction or confirming mean-reversion context.
* **Fair Value Gap (FVG) Detection:** Identify imbalances left by displacement moves; store the gap boundaries and midpoint.
* **Order Block Identification (optional):** Detect last opposing candle before displacement for confluence when overlapping an FVG.

## 3. Session Logic

1. **Session Window Check:** Ignore setups before `Trading_Session_Start` and after `Trading_Session_End`.
2. **Level Initialization:** At session start capture PDH/PDL, and if enabled, Asian range high/low. Additional session ranges (e.g., London prior to New York) can be configured.
3. **Low-Volume Avoidance:** Session window configuration keeps the strategy out of thin-liquidity periods.

## 4. Entry Pipeline

1. **Liquidity Sweep Identification:** Monitor PDH, PDL, Asian session highs/lows, and other key swings as potential liquidity pools.
2. **Sweep Trigger:** Detect a deliberate breach beyond a key level.
   * Bullish setup: price sweeps below a key low.
   * Bearish setup: price sweeps above a key high.
3. **Market Structure Shift:** After the sweep, wait for a minor structure break in the opposite direction (e.g., lower low following a high sweep for shorts).
4. **Displacement and FVG:** Confirm a strong impulse move forms an FVG. Record top, bottom, and midpoint of the gap; optionally locate an overlapping order block.
5. **VWAP Filter:** Require sweep context to align with VWAP (shorts from premium above VWAP; longs from discount below VWAP). Filter can be disabled/tuned.
6. **Entry Execution:**
   * Primary entry via limit at FVG midpoint (configurable to use the entire zone or market entry on touch).
   * Stop loss beyond swept liquidity level (above swept high for shorts, below swept low for longs).
   * Position size derived from `Risk_Per_Trade_Percent` and SL distance.
   * Enforce one-trade-per-day by incrementing trade counter on fill.

## 5. Exit and Trade Management

* **Primary Take Profit:** Next logical liquidity pool (e.g., opposing swing, FVG, or order block). Default alternative: fixed risk/reward (≥1:2).
* **Partial Profit & Breakeven (optional):**
  * Take partials at 1:1 R:R, move stop to breakeven on remainder.
  * Trailing stops based on structural pivots if enabled.
* **Stop Loss:** Hard stop at invalidation point; loss should match predefined risk percentage.
* **Time-Based Exit:** Close any open positions by session end (e.g., 21:00 GMT) to avoid overnight exposure.
* **Opposite Signal Exit (optional):** Exit if an opposite sweep/structure shift occurs while in trade.

## 6. Risk Controls

* Fixed-percentage risk per trade and auto-calculated position size.
* Daily drawdown monitor: disable new trades once `Max_Daily_Loss_Percent` is breached.
* Trade count limiter enforcing `Max_Trades_Per_Day` (default 1).
* Session guardrails to stay within high-liquidity windows.
* Mandatory logging of entry, exit, SL, TP, size, and P/L for auditing and risk tracking.
* Safety checks for order placement, slippage handling, and overnight flattening.

## 7. Implementation Pseudocode

```pseudo
on NewDay:
    reset trade_count and daily_loss
    record previous day high/low

on SessionStart:
    capture session-specific ranges (Asia, London, etc.)

on EachTick/Bar:
    if outside session window or limits reached: skip
    identify key liquidity levels
    detect liquidity sweep and mark direction
    wait for market structure shift confirmation
    locate displacement and FVG zone
    run VWAP confluence check
    if all checks pass:
        compute entry price, stop loss, position size
        place limit order with SL and TP
        reset setup state trackers

on TradeOpen:
    increment trade_count

trade management:
    optional partial profit & breakeven logic

on StopLoss or TakeProfit:
    close trade
    update daily_loss (for losses)

on SessionEnd:
    close open positions and disable new trades
```

## 8. Notes for Developers

* Codify structural definitions (swing detection, displacement thresholds) to eliminate discretion.
* Provide configuration hooks for alternative sessions, instruments, and filters.
* Ensure robust logging/monitoring for compliance with risk rules and to support future optimization.

## 9. MetaTrader 5 Expert Advisor

An executable Expert Advisor that implements this specification is provided in [`mql5/ICTIntradayLiquidityEA.mq5`](../mql5/ICTIntradayLiquidityEA.mq5). Import the file into the **MetaTrader 5** `MQL5/Experts` directory (or attach it to your project in MetaEditor) and compile it to deploy on a chart.

### Configurable Inputs

| Input | Default | Purpose |
| --- | --- | --- |
| `InpSymbol` | `XAUUSD` | Trading symbol to monitor and trade. |
| `InpSignalTF` / `InpEntryTF` | `M5` / `M1` | Higher timeframe for sweeps and lower timeframe for confirmations/entries. |
| `InpRiskPerTradePercent` | `1.0` | Percent of balance risked per trade, used for position sizing. |
| `InpMaxDailyLossPercent` | `3.0` | Drawdown cap that halts trading once exceeded for the day. |
| `InpSessionStart` / `InpSessionEnd` | `07:00` / `16:00` | Trading window in broker time. Orders are cancelled and positions closed after the session. |
| `InpMaxTradesPerDay` | `1` | One-trade-per-day enforcement. |
| `InpUseAsiaRange`, `InpAsiaStart`, `InpAsiaEnd` | `true`, `00:00`, `05:00` | Capture Asian session liquidity levels for sweeps. |
| `InpUseVWAPFilter`, `InpVWAPTolerancePoints` | `true`, `100` | Require sweep context to align with VWAP within a tolerance. |
| `InpStopBufferPoints` | `100` | Buffer in points beyond swept liquidity for stop placement. |
| `InpRewardMultiple` | `2.0` | Default risk/reward multiple when no opposing liquidity level is supplied. |
| `InpStructureLookback`, `InpFvgLookback` | `6`, `12` | Structure and FVG detection lookback windows. |
| `InpMagicNumber` / `InpOrderComment` | `8102024`, `ICT Liquidity EA` | Identification for trades the EA places. |

Attach the compiled EA to the target symbol chart. Ensure sufficient historical data is loaded for the configured timeframes so that Asia range, VWAP, and FVG calculations have access to the required candles.

