#include <Trade\Trade.mqh>

input string   InpSymbol                = "XAUUSD";          // Trading symbol
input ENUM_TIMEFRAMES InpSignalTF       = PERIOD_M5;          // Signal timeframe
input ENUM_TIMEFRAMES InpEntryTF        = PERIOD_M1;          // Entry timeframe
input double   InpRiskPerTradePercent   = 1.0;                // Risk per trade (% of balance)
input double   InpMaxDailyLossPercent   = 3.0;                // Max loss per day (% of starting balance)
input string   InpSessionStart          = "07:00";            // Session start time (broker time)
input string   InpSessionEnd            = "16:00";            // Session end time (broker time)
input int      InpMaxTradesPerDay       = 1;                  // Maximum trades per day
input bool     InpUseAsiaRange          = true;               // Use Asia session range as liquidity reference
input string   InpAsiaStart             = "00:00";            // Asia session start time
input string   InpAsiaEnd               = "05:00";            // Asia session end time
input bool     InpUseVWAPFilter         = true;               // Require VWAP confluence
input double   InpVWAPTolerancePoints   = 100.0;              // VWAP tolerance in points
input double   InpStopBufferPoints      = 100.0;              // Stop buffer beyond swept level (points)
input double   InpRewardMultiple        = 2.0;                // Default reward multiple for TP (R multiple)
input int      InpStructureLookback     = 6;                  // Bars to look back for structure reference (entry TF)
input int      InpFvgLookback           = 12;                 // Bars to scan for fair value gap (entry TF)
input ulong    InpMagicNumber           = 8102024;            // EA magic number
input string   InpOrderComment          = "ICT Liquidity EA"; // Comment for orders

//--- internal state variables
CTrade trade;
string      g_symbol;
double      g_point;
double      g_tickSize;
double      g_tickValue;
double      g_minLot;
double      g_maxLot;
double      g_lotStep;

int         g_tradeCount          = 0;
double      g_dailyLossPercent    = 0.0;
double      g_dayStartingBalance  = 0.0;
datetime    g_currentDayStart     = 0;
datetime    g_sessionStartTime    = 0;
datetime    g_sessionEndTime      = 0;
datetime    g_asiaStartTime       = 0;
datetime    g_asiaEndTime         = 0;

double      g_prevDayHigh         = 0.0;
double      g_prevDayLow          = 0.0;
double      g_asiaHigh            = 0.0;
double      g_asiaLow             = 0.0;
bool        g_hasAsiaRange        = false;

datetime    g_lastSignalBarTime   = 0;
datetime    g_lastEntryBarTime    = 0;

bool        g_setupActive         = false;
int         g_setupDirection      = 0; // -1 short, +1 long
double      g_sweptLevel          = 0.0;
double      g_structureLevel      = 0.0;
bool        g_structureConfirmed  = false;
bool        g_fvgIdentified       = false;
double      g_fvgTop              = 0.0;
double      g_fvgBottom           = 0.0;
double      g_fvgMid              = 0.0;
bool        g_signalLocked        = false;
double      g_priceAtSweep        = 0.0;

//--- helper prototypes
bool   ParseTime(const string text, int &hours, int &minutes);
datetime ComposeTimeOfDay(datetime day, const string text);
void   ResetDailyState(datetime now);
void   UpdateSessionTimes(datetime day);
void   UpdateReferenceLevels();
bool   CalculateSessionRange(datetime startTime, datetime endTime, double &outHigh, double &outLow);
bool   SessionIsActive(datetime now);
bool   LimitsReached();
void   ProcessSignalFrame();
void   ProcessEntryFrame();
void   DetectLiquiditySweep(double barHigh, double barLow, double barClose, double prevHigh, double prevLow);
void   EvaluateStructureShift();
bool   FindFairValueGap();
void   TryPlaceOrder();
double ComputeSessionVWAP(datetime startTime);
bool   HasOpenPositionOrOrders();
double CalculatePositionSize(double entryPrice, double stopPrice);
void   ManageOpenTrades();
void   CloseTradingForDay();
void   CleanupPendingOrders();

//--- lifecycle handlers
int OnInit()
{
   g_symbol = (InpSymbol == "" ? _Symbol : InpSymbol);
   if(!SymbolSelect(g_symbol, true))
   {
      Print("Failed to select symbol ", g_symbol);
      return(INIT_FAILED);
   }

   g_point     = SymbolInfoDouble(g_symbol, SYMBOL_POINT);
   g_tickSize  = SymbolInfoDouble(g_symbol, SYMBOL_TRADE_TICK_SIZE);
   g_tickValue = SymbolInfoDouble(g_symbol, SYMBOL_TRADE_TICK_VALUE);
   g_minLot    = SymbolInfoDouble(g_symbol, SYMBOL_VOLUME_MIN);
   g_maxLot    = SymbolInfoDouble(g_symbol, SYMBOL_VOLUME_MAX);
   g_lotStep   = SymbolInfoDouble(g_symbol, SYMBOL_VOLUME_STEP);

   ResetDailyState(TimeCurrent());

   return(INIT_SUCCEEDED);
}

void OnDeinit(const int reason)
{
   // optional cleanup
}

void OnTick()
{
   datetime now = TimeCurrent();

   if(g_currentDayStart == 0 || now >= g_currentDayStart + 86400)
   {
      ResetDailyState(now);
   }

   if(!SessionIsActive(now))
   {
      if(now >= g_sessionEndTime)
      {
         CloseTradingForDay();
      }
      ManageOpenTrades();
      return;
   }

   bool tradingSuspended = LimitsReached();
   if(!tradingSuspended)
   {
      ProcessSignalFrame();
      ProcessEntryFrame();
   }
   else
   {
      CleanupPendingOrders();
   }

   ManageOpenTrades();
}

void OnTradeTransaction(const MqlTradeTransaction &trans, const MqlTradeRequest &request, const MqlTradeResult &result)
{
   if(trans.type != TRADE_TRANSACTION_DEAL_ADD)
      return;

   if(trans.symbol != g_symbol)
      return;

   if(trans.entry == DEAL_ENTRY_IN)
   {
      if(trans.time >= g_currentDayStart && trans.time < g_currentDayStart + 86400)
      {
         g_tradeCount++;
         g_signalLocked = true;
      }
   }
   else if(trans.entry == DEAL_ENTRY_OUT)
   {
      HistorySelect(g_currentDayStart - 86400, TimeCurrent());
      double pnl = HistoryDealGetDouble(trans.deal, DEAL_PROFIT);
      if(pnl < 0.0 && g_dayStartingBalance > 0.0)
      {
         double lossPct = -pnl / g_dayStartingBalance * 100.0;
         g_dailyLossPercent += lossPct;
      }
   }
}

//--- helpers implementation
bool ParseTime(const string text, int &hours, int &minutes)
{
   string parts[];
   int count = StringSplit(text, ':', parts);
   if(count < 2)
      return(false);

   hours = (int)StringToInteger(parts[0]);
   minutes = (int)StringToInteger(parts[1]);
   if(hours < 0 || hours > 23 || minutes < 0 || minutes > 59)
      return(false);
   return(true);
}

datetime ComposeTimeOfDay(datetime day, const string text)
{
   int h, m;
   if(!ParseTime(text, h, m))
      return(0);

   MqlDateTime dt;
   TimeToStruct(day, dt);
   dt.hour = h;
   dt.min  = m;
   dt.sec  = 0;
   return(StructToTime(dt));
}

void ResetDailyState(datetime now)
{
   MqlDateTime dt;
   TimeToStruct(now, dt);
   dt.hour = 0;
   dt.min  = 0;
   dt.sec  = 0;
   g_currentDayStart = StructToTime(dt);

   g_tradeCount         = 0;
   g_dailyLossPercent   = 0.0;
   g_dayStartingBalance = AccountInfoDouble(ACCOUNT_BALANCE);
   g_setupActive        = false;
   g_setupDirection     = 0;
   g_structureConfirmed = false;
   g_fvgIdentified      = false;
   g_signalLocked       = false;
   g_sweptLevel         = 0.0;
   g_structureLevel     = 0.0;
   g_fvgTop             = 0.0;
   g_fvgBottom          = 0.0;
   g_fvgMid             = 0.0;
   g_lastSignalBarTime  = 0;
   g_lastEntryBarTime   = 0;

   UpdateSessionTimes(g_currentDayStart);
   UpdateReferenceLevels();
}

void UpdateSessionTimes(datetime day)
{
   g_sessionStartTime = ComposeTimeOfDay(day, InpSessionStart);
   g_sessionEndTime   = ComposeTimeOfDay(day, InpSessionEnd);
   if(g_sessionEndTime <= g_sessionStartTime)
      g_sessionEndTime += 86400;

   g_asiaStartTime    = ComposeTimeOfDay(day, InpAsiaStart);
   g_asiaEndTime      = ComposeTimeOfDay(day, InpAsiaEnd);
   if(g_asiaEndTime <= g_asiaStartTime)
      g_asiaEndTime += 86400;
}

void UpdateReferenceLevels()
{
   g_prevDayHigh = iHigh(g_symbol, PERIOD_D1, 1);
   g_prevDayLow  = iLow(g_symbol, PERIOD_D1, 1);

   g_hasAsiaRange = false;
   g_asiaHigh     = 0.0;
   g_asiaLow      = 0.0;

   if(InpUseAsiaRange)
   {
      if(CalculateSessionRange(g_asiaStartTime, g_asiaEndTime, g_asiaHigh, g_asiaLow))
      {
         g_hasAsiaRange = true;
      }
   }
}

bool CalculateSessionRange(datetime startTime, datetime endTime, double &outHigh, double &outLow)
{
   if(endTime <= startTime)
      return(false);

   MqlRates rates[];
   ArraySetAsSeries(rates, true);
   int copied = CopyRates(g_symbol, PERIOD_M5, startTime, endTime, rates);
   if(copied <= 0)
      return(false);

   outHigh = rates[0].high;
   outLow  = rates[0].low;
   for(int i=0; i<copied; ++i)
   {
      outHigh = MathMax(outHigh, rates[i].high);
      outLow  = MathMin(outLow, rates[i].low);
   }
   return(true);
}

bool SessionIsActive(datetime now)
{
   return(now >= g_sessionStartTime && now <= g_sessionEndTime);
}

bool LimitsReached()
{
   if(g_tradeCount >= InpMaxTradesPerDay)
      return(true);
   if(g_dailyLossPercent >= InpMaxDailyLossPercent)
      return(true);
   return(false);
}

void ProcessSignalFrame()
{
   datetime barTime = iTime(g_symbol, InpSignalTF, 1);
   if(barTime == 0 || barTime == g_lastSignalBarTime)
      return;

   g_lastSignalBarTime = barTime;

   double barHigh = iHigh(g_symbol, InpSignalTF, 1);
   double barLow  = iLow(g_symbol, InpSignalTF, 1);
   double barClose = iClose(g_symbol, InpSignalTF, 1);
   double prevHigh = iHigh(g_symbol, InpSignalTF, 2);
   double prevLow  = iLow(g_symbol, InpSignalTF, 2);

   if(!g_setupActive && !g_signalLocked)
   {
      DetectLiquiditySweep(barHigh, barLow, barClose, prevHigh, prevLow);
   }
}

void DetectLiquiditySweep(double barHigh, double barLow, double barClose, double prevHigh, double prevLow)
{
   double tolerance = g_point * 2.0;

   double levels[4];
   int levelCount = 0;
   levels[levelCount++] = g_prevDayHigh;
   levels[levelCount++] = g_prevDayLow;
   if(g_hasAsiaRange)
   {
      levels[levelCount++] = g_asiaHigh;
      levels[levelCount++] = g_asiaLow;
   }

   for(int i=0; i<levelCount; ++i)
   {
      double level = levels[i];
      if(level == 0.0)
         continue;

      if(barHigh > level + tolerance && prevHigh <= level + tolerance && barClose < level)
      {
         g_setupActive    = true;
         g_setupDirection = -1;
         g_sweptLevel     = level;
         g_priceAtSweep   = barClose;
         g_structureConfirmed = false;
         g_fvgIdentified  = false;

         int shift = iBarShift(g_symbol, InpEntryTF, g_lastSignalBarTime, true);
         int lookback = MathMax(InpStructureLookback, 3);
         double lowest = DBL_MAX;
         for(int j=shift+1; j<=shift+lookback+1; ++j)
         {
            double low = iLow(g_symbol, InpEntryTF, j);
            if(low == 0.0)
               break;
            lowest = MathMin(lowest, low);
         }
         g_structureLevel = (lowest == DBL_MAX ? iLow(g_symbol, InpEntryTF, shift+1) : lowest);
         return;
      }
      if(barLow < level - tolerance && prevLow >= level - tolerance && barClose > level)
      {
         g_setupActive    = true;
         g_setupDirection = 1;
         g_sweptLevel     = level;
         g_priceAtSweep   = barClose;
         g_structureConfirmed = false;
         g_fvgIdentified  = false;

         int shift = iBarShift(g_symbol, InpEntryTF, g_lastSignalBarTime, true);
         int lookback = MathMax(InpStructureLookback, 3);
         double highest = -DBL_MAX;
         for(int j=shift+1; j<=shift+lookback+1; ++j)
         {
            double high = iHigh(g_symbol, InpEntryTF, j);
            if(high == 0.0)
               break;
            highest = MathMax(highest, high);
         }
         g_structureLevel = (highest == -DBL_MAX ? iHigh(g_symbol, InpEntryTF, shift+1) : highest);
         return;
      }
   }
}

void ProcessEntryFrame()
{
   datetime barTime = iTime(g_symbol, InpEntryTF, 1);
   if(barTime == 0 || barTime == g_lastEntryBarTime)
      return;

   g_lastEntryBarTime = barTime;

   if(!g_setupActive || g_signalLocked)
      return;

   EvaluateStructureShift();

   if(g_structureConfirmed && !g_fvgIdentified)
   {
      g_fvgIdentified = FindFairValueGap();
   }

   if(g_structureConfirmed && g_fvgIdentified)
   {
      TryPlaceOrder();
   }
}

void EvaluateStructureShift()
{
   if(g_structureConfirmed)
      return;

   double tolerance = g_point * 2.0;
   double barHigh = iHigh(g_symbol, InpEntryTF, 1);
   double barLow  = iLow(g_symbol, InpEntryTF, 1);

   if(g_setupDirection == -1)
   {
      if(barLow < g_structureLevel - tolerance)
      {
         g_structureConfirmed = true;
      }
   }
   else if(g_setupDirection == 1)
   {
      if(barHigh > g_structureLevel + tolerance)
      {
         g_structureConfirmed = true;
      }
   }
}

bool FindFairValueGap()
{
   int maxBars = MathMax(InpFvgLookback, 5);
   for(int shift=1; shift<=maxBars; ++shift)
   {
      double high0 = iHigh(g_symbol, InpEntryTF, shift);
      double low0  = iLow(g_symbol, InpEntryTF, shift);
      double high2 = iHigh(g_symbol, InpEntryTF, shift+2);
      double low2  = iLow(g_symbol, InpEntryTF, shift+2);
      if(high0 == 0.0 || low0 == 0.0 || high2 == 0.0 || low2 == 0.0)
         continue;

      if(g_setupDirection == -1)
      {
         if(low2 > high0)
         {
            g_fvgTop = low2;
            g_fvgBottom = high0;
            g_fvgMid = (g_fvgTop + g_fvgBottom) * 0.5;
            return(true);
         }
      }
      else if(g_setupDirection == 1)
      {
         if(high2 < low0)
         {
            g_fvgTop = high2;
            g_fvgBottom = low0;
            g_fvgMid = (g_fvgTop + g_fvgBottom) * 0.5;
            return(true);
         }
      }
   }
   return(false);
}

void TryPlaceOrder()
{
   if(HasOpenPositionOrOrders())
      return;

   double entryPrice = g_fvgMid;
   if(g_setupDirection == -1)
   {
      entryPrice = MathMin(MathMax(entryPrice, g_fvgBottom), g_fvgTop);
   }
   else if(g_setupDirection == 1)
   {
      entryPrice = MathMax(MathMin(entryPrice, g_fvgTop), g_fvgBottom);
   }

   double stopPrice = g_sweptLevel;
   if(g_setupDirection == -1)
      stopPrice = g_sweptLevel + InpStopBufferPoints * g_point;
   else if(g_setupDirection == 1)
      stopPrice = g_sweptLevel - InpStopBufferPoints * g_point;

   double takeProfit = entryPrice;
   double risk = MathAbs(entryPrice - stopPrice);
   if(risk <= 0.0)
      return;

   if(g_setupDirection == -1)
      takeProfit = entryPrice - risk * InpRewardMultiple;
   else if(g_setupDirection == 1)
      takeProfit = entryPrice + risk * InpRewardMultiple;

   if(InpUseVWAPFilter)
   {
      double vwap = ComputeSessionVWAP(g_sessionStartTime);
      double tolerance = InpVWAPTolerancePoints * g_point;
      if(g_setupDirection == -1 && g_priceAtSweep < vwap - tolerance)
         return;
      if(g_setupDirection == 1 && g_priceAtSweep > vwap + tolerance)
         return;
   }

   double lots = CalculatePositionSize(entryPrice, stopPrice);
   if(lots <= 0.0)
      return;

   trade.SetExpertMagicNumber(InpMagicNumber);
   trade.SetTypeFilling(ORDER_FILLING_RETURN);
   trade.SetTypeTime(ORDER_TIME_GTC);

   bool result = false;
   if(g_setupDirection == -1)
      result = trade.SellLimit(lots, entryPrice, g_symbol, stopPrice, takeProfit, InpOrderComment);
   else if(g_setupDirection == 1)
      result = trade.BuyLimit(lots, entryPrice, g_symbol, stopPrice, takeProfit, InpOrderComment);

   if(result)
   {
      Print("Placed order: dir=", (g_setupDirection==-1?"Sell":"Buy"), " entry=", entryPrice, " SL=", stopPrice, " TP=", takeProfit);
      g_signalLocked = true;
   }

   g_setupActive        = false;
   g_structureConfirmed = false;
   g_fvgIdentified      = false;
   g_setupDirection     = 0;
}

double ComputeSessionVWAP(datetime startTime)
{
   datetime now = TimeCurrent();
   if(now <= startTime)
      return(iClose(g_symbol, PERIOD_M1, 0));

   MqlRates rates[];
   ArraySetAsSeries(rates, true);
   int copied = CopyRates(g_symbol, PERIOD_M1, startTime, now, rates);
   if(copied <= 0)
      return(iClose(g_symbol, PERIOD_M1, 0));

   double priceVolume = 0.0;
   double totalVolume = 0.0;
   for(int i=0; i<copied; ++i)
   {
      double typical = (rates[i].high + rates[i].low + rates[i].close) / 3.0;
      double volume  = rates[i].tick_volume;
      priceVolume += typical * volume;
      totalVolume += volume;
   }

   if(totalVolume <= 0.0)
      return(iClose(g_symbol, PERIOD_M1, 0));

   return(priceVolume / totalVolume);
}

bool HasOpenPositionOrOrders()
{
   for(int i=0; i<PositionsTotal(); ++i)
   {
      if(!PositionSelectByIndex(i))
         continue;
      if(PositionGetInteger(POSITION_MAGIC) == (long)InpMagicNumber && PositionGetString(POSITION_SYMBOL) == g_symbol)
         return(true);
   }

   for(int i=0; i<OrdersTotal(); ++i)
   {
      if(!OrderSelect(i, SELECT_BY_POS, MODE_TRADES))
         continue;
      if(OrderGetInteger(ORDER_MAGIC) == (long)InpMagicNumber && OrderGetString(ORDER_SYMBOL) == g_symbol)
         return(true);
   }
   return(false);
}

double CalculatePositionSize(double entryPrice, double stopPrice)
{
   double riskDistance = MathAbs(entryPrice - stopPrice);
   if(riskDistance < g_point)
      return(0.0);

   double riskAmount = AccountInfoDouble(ACCOUNT_BALANCE) * InpRiskPerTradePercent / 100.0;
   if(riskAmount <= 0.0)
      return(0.0);

   double tickValuePerLot = g_tickValue;
   double ticksPerPoint = g_point / g_tickSize;
   if(ticksPerPoint <= 0.0)
      ticksPerPoint = 1.0;

   double valuePerPointPerLot = tickValuePerLot * ticksPerPoint;
   double riskPoints = riskDistance / g_point;
   if(riskPoints <= 0.0 || valuePerPointPerLot <= 0.0)
      return(0.0);

   double lots = riskAmount / (riskPoints * valuePerPointPerLot);
   lots = MathFloor(lots / g_lotStep) * g_lotStep;
   if(lots < g_minLot)
      return(0.0);
   if(lots > g_maxLot)
      lots = g_maxLot;
   return(NormalizeDouble(lots, 2));
}

void ManageOpenTrades()
{
   for(int i=PositionsTotal()-1; i>=0; --i)
   {
      if(!PositionSelectByIndex(i))
         continue;

      if(PositionGetInteger(POSITION_MAGIC) != (long)InpMagicNumber)
         continue;

      string symbol = PositionGetString(POSITION_SYMBOL);
      if(symbol != g_symbol)
         continue;

      double entry = PositionGetDouble(POSITION_PRICE_OPEN);
      double sl    = PositionGetDouble(POSITION_SL);
      double tp    = PositionGetDouble(POSITION_TP);
      long   type  = PositionGetInteger(POSITION_TYPE);

      double risk = MathAbs(entry - sl);
      if(risk <= 0.0)
         continue;

      double currentPrice = (type == POSITION_TYPE_BUY ? SymbolInfoDouble(symbol, SYMBOL_BID) : SymbolInfoDouble(symbol, SYMBOL_ASK));
      double profitDistance = (type == POSITION_TYPE_BUY ? currentPrice - entry : entry - currentPrice);
      if(profitDistance >= risk)
      {
         double newSL = entry;
         trade.PositionModify(symbol, newSL, tp);
      }
   }
}

void CloseTradingForDay()
{
   CleanupPendingOrders();

   for(int i=PositionsTotal()-1; i>=0; --i)
   {
      if(!PositionSelectByIndex(i))
         continue;

      if(PositionGetInteger(POSITION_MAGIC) != (long)InpMagicNumber)
         continue;

      string symbol = PositionGetString(POSITION_SYMBOL);
      if(symbol != g_symbol)
         continue;

      trade.PositionClose(symbol);
   }
}

void CleanupPendingOrders()
{
   for(int i=OrdersTotal()-1; i>=0; --i)
   {
      if(!OrderSelect(i, SELECT_BY_POS, MODE_TRADES))
         continue;
      if(OrderGetInteger(ORDER_MAGIC) != (long)InpMagicNumber)
         continue;
      if(OrderGetString(ORDER_SYMBOL) != g_symbol)
         continue;
      trade.OrderDelete(OrderGetTicket(i));
   }
}
