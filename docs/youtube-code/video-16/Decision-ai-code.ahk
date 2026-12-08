;=====================================================================
; KALSHI DESCISION MODEL STRATEGY
;======================================================================
mode := "PAPER"                 ; "LIVE" sends real orders, "PAPER" simulates trades.
;========================================================================
assets := ["BTC"]              ; BTC, ETH, SOL, XRP, DOGE, HYPE, BNB
Kalshi_Range := [0.55, 0.75]   ; Inclusive Kalshi ask range for that same side
Model_Range := [0.80, 0.99]    ; Inclusive probability range for the qualifying side
Model_Confidence_Range := [0.55, 0.99] ; Inclusive model-confidence range, expressed as decimals
modelCheckpoints :=  [14, 13, 12, 10, 8, 5, 4, 3, 2, 1] ; Minutes remaining, strictly descending
orderSize := 10               ; Contracts per qualifying checkpoint
Fill_and_Forget := false         ; true stops after the first fill; false trades each qualifying checkpoint and nets opposite fills

;=========================================================================================
Max_daily_profit := 1000        ; Stop after settled agent PnL reaches this; 0 disables
Max_daily_Loss := -300       ; Run loss limit and pre-order loss budget; 0 disables

; ==================== Startup and validation ====================
mode := IsObject(mode) ? "" : Trim(mode)
StringUpper, mode, mode
if (mode != "LIVE" && mode != "PAPER") {
    Log("ERROR: Set mode to ""LIVE"" or ""PAPER"".")
    stopCode()
    return
}
model := ns_ai_model_name()
modelDisplayName := ns_ai_model_display_name()
modelProvider := ns_ai_provider()
aiOptions := ns_ai_options()
modelType := ""
if (IsObject(aiOptions) && aiOptions.HasKey("modelType") && !IsObject(aiOptions.modelType))
    modelType := Trim(aiOptions.modelType)
StringLower, modelType, modelType
; Reject unsupported or missing type metadata before contacting the backend.
if (modelType != "decision") {
    Log("ERROR: This script is only compatible with decision models. Please use Luna decisions or Jev AI models.")
    stopCode()
    return
}
aiBackendReady := ns_ai_backend_health_check()
settingsValid := true

pollIntervalMs := 700
marketRefreshMs := 5000       
priceRefreshMs := 1500         
balanceRefreshMs := 60000       
signerRetryMs := 15000

if (Trim(model) = "") {
    Log("ERROR: Select a model in AI Mode, then restart this script.")
    settingsValid := false
}
if (modelProvider = "") {
    Log("ERROR: The selected model does not include provider metadata. Reload AI Mode and select the model again.")
    settingsValid := false
}
if (!aiBackendReady) {
    Log("ERROR: The NightShark AI backend is unavailable.")
    settingsValid := false
}
if (!IsObject(assets) || assets.Length() = 0) {
    Log("ERROR: assets must contain at least one supported asset, for example [""BTC""] or [""BTC"", ""ETH""].")
    settingsValid := false
} else {
    seenAssets := {}
    for assetIndex, configuredAsset in assets {
        configuredAsset := Trim(configuredAsset)
        StringUpper, configuredAsset, configuredAsset
        if !RegExMatch(configuredAsset, "^(BTC|ETH|SOL|XRP|DOGE|HYPE|BNB)$") {
            Log("ERROR: assets contains unsupported value '" configuredAsset "'. Supported assets: BTC, ETH, SOL, XRP, DOGE, HYPE, BNB.")
            settingsValid := false
        } else {
            if (seenAssets.HasKey(configuredAsset)) {
                Log("ERROR: Duplicate asset " configuredAsset)
                settingsValid := false
            }
            seenAssets[configuredAsset] := true
            assets[assetIndex] := configuredAsset
        }
    }
}
if (!IsNumericStr(orderSize) || orderSize <= 0 || orderSize > 1000000 || Abs(orderSize - Round(orderSize, 2)) > 0.00000001) {
    Log("ERROR: orderSize must be a positive number of contracts with at most two decimals and a maximum of 1,000,000.")
    settingsValid := false
}
if (!ValidateAiCheckpoints(modelCheckpoints)) {
    Log("ERROR: modelCheckpoints must be a non-empty list of numbers in strictly descending order, from 15 down to 0.5 minutes remaining. No duplicates or missing entries. Decimals are allowed, for example [15, 13.5, 12, 1].")
    settingsValid := false
}
if (IsObject(Fill_and_Forget) || !IsNumericStr(Fill_and_Forget) || (Fill_and_Forget != 0 && Fill_and_Forget != 1)) {
    Log("ERROR: Fill_and_Forget must be true or false (1 or 0).")
    settingsValid := false
}
if (!ValidateConfidenceRange(Model_Confidence_Range)) {
    Log("ERROR: Model_Confidence_Range must contain exactly [Min, Max], where 0 <= Min <= Max <= 1. Example: [0.5, 0.75]. Both endpoints are included.")
    settingsValid := false
}
for rangeName, configuredRange in {Model_Range: Model_Range, Kalshi_Range: Kalshi_Range} {
    if (!ValidateSideRange(configuredRange)) {
        Log("ERROR: " rangeName " must contain exactly [Min, Max] in decimals, with 0 <= Min <= Max <= 1, entirely within [0, 0.50] or [0.50, 1]. Crossing 0.50 (for example [0.35, 0.66]) is not allowed. Both endpoints are included.")
        settingsValid := false
    }
}
maxDailyProfitValid := IsNumericStr(Max_daily_profit) && (Max_daily_profit + 0) >= 0
if (!maxDailyProfitValid) {
    Log("ERROR: Max_daily_profit is '" Max_daily_profit "'. Use a positive dollar amount, or 0 to disable it.")
    settingsValid := false
}
maxDailyLossValid := IsNumericStr(Max_daily_Loss) && (Max_daily_Loss + 0) <= 0
if (!maxDailyLossValid) {
    Log("ERROR: Max_daily_Loss is '" Max_daily_Loss "'. Use a negative dollar amount, or 0 to disable it.")
    settingsValid := false
}
if (!settingsValid) {
    Log("ERROR: Fix the settings listed above and restart the script. Stopping now.")
    stopCode()
    return
}
for checkpointIndex, checkpointMinute in modelCheckpoints
    modelCheckpoints[checkpointIndex] := checkpointMinute + 0
minimumConfidence := Model_Confidence_Range[1] + 0
maximumConfidence := Model_Confidence_Range[2] + 0
minimumModelProbability := Model_Range[1] + 0
maximumModelProbability := Model_Range[2] + 0
minimumEntryPrice := Kalshi_Range[1] + 0
maximumEntryPrice := Kalshi_Range[2] + 0

; ==================== Market configuration and state ====================
kalshiApiBase := "https://external-api.kalshi.com"
assetSeriesMap := { "BTC": "KXBTC15M", "ETH": "KXETH15M", "SOL": "KXSOL15M", "XRP": "KXXRP15M", "DOGE": "KXDOGE15M", "HYPE": "KXHYPE15M", "BNB": "KXBNB15M" }

; Track one net position per asset/session; same-side fills add and opposite fills offset.
positions := {}
assetPhase := {}              ; WAIT_AI_CHECKPOINT | READY_TO_ENTER | IN_POSITION | CHECKPOINTS_COMPLETE
assetSessionQuarter := {}     ; market/session key currently tracked per asset
assetSessionCloseTime := {}
assetSessionStartQuarter := {}
assetSessionHasTrades := {}
assetSessionSkipCounted := {} ; count each no-trade asset/session only once
assetNextAiCheckpointIndex := {} ; next scheduled model request for each asset
assetLastAiDecision := {}      ; retain the latest signal for display after consuming its checkpoint
assetSnapshotCache := {}
assetMarketRefreshTick := {}
assetPriceCache := {}
assetPriceRefreshTick := {}
liveConfirmedOrderIds := {}
liveEntryPaused := false
liveSignerRetryAt := 0
liveUnconfirmedTickers := {}

; PnL for fills opened by this script run.
kalshiRealizedPnl := 0
kalshiSessionRealizedPnl := {}  ; accumulated close PnL by market ticker until the session is counted
kalshiWins := 0
kalshiCompletedTradedSessions := 0
kalshiSkippedSessions := 0
kalshiHasUntrackedPosition := false
kalshiAverageEntryFillNotional := 0
kalshiAverageEntryFillSize := 0
kalshiAverageEntryFillOrderIds := {}
pendingKalshiSettlements := {}
kalshiSettlementLastCheckTick := {}
dailyPnlLimitTriggered := false

if (mode = "LIVE" && !LiveKalshiStartup()) {
    stopCode()
    return
}

Log("Application Started | " mode " MODE | " FormatAssetList(assets) " 15-minute decision strategy | provider: " modelProvider " | model: " modelDisplayName " | Model_Confidence_Range: " FormatConfidenceRange(minimumConfidence, maximumConfidence) " | model probability range: " FormatConfidenceRange(minimumModelProbability, maximumModelProbability) " | price range: " FormatConfidenceRange(minimumEntryPrice, maximumEntryPrice) " | checkpoints (minutes remaining): " FormatAiCheckpoints(modelCheckpoints) " | Fill_and_Forget: " (Fill_and_Forget ? "true" : "false") " | order size: " KalshiFormatSize(orderSize) " | Agent PnL limits: " FmtPnl(Max_daily_profit) "/" FmtPnl(Max_daily_Loss))
Log(mode " MODE | same side must satisfy model probability and Kalshi ask ranges | " (Fill_and_Forget ? "at most one buy per asset/session; stop checkpoint scans after fill" : "one buy per qualifying checkpoint; same-side buys add, opposite buys offset") (mode = "PAPER" ? " | simulated fills at the current ask" : "") " | PnL starts with this run")
__NS_AI_HIDE_SIGNAL_LOGSTREAM := true
LogStreamRemove("AI SIGNAL")
UpdateKalshiPnlLogStreams()

; ==================== Strategy loop ====================
; Request at scheduled checkpoints; Fill_and_Forget cancels later requests after a fill.
loop {
    if (dailyPnlLimitTriggered) {
        Sleep 250
        continue
    }
    ProcessPendingKalshiSettlements()
    if (CheckMaxDailyPnlAtSessionEnd()) {
        Sleep 250
        continue
    }

    for _, asset in assets {
        FinalizeExpiredModelSession(asset)
        snapshot := GetKalshiMarketSnapshot(asset, marketReadFailure)
        if !IsObject(snapshot) {
            if (PositionSessionEnded(asset))
                MarkHeldToResolution(asset)
            else if IsObject(positions[asset])
                positions[asset].lastMark := ""
            noDataKey := asset "|NO_DATA_" CurrentQuarterIndex()
            ns_log_once(asset, noDataKey, asset " Waiting for market data | " marketReadFailure)
            continue
        }

        up := snapshot.up
        down := snapshot.down
        ; Recompute from closeTime so cached market metadata still uses live time.
        minsLeft := SnapshotMinutesLeft(snapshot)
        if (minsLeft = "" || snapshot.marketTicker = "")
            continue
        sessionKey := snapshot.marketTicker

        if (PositionSessionEnded(asset, snapshot)) {
            MarkHeldToResolution(asset)
            continue
        }

        if (!assetSessionQuarter.HasKey(asset) || assetSessionQuarter[asset] != sessionKey) {
            if (liveEntryPaused) {
                ns_log_once(asset, "DATA_AVAILABLE_WHILE_PAUSED", asset " Market data available | live orders are paused")
                continue
            }
            if (KalshiDailyPnlLimitsEnabled() && KalshiSessionAccountingPending()) {
                ns_log_once(asset, "PNL_SETTLEMENT_WAIT", asset " Waiting for prior-session PnL settlement before starting the next session")
                continue
            }
            FinalizeKalshiTradedSession(asset, assetSessionQuarter[asset])
            RecordSkippedModelSession(asset, "market rolled over without a qualifying trade")
            assetSessionQuarter[asset] := sessionKey
            assetSessionCloseTime[asset] := snapshot.closeTime
            assetSessionStartQuarter[asset] := CurrentQuarterIndex()
            assetSessionHasTrades[asset] := false
            assetSessionSkipCounted[asset] := false
            assetLastAiDecision.Delete(asset)
            assetNextAiCheckpointIndex[asset] := FindNextAiCheckpointIndex(modelCheckpoints, minsLeft)
            assetPhase[asset] := (assetNextAiCheckpointIndex[asset] > 0) ? "WAIT_AI_CHECKPOINT" : "CHECKPOINTS_COMPLETE"
            ns_log_once_reset(asset)
            Log(asset " New " mode " session (" snapshot.marketTicker ", shard " snapshot.exchangeIndex ")")
            if (assetNextAiCheckpointIndex[asset] > 0)
                Log(asset " Next model checkpoint: " assetNextAiCheckpointIndex[asset] "/" modelCheckpoints.Length() " at " FmtMinutes(modelCheckpoints[assetNextAiCheckpointIndex[asset]]) " minutes remaining")
            else {
                Log(asset " All model checkpoints already passed; waiting for next session")
                RecordSkippedModelSession(asset, "all checkpoints already passed")
            }
            LogStrategyField("MODEL CONFIDENCE", "n/a")
            LogStrategyField("MODEL UP PROB", "n/a")
            LogStrategyField("MODEL DOWN PROB", "n/a")
            UpdateAgentPositionLogStream(asset)
        }

        if IsObject(positions[asset]) {
            pos := positions[asset]
            currentBid := KalshiSnapshotPositionBid(snapshot, pos.side, pos.size)
            positions[asset].lastMark := (currentBid != "") ? currentBid + 0 : ""
            UpdateKalshiLogStream(asset, snapshot)
        }

        if (liveEntryPaused || !LiveSignerReadyForEntry())
            continue

        if (Fill_and_Forget && assetSessionHasTrades[asset]) {
            ns_log_once(asset, "TRADE_FILLED", asset " Trade filled; checkpoint analyses disabled until the next session")
            continue
        }

        if (assetPhase[asset] = "CHECKPOINTS_COMPLETE") {
            ns_log_once(asset, "CHECKPOINTS_COMPLETE", asset " All scheduled model checkpoints are complete; waiting for next session")
            continue
        }

        if (assetPhase[asset] = "SETTLEMENT_PENDING" || assetPhase[asset] = "SESSION_ENDED") {
            ns_log_once(asset, "SESSION_ENDED", asset " Session ended, waiting for the next market")
            continue
        }

        if (assetPhase[asset] = "WAIT_AI_CHECKPOINT") {
            if (minsLeft = "") {
                ns_log_once(asset, "AI_WINDOW_TIME_MISSING", asset " Waiting for the session clock before requesting the model")
                continue
            }
            if (minsLeft <= 0) {
                assetPhase[asset] := "SESSION_ENDED"
                RecordSkippedModelSession(asset, "session ended before the model request")
                ns_log_once(asset, "SESSION_ENDED", asset " Session ended before the model request")
                continue
            }
            checkpointIndex := assetNextAiCheckpointIndex.HasKey(asset) ? assetNextAiCheckpointIndex[asset] : 0
            checkpointIndex := FindNextAiCheckpointIndex(modelCheckpoints, minsLeft, checkpointIndex)
            assetNextAiCheckpointIndex[asset] := checkpointIndex
            if (checkpointIndex < 1 || checkpointIndex > modelCheckpoints.Length()) {
                assetPhase[asset] := "CHECKPOINTS_COMPLETE"
                RecordSkippedModelSession(asset, "all scheduled checkpoints passed without a qualifying trade")
                ns_log_once(asset, "CHECKPOINTS_COMPLETE", asset " All scheduled model checkpoints are complete; waiting for next session")
                continue
            }
            checkpointMinutes := modelCheckpoints[checkpointIndex]
            if (minsLeft > checkpointMinutes) {
                ns_log_once(asset, "WAIT_AI_CHECKPOINT_" checkpointIndex, asset " Waiting for model checkpoint " checkpointIndex "/" modelCheckpoints.Length() " at " FmtMinutes(checkpointMinutes) " minutes remaining")
                continue
            }

            Log(asset " Requesting selected model " modelDisplayName " | checkpoint " checkpointIndex "/" modelCheckpoints.Length() " | scheduled at " FmtMinutes(checkpointMinutes) " minutes remaining | actual " FmtMinutes(minsLeft) " minutes remaining")
            ; NightShark AI supplies licensed CF Benchmarks history as model context for the current market.
            aiDecision := ns_ai_request_once(asset, sessionKey, snapshot.closeTime)
            if !IsObject(aiDecision) {
                if (ns_ai_fatal_stop_requested())
                    return
                if (StopOnRejectedModelForecast(asset, sessionKey))
                    return
                Log(asset " Model analysis unavailable; skipping this checkpoint")
                AdvanceModelCheckpoint(asset, sessionKey, snapshot)
                continue
            }
            ; Older NightShark builds publish this field from the shared AI helper.
            LogStreamRemove("AI SIGNAL")
            LogModelPredictionAudit(asset, snapshot, aiDecision, checkpointIndex)
            assetLastAiDecision[asset] := aiDecision
            assetPhase[asset] := "READY_TO_ENTER"
            if (aiDecision.HasKey("remainingCredit"))
                LogStrategyField("CREDITS", aiDecision.remainingCredit)
            UpdateAgentPositionLogStream(asset)
        }

        aiDecision := ns_ai_cached_decision(asset, sessionKey)
        if !IsObject(aiDecision) {
            if (StopOnRejectedModelForecast(asset, sessionKey))
                return
            Log(asset " Model decision missing; skipping this checkpoint")
            AdvanceModelCheckpoint(asset, sessionKey, snapshot)
            continue
        }
         ; Reliable model judgments depend on input quality. Free exchange history can skew them.
        modelSignal := ParseModelSignal(aiDecision)
        if !IsObject(modelSignal) {
            Log(asset " Model response requires valid confidence and UP/DOWN probabilities; skipping this checkpoint")
            LogStrategyField("MODEL CONFIDENCE", "n/a")
            LogStrategyField("MODEL UP PROB", "n/a")
            LogStrategyField("MODEL DOWN PROB", "n/a")
            AdvanceModelCheckpoint(asset, sessionKey, snapshot)
            continue
        }
        ; The model request can take time, so refresh both Kalshi asks before comparing.
        freshSnap := GetKalshiMarketSnapshot(asset, marketReadFailure)
        if !IsObject(freshSnap) {
            Log(asset " Fresh Kalshi quote unavailable | " marketReadFailure " | skipping this checkpoint")
            AdvanceModelCheckpoint(asset, sessionKey, snapshot)
            continue
        }
        if (freshSnap.marketTicker != sessionKey) {
            assetPhase[asset] := "SESSION_ENDED"
            RecordSkippedModelSession(asset, "market changed before entry")
            Log(asset " Market changed before entry | " mode " checkpoint skipped for " sessionKey)
            continue
        }
        if (IsSnapshotExpired(freshSnap)) {
            assetPhase[asset] := "SESSION_ENDED"
            RecordSkippedModelSession(asset, "session ended before entry")
            Log(asset " Session ended before entry | " mode " checkpoint skipped for " sessionKey)
            continue
        }
        snapshot := freshSnap
        up := snapshot.up
        down := snapshot.down

        if (!IsValidProbabilityPrice(up) || !IsValidProbabilityPrice(down)) {
            Log(asset " Current Kalshi UP and DOWN asks are required; skipping this checkpoint")
            AdvanceModelCheckpoint(asset, sessionKey, snapshot)
            continue
        }

        UpdateKalshiLogStream(asset, snapshot)
        entryDecision := SelectModelKalshiUnderdog(modelSignal.up, modelSignal.down, modelSignal.confidence, up, down, minimumConfidence, maximumConfidence, minimumModelProbability, maximumModelProbability, minimumEntryPrice, maximumEntryPrice)
        LogStrategyField("MODEL CONFIDENCE", FmtProbability(modelSignal.confidence))
        LogStrategyField("MODEL UP PROB", FmtProbability(modelSignal.up))
        LogStrategyField("MODEL DOWN PROB", FmtProbability(modelSignal.down))
        Log_Multiline("=============================================`n"
            . "Kalshi: [ Up: " FmtPercent(up) ", Down: " FmtPercent(down) " ]`n"
            . "Model [ Up: " FmtPercent(modelSignal.up) ", Down: " FmtPercent(modelSignal.down) " ]`n"
            . "Model confidence: " FmtPercent(modelSignal.confidence) "`n"
            . "=============================================")
        if (Fill_and_Forget && assetSessionHasTrades[asset]) {
            Log(asset " Checkpoint analysis complete | " mode " entry already filled; holding the existing position to resolution")
            AdvanceModelCheckpoint(asset, sessionKey, snapshot)
            continue
        }
        if (!entryDecision.enter) {
            UpdateAgentPositionLogStream(asset)
            Log(asset " Checkpoint " assetNextAiCheckpointIndex[asset] " skipped | " entryDecision.reason)
            AdvanceModelCheckpoint(asset, sessionKey, snapshot)
            continue
        }

        side := entryDecision.side
        checkpointIndex := assetNextAiCheckpointIndex[asset]
        if (mode = "LIVE")
            fill := PlaceLiveKalshiEntry(asset, snapshot, modelSignal, side, checkpointIndex)
        else
            fill := SimulateKalshiEntry(asset, snapshot, side, checkpointIndex)
        if (!IsObject(fill)) {
            if (!liveEntryPaused)
                AdvanceModelCheckpoint(asset, sessionKey, snapshot)
            continue
        }
        assetSessionHasTrades[asset] := true
        AdvanceModelCheckpoint(asset, sessionKey, snapshot)
        UpdateKalshiLogStream(asset, snapshot)
        Log(asset " " mode (mode = "LIVE" ? " fill confirmed | " : " fill simulated | ") side " " KalshiFormatSize(fill.size) " @ " Fmt(fill.price) " | fees " FmtMoney(fill.fees) " | order " fill.orderId)
        if IsObject(positions[asset])
            Log(asset " Net " mode " position | " positions[asset].side " " KalshiFormatSize(positions[asset].size) " | average entry " FmtMoney(positions[asset].entry))
        else
            Log(asset " Net " mode " position | FLAT after offset")
        if (Fill_and_Forget)
            Log(asset " Fill_and_Forget enabled | remaining checkpoint analyses cancelled for this session; holding " mode " position to resolution")
        else
            Log(asset " Fill_and_Forget disabled | remaining checkpoints can place orders; opposite fills close matching contracts; any remaining net position is held to resolution")
    }

    ProcessPendingKalshiSettlements()
    UpdateKalshiPnlLogStreams()
    CheckMaxDailyPnlAtSessionEnd()
    Random, pollJitterMs, 0, 250
    sleepMs := pollIntervalMs + pollJitterMs
    Sleep %sleepMs%
}

return

; ==================== Position, settlement and PnL helpers ====================
SimulateKalshiEntry(asset, snapshot, side, checkpointIndex) {
    global orderSize
    price := (side = "UP") ? snapshot.up : snapshot.down
    fill := {orderId: "PAPER-" snapshot.marketTicker "-" checkpointIndex, size: orderSize + 0, price: price + 0, fees: 0}
    if (!ApplyKalshiEntry(asset, snapshot, side, fill.price, fill.size, fill.fees, fill.orderId))
        return false
    return fill
}

ApplyKalshiEntry(asset, snapshot, side, fillPrice, fillSize, entryFees, orderId) {
    global positions, assetSessionHasTrades, Fill_and_Forget
    if (Fill_and_Forget && (assetSessionHasTrades[asset] || IsObject(positions[asset])))
        return false
    ; Never combine contracts from different market sessions.
    if (IsObject(positions[asset]) && positions[asset].ticker != snapshot.marketTicker)
        return false

    ; Count the complete purchase once, before changing its size for netting.
    fill := { side: side, entry: fillPrice, entryFees: entryFees, size: fillSize, entryOrderId: orderId, ticker: snapshot.marketTicker, closeTime: snapshot.closeTime, exchangeIndex: snapshot.exchangeIndex, quarterIndex: CurrentQuarterIndex(), lastMark: "" }
    RecordKalshiEntryFillForAverage(fill)

    if !IsObject(positions[asset]) {
        positions[asset] := fill
    } else {
        pos := positions[asset]
        oldSize := pos.size + 0
        if (pos.side = side) {
            newSize := oldSize + fillSize
            pos.entry := ((pos.entry + 0) * oldSize + fillPrice * fillSize) / newSize
            pos.entryFees += entryFees
            pos.size := newSize
        } else {
            offsetSize := Min(oldSize, fillSize)
            closedPortion := pos.Clone()
            closedPortion.size := offsetSize
            closedPortion.entryFees := (pos.entryFees + 0) * offsetSize / oldSize

            ; An opposite binary buy closes the old side at 1 - the new ask.
            ; Realized PnL = (1 - old average entry - new ask) * matched size - fees.
            offsetSummary := {price: 1 - fillPrice, fees: entryFees * offsetSize / fillSize}
            RecordKalshiClosedTrade(asset, closedPortion, offsetSummary, "offset_by_" side " | order " orderId)

            ; Remove floating-point dust when fractional contract sizes cancel.
            remainingOldSize := Round(oldSize - offsetSize, 8)
            remainingFillSize := Round(fillSize - offsetSize, 8)
            if (remainingOldSize > 0) {
                pos.size := remainingOldSize
                pos.entryFees -= closedPortion.entryFees
            } else {
                positions.Delete(asset)
                if (remainingFillSize > 0) {
                    fill.size := remainingFillSize
                    fill.entryFees := entryFees - offsetSummary.fees
                    positions[asset] := fill
                }
            }
        }
    }

    if IsObject(positions[asset]) {
        pos := positions[asset]
        pos.lastMark := KalshiSnapshotPositionBid(snapshot, pos.side, pos.size)
    }
    return true
}

PositionSessionEnded(asset, snapshot := "") {
    global positions
    if !IsObject(positions[asset])
        return false

    pos := positions[asset]
    if (IsObject(snapshot) && snapshot.marketTicker != "" && pos.HasKey("ticker") && pos.ticker != "" && snapshot.marketTicker != pos.ticker)
        return true
    if (pos.HasKey("closeTime") && pos.closeTime != "") {
        minsLeft := MinutesUntilIsoUtc(pos.closeTime)
        if (minsLeft != "")
            return minsLeft <= 0
    }
    if (pos.HasKey("quarterIndex") && CurrentQuarterIndex() != pos.quarterIndex)
        return true
    return false
}

MarkHeldToResolution(asset) {
    global positions, assetPhase, pendingKalshiSettlements, mode
    if !IsObject(positions[asset])
        return

    pos := positions[asset]
    pos.asset := asset
    pos.lastMark := ""
    settlementKey := (pos.HasKey("ticker") && pos.ticker != "") ? pos.ticker : asset "|" A_TickCount
    pendingKalshiSettlements[settlementKey] := pos
    Log(asset " " mode " " pos.side " held to resolution | PnL settlement pending")
    positions.Delete(asset)
    UpdateAgentPositionLogStream(asset)
    ClearKalshiMarketCache(asset)
    assetPhase[asset] := "SETTLEMENT_PENDING"
}

UpdateKalshiLogStream(asset, snapshot) {
    if !IsObject(snapshot)
        return ""

    priceObj := GetCachedKalshiPriceObj(asset)
    livePrice := (IsObject(priceObj) && priceObj.HasKey("price") && priceObj.price > 0) ? priceObj.price : ""
    LiveDelta := ""
    if (livePrice != "" && IsObject(priceObj) && priceObj.HasKey("open15m") && priceObj.open15m > 0)
        LiveDelta := Abs(priceObj.open15m - livePrice)
    LogMonitoringStream(asset, snapshot, livePrice, LiveDelta)
    return LiveDelta
}

LogMonitoringStream(asset, snapshot, livePrice := "", LiveDelta := "") {
    global assetLastAiDecision, assetSessionQuarter
    if !IsObject(snapshot)
        return
    if (livePrice != "")
        LogStrategyField(asset, FmtOrNA(livePrice))
    else
        LogStrategyField(asset, "n/a")
    LogStrategyField("up", FmtOrNA(snapshot.up))
    LogStrategyField("down", FmtOrNA(snapshot.down))
    LogStrategyField("LIVE DELTA", FmtLiveDeltaOrNA(LiveDelta))
    sessionKey := snapshot.HasKey("marketTicker") ? snapshot.marketTicker : ""
    aiDecision := ns_ai_cached_decision(asset, sessionKey)
    if (!IsObject(aiDecision) && assetSessionQuarter[asset] = sessionKey)
        aiDecision := assetLastAiDecision[asset]
    modelSignal := ParseModelSignal(aiDecision)
    if IsObject(modelSignal) {
        LogStrategyField("MODEL CONFIDENCE", FmtProbability(modelSignal.confidence))
        LogStrategyField("MODEL UP PROB", FmtProbability(modelSignal.up))
        LogStrategyField("MODEL DOWN PROB", FmtProbability(modelSignal.down))
    } else {
        LogStrategyField("MODEL CONFIDENCE", "n/a")
        LogStrategyField("MODEL UP PROB", "n/a")
        LogStrategyField("MODEL DOWN PROB", "n/a")
    }
    UpdateAgentPositionLogStream(asset, aiDecision)
}

GetKalshiAverageFillForLogStream() {
    global kalshiAverageEntryFillNotional, kalshiAverageEntryFillSize
    ; This shared metric is the contract-weighted entry average for this run.
    ; Recorded fills remain included after positions settle or sessions change.
    if (kalshiAverageEntryFillSize <= 0)
        return ""
    return kalshiAverageEntryFillNotional / kalshiAverageEntryFillSize
}

UpdateAgentPositionLogStream(asset, aiDecision := "") {
    global positions, assetSessionHasTrades
    LogStrategyField("AVERAGE FILL", FmtAverageFillOrNA(GetKalshiAverageFillForLogStream()))
    positionValue := ""
    if IsObject(positions[asset]) && positions[asset].HasKey("side") {
        side := positions[asset].side
        if (side = "UP" || side = "DOWN")
            positionValue := side " " KalshiFormatSize(positions[asset].size)
    }
    if (positionValue = "" && assetSessionHasTrades.HasKey(asset) && assetSessionHasTrades[asset])
        positionValue := "FLAT"
    if (positionValue = "" && IsObject(aiDecision) && aiDecision.direction = "SKIP")
        positionValue := "SKIP"

    if (positionValue = "")
        LogStreamRemove("POSITION")
    else
        LogStrategyField("POSITION", positionValue)
}

GetCachedKalshiPriceObj(asset) {
    global assetPriceCache, assetPriceRefreshTick, priceRefreshMs
    nowTick := A_TickCount

    if (assetPriceCache.HasKey(asset) && assetPriceRefreshTick.HasKey(asset)) {
        if ((nowTick - assetPriceRefreshTick[asset]) < priceRefreshMs)
            return assetPriceCache[asset]
    }

    priceObj := GetKalshiPrice(asset)
    assetPriceRefreshTick[asset] := nowTick
    if (IsObject(priceObj) && priceObj.HasKey("price") && priceObj.price > 0) {
        assetPriceCache[asset] := priceObj
        return priceObj
    }

    if (assetPriceCache.HasKey(asset))
        return assetPriceCache[asset]
    return ""
}

ValidateAiCheckpoints(checkpoints) {
    if (!IsObject(checkpoints) || checkpoints.Length() < 1 || checkpoints.Count() != checkpoints.Length())
        return false
    previousCheckpoint := ""
    for _, checkpoint in checkpoints {
        if (IsObject(checkpoint) || !IsNumericStr(checkpoint))
            return false
        checkpoint += 0
        if (checkpoint < 0.5 || checkpoint > 15)
            return false
        if (previousCheckpoint != "" && checkpoint >= previousCheckpoint)
            return false
        previousCheckpoint := checkpoint
    }
    return true
}

ValidateConfidenceRange(confidenceRange) {
    if (!IsObject(confidenceRange) || confidenceRange.Length() != 2)
        return false
    minimum := confidenceRange[1]
    maximum := confidenceRange[2]
    if (IsObject(minimum) || IsObject(maximum) || !IsNumericStr(minimum) || !IsNumericStr(maximum))
        return false
    minimum += 0
    maximum += 0
    return minimum >= 0 && minimum <= maximum && maximum <= 1
}

ValidateSideRange(configuredRange) {
    if (!ValidateConfidenceRange(configuredRange))
        return false
    return (configuredRange[2] + 0 <= 0.50) || (configuredRange[1] + 0 >= 0.50)
}

FindNextAiCheckpointIndex(checkpoints, currentMinutesLeft, startingIndex := 1) {
    ; Allow a small crossing tolerance for polling/network latency, but skip
    ; checkpoints that were already missed instead of backfilling paid calls.
    checkpointGraceMinutes := 0.1
    if (!IsObject(checkpoints) || checkpoints.Length() < 1)
        return 0
    if (startingIndex < 1)
        startingIndex := 1
    if (currentMinutesLeft = "" || !IsNumericStr(currentMinutesLeft))
        return startingIndex <= checkpoints.Length() ? startingIndex : 0

    latestEligibleCheckpoint := (currentMinutesLeft + 0) + checkpointGraceMinutes
    for checkpointIndex, checkpoint in checkpoints {
        if (checkpointIndex < startingIndex)
            continue
        if ((checkpoint + 0) <= latestEligibleCheckpoint)
            return checkpointIndex
    }
    return 0
}

FormatAiCheckpoints(checkpoints) {
    if !IsObject(checkpoints)
        return "n/a"
    text := ""
    for _, checkpoint in checkpoints
        text .= (text = "" ? "" : ", ") FmtMinutes(checkpoint)
    return (text != "") ? text : "n/a"
}

RecordSkippedModelSession(asset, reason) {
    global assetSessionQuarter, assetSessionHasTrades, assetSessionSkipCounted, kalshiSkippedSessions, liveUnconfirmedTickers
    if (!assetSessionQuarter.HasKey(asset) || assetSessionHasTrades[asset] || assetSessionSkipCounted[asset]
        || liveUnconfirmedTickers.HasKey(assetSessionQuarter[asset]))
        return false
    assetSessionSkipCounted[asset] := true
    kalshiSkippedSessions++
    LogStrategyField("SKIPPED SESSIONS", kalshiSkippedSessions)
    Log(asset " SKIPPED session " assetSessionQuarter[asset] " | " reason " | skipped sessions=" kalshiSkippedSessions)
    return true
}

FinalizeExpiredModelSession(asset) {
    global assetSessionQuarter, assetSessionCloseTime, assetSessionStartQuarter, assetPhase
    if !assetSessionQuarter.HasKey(asset)
        return
    minutesLeft := MinutesUntilIsoUtc(assetSessionCloseTime[asset])
    if (minutesLeft != "") {
        if (minutesLeft > 0)
            return
    } else if (CurrentQuarterIndex() = assetSessionStartQuarter[asset]) {
        return
    }
    FinalizeKalshiTradedSession(asset, assetSessionQuarter[asset])
    RecordSkippedModelSession(asset, "session expired without a qualifying trade")
    ClearModelCachedDecision(asset, assetSessionQuarter[asset])
    assetPhase[asset] := "SESSION_ENDED"
}

AdvanceModelCheckpoint(asset, sessionKey, snapshot) {
    global modelCheckpoints, assetNextAiCheckpointIndex, assetPhase, assetSessionHasTrades, Fill_and_Forget
    ; Only Fill_and_Forget consumes all remaining checkpoints after a fill.
    if (Fill_and_Forget && assetSessionHasTrades[asset]) {
        ClearModelCachedDecision(asset, sessionKey)
        assetNextAiCheckpointIndex[asset] := 0
        assetPhase[asset] := "IN_POSITION"
        return
    }
    checkpointIndex := assetNextAiCheckpointIndex[asset]
    nextCheckpointIndex := FindNextAiCheckpointIndex(modelCheckpoints, SnapshotMinutesLeft(snapshot), checkpointIndex + 1)
    ; Consuming the checkpoint clears its cached decision so the next scheduled
    ; checkpoint requests fresh probabilities. Never retry this consumed checkpoint.
    ClearModelCachedDecision(asset, sessionKey)
    assetNextAiCheckpointIndex[asset] := nextCheckpointIndex
    if (nextCheckpointIndex < 1) {
        assetPhase[asset] := "CHECKPOINTS_COMPLETE"
        RecordSkippedModelSession(asset, "all checkpoints complete without a qualifying trade")
        Log(asset " Checkpoint " checkpointIndex " complete | all scheduled checkpoints complete; waiting for next session")
    } else {
        assetPhase[asset] := "WAIT_AI_CHECKPOINT"
        Log(asset " Checkpoint " checkpointIndex " complete | next checkpoint at " FmtMinutes(modelCheckpoints[nextCheckpointIndex]) " minutes remaining")
    }
    UpdateKalshiPnlLogStreams()
}

StopOnRejectedModelForecast(asset, sessionKey) {
    global __NS_AI_SESSION_DECISIONS
    if !IsObject(__NS_AI_SESSION_DECISIONS)
        return false
    cacheKey := ns_ai_cache_key(asset, sessionKey)
    if !__NS_AI_SESSION_DECISIONS.HasKey(cacheKey)
        return false
    cached := __NS_AI_SESSION_DECISIONS[cacheKey]
    if (!IsObject(cached) || cached.status != "EXPIRED")
        return false

    ; Some hosts treat missing helper freshness metadata as an expired forecast.
    ; Preserve that result: clearing it would allow another paid call next checkpoint.
    Log("ERROR: " asset " The AI host rejected the forecast as expired. A credit charge may already have completed; stopping further checkpoint requests.")
    Log("AI runtime diagnostics | helper=" ns_ai_backend_path() " | UTC=" A_NowUTC " | market=" sessionKey)
    Log("Check that NightShark and reactions/nightshark-ai.exe are matching builds and that Windows time is correct. Do not retry until the expiry rejection is resolved.")
    stopCode()
    return true
}

ClearModelCachedDecision(asset, sessionKey) {
    global __NS_AI_SESSION_DECISIONS
    if !IsObject(__NS_AI_SESSION_DECISIONS)
        return false
    cacheKey := ns_ai_cache_key(asset, sessionKey)
    if !__NS_AI_SESSION_DECISIONS.HasKey(cacheKey)
        return false
    __NS_AI_SESSION_DECISIONS.Delete(cacheKey)
    return true
}

NormalizeModelProbabilityValue(rawValue) {
    if IsObject(rawValue)
        return ""
    rawValue := Trim(rawValue)
    if !RegExMatch(rawValue, "^(-?(?:\d+(?:\.\d+)?|\.\d+))\s*(%)?$", valueMatch)
        return ""
    value := valueMatch1 + 0
    if (valueMatch2 = "%" || value > 1)
        value /= 100.0
    if (value < 0 || value > 1)
        return ""
    return value
}

ParseModelResponseNumber(decision, fields, labelPattern) {
    if !IsObject(decision)
        return ""
    for _, field in fields {
        if !decision.HasKey(field)
            continue
        value := NormalizeModelProbabilityValue(decision[field])
        if (value != "")
            return value
    }

    ; Older helpers retain labeled values only in a response summary.
    ; Accept decimals or percentages, including "UP 65%; DOWN 35%".
    pattern := "i)\b(?:" labelPattern ")[\s""'*]*[:=]?[\s""'*]*(-?(?:\d+(?:\.\d+)?|\.\d+)\s*%?)"
    for _, textField in ["reason", "response", "content"] {
        if (!decision.HasKey(textField) || IsObject(decision[textField]))
            continue
        if !RegExMatch(decision[textField] . "", pattern, numberMatch)
            continue
        value := NormalizeModelProbabilityValue(numberMatch1)
        if (value != "")
            return value
    }
    return ""
}

ParseModelProbabilities(decision) {
    up := ParseModelResponseNumber(decision, ["upProbability", "up_probability", "upProb", "up_prob"], "UP(?:[_\s]*(?:PROBABILITY|PROB))?")
    down := ParseModelResponseNumber(decision, ["downProbability", "down_probability", "downProb", "down_prob"], "DOWN(?:[_\s]*(?:PROBABILITY|PROB))?")
    if (up = "" || down = "")
        return false
    ; Binary probabilities should total 1; allow one percentage point of rounding.
    if (Abs(up + down - 1) > 0.010001)
        return false
    return {up: up, down: down}
}

ParseModelSignal(decision) {
    probabilities := ParseModelProbabilities(decision)
    confidence := ParseModelResponseNumber(decision, ["confidence", "confidenceScore", "confidence_score"], "CONFIDENCE(?:[_\s]*SCORE)?")
    ; Do not invent missing probabilities or substitute probability for confidence.
    if (!IsObject(probabilities) || confidence = "")
        return false
    return {up: probabilities.up, down: probabilities.down, confidence: confidence}
}

IsValidProbabilityPrice(price) {
    return IsNumericStr(price) && (price + 0) > 0 && (price + 0) < 1
}

SelectModelKalshiUnderdog(modelUp, modelDown, confidence, kalshiUp, kalshiDown, minimumConfidence, maximumConfidence, minimumModelProbability, maximumModelProbability, minimumEntryPrice, maximumEntryPrice) {
    result := {enter: false, side: "", reason: ""}
    if (confidence < minimumConfidence || confidence > maximumConfidence) {
        result.reason := "model confidence is outside the inclusive configured range"
        return result
    }
    upQualifies := modelUp >= minimumModelProbability && modelUp <= maximumModelProbability && kalshiUp >= minimumEntryPrice && kalshiUp <= maximumEntryPrice
    downQualifies := modelDown >= minimumModelProbability && modelDown <= maximumModelProbability && kalshiDown >= minimumEntryPrice && kalshiDown <= maximumEntryPrice
    if (upQualifies && downQualifies) {
        result.reason := "both sides satisfy the configured ranges; skipping ambiguous entry"
        return result
    }
    if (!upQualifies && !downQualifies) {
        result.reason := "neither side satisfies both the model probability and Kalshi ask ranges"
        return result
    }
    result.side := upQualifies ? "UP" : "DOWN"
    result.enter := true
    result.reason := "one side satisfies the model probability, Kalshi ask, and confidence ranges"
    return result
}

FmtOrNA(price) {
    if (price = "")
        return "n/a"
    return Fmt(price)
}

FmtAverageFillOrNA(price) {
    if (price = "")
        return "n/a"
    return Format("{:.4f}", price + 0)
}

FmtLiveDeltaOrNA(value) {
    if (value = "")
        return "n/a"

    value := value + 0
    if (Abs(value) >= 1)
        return Round(value, 2)
    return Round(value, 4)
}

FmtMinutes(value) {
    if (value = "")
        return "n/a"
    return Round(value + 0, 2)
}

FmtProbability(value) {
    if (value = "")
        return "n/a"
    return Round(value + 0, 4)
}

FmtPercent(value) {
    if (value = "")
        return "n/a"
    return Round((value + 0) * 100, 2) "%"
}

FormatConfidenceRange(minimum, maximum) {
    return "[" FmtPercent(minimum) ", " FmtPercent(maximum) "] inclusive"
}

Fmt(price) {
    return Round(price + 0, 2)
}

FmtMoney(value) {
    return Format("{:.4f}", value + 0)
}

FmtPnl(value) {
    if (value = "")
        return "n/a"
    value := Round(value + 0, 4)
    if (value > 0)
        return "+" Format("{:.4f}", value)
    return Format("{:.4f}", value)
}

KalshiFormatSize(size) {
    value := Round((size + 0) * 100) / 100.0
    text := Format("{:.2f}", value)
    while (InStr(text, ".") && SubStr(text, StrLen(text), 1) = "0")
        text := SubStr(text, 1, StrLen(text) - 1)
    if (SubStr(text, StrLen(text), 1) = ".")
        text := SubStr(text, 1, StrLen(text) - 1)
    return text
}

KalshiPositionAccountingReady(pos) {
    return IsObject(pos) && pos.HasKey("entry") && pos.HasKey("entryFees") && IsNumericStr(pos.size) && pos.size > 0
}

RecordKalshiEntryFillForAverage(pos) {
    global kalshiAverageEntryFillNotional, kalshiAverageEntryFillSize, kalshiAverageEntryFillOrderIds
    if !KalshiPositionAccountingReady(pos)
        return false

    orderId := pos.HasKey("entryOrderId") ? pos.entryOrderId : ""
    if (orderId = "" || kalshiAverageEntryFillOrderIds.HasKey(orderId))
        return false

    fillSize := pos.size + 0
    kalshiAverageEntryFillNotional += (pos.entry + 0) * fillSize
    kalshiAverageEntryFillSize += fillSize
    kalshiAverageEntryFillOrderIds[orderId] := true
    return true
}

RecordKalshiClosedTrade(asset, pos, exitSummary, reason) {
    global kalshiRealizedPnl, kalshiSessionRealizedPnl, mode
    size := pos.size + 0
    exitPrice := exitSummary.price + 0
    entryFees := pos.entryFees + 0
    exitFees := exitSummary.fees + 0
    pnl := (exitPrice - (pos.entry + 0)) * size - entryFees - exitFees

    kalshiRealizedPnl += pnl
    ticker := pos.ticker
    if (!kalshiSessionRealizedPnl.HasKey(ticker))
        kalshiSessionRealizedPnl[ticker] := 0
    kalshiSessionRealizedPnl[ticker] += pnl

    Log(asset " " mode " " pos.side " closed | entry " Fmt(pos.entry) " | exit fill " Fmt(exitPrice) " | size " KalshiFormatSize(size) " | fees " FmtMoney(entryFees + exitFees) " | net PnL " FmtPnl(pnl) " | " reason)
}

FinalizeKalshiTradedSession(asset, ticker) {
    global positions, pendingKalshiSettlements, kalshiSessionRealizedPnl, kalshiWins, kalshiCompletedTradedSessions, liveUnconfirmedTickers, mode
    if (!kalshiSessionRealizedPnl.HasKey(ticker) || pendingKalshiSettlements.HasKey(ticker) || liveUnconfirmedTickers.HasKey(ticker))
        return
    pos := positions[asset]
    if (IsObject(pos) && pos.ticker = ticker)
        return

    pnl := kalshiSessionRealizedPnl[ticker]
    kalshiSessionRealizedPnl.Delete(ticker)
    kalshiCompletedTradedSessions++
    if (Round(pnl, 4) > 0)
        kalshiWins++
    Log(asset " " mode " session " ticker " complete | net PnL " FmtPnl(pnl) " | wins=" kalshiWins "/" kalshiCompletedTradedSessions)
}

ProcessPendingKalshiSettlements() {
    global pendingKalshiSettlements, kalshiSettlementLastCheckTick, liveUnconfirmedTickers, mode
    resolvedKeys := []
    for settlementKey, pos in pendingKalshiSettlements {
        if (!IsObject(pos) || liveUnconfirmedTickers.HasKey(pos.ticker))
            continue

        nowTick := A_TickCount
        if (kalshiSettlementLastCheckTick.HasKey(settlementKey) && (nowTick - kalshiSettlementLastCheckTick[settlementKey]) < 8000)
            continue
        kalshiSettlementLastCheckTick[settlementKey] := nowTick

        settleSummary := (mode = "LIVE") ? LiveKalshiSettlement(pos) : PaperKalshiSettlement(pos)
        if !IsObject(settleSummary)
            continue
        RecordKalshiClosedTrade(pos.asset, pos, settleSummary, "held_to_resolution")
        resolvedKeys.Push(settlementKey)
        kalshiSettlementLastCheckTick.Delete(settlementKey)
    }
    for _, settlementKey in resolvedKeys {
        pos := pendingKalshiSettlements[settlementKey]
        pendingKalshiSettlements.Delete(settlementKey)
        FinalizeKalshiTradedSession(pos.asset, pos.ticker)
    }
}

PaperKalshiSettlement(pos) {
    response := LiveKalshiRead("/trade-api/v2/markets/" pos.ticker, false)
    market := response.market
    if (!IsObject(market) || market.ticker != pos.ticker || (market.result != "yes" && market.result != "no"))
        return false
    winningSide := (market.result = "yes") ? "UP" : "DOWN"
    return {price: (pos.side = winningSide) ? 1 : 0, fees: 0}
}

LogModelPredictionAudit(asset, snapshot, decision, checkpointIndex) {
    predictedDirection := decision.direction
    probabilities := ParseModelProbabilities(decision)
    if IsObject(probabilities)
        predictedDirection := (probabilities.up > probabilities.down) ? "UP" : ((probabilities.down > probabilities.up) ? "DOWN" : "SKIP")
    Log("MODEL PREDICTION AUDIT | provider=" decision.provider " | model=" decision.model " | asset=" asset " | market=" snapshot.marketTicker " | checkpoint=" checkpointIndex " | predicted_direction=" predictedDirection)
}

KalshiSnapshotPositionBid(snapshot, side, size := "") {
    if !IsObject(snapshot)
        return ""
    bidField := (side = "UP") ? "upBid" : "downBid"
    bidSizeField := (side = "UP") ? "upBidSize" : "downBidSize"
    if (!snapshot.HasKey(bidField) || snapshot[bidField] = "")
        return ""
    if (size != "") {
        if (!snapshot.HasKey(bidSizeField) || snapshot[bidSizeField] = "" || snapshot[bidSizeField] < ((size + 0) - 0.000001))
            return ""
    }
    if (snapshot[bidField] != "")
        return snapshot[bidField] + 0
    return ""
}

ComputeKalshiLivePnl() {
    global kalshiRealizedPnl, positions, pendingKalshiSettlements, kalshiHasUntrackedPosition
    if (kalshiHasUntrackedPosition || pendingKalshiSettlements.Count() > 0)
        return ""

    ; Offsets are already in realized PnL. Mark only the remaining net contracts
    ; at the executable bid, with confirmed entry fees deducted.
    pnl := kalshiRealizedPnl + 0
    for _, pos in positions {
        if !IsObject(pos) || !KalshiPositionAccountingReady(pos)
            return ""
        mark := pos.HasKey("lastMark") ? pos.lastMark : ""
        if (mark = "")
            return ""
        pnl += ((mark + 0) - (pos.entry + 0)) * (pos.size + 0) - (pos.entryFees + 0)
    }
    return pnl
}

KalshiSessionAccountingPending() {
    global pendingKalshiSettlements
    return pendingKalshiSettlements.Count() > 0
}

KalshiHasOpenOrUnsettledExposure() {
    global positions, kalshiHasUntrackedPosition
    if (kalshiHasUntrackedPosition)
        return true
    for _, pos in positions {
        if IsObject(pos)
            return true
    }
    if (KalshiSessionAccountingPending())
        return true
    return false
}

KalshiDailyPnlLimitsEnabled() {
    global Max_daily_profit, Max_daily_Loss
    return (Max_daily_profit + 0) > 0 || (Max_daily_Loss + 0) < 0
}

KalshiTradedSessionStillOpen() {
    global assetSessionHasTrades, assetSessionCloseTime, assetSessionStartQuarter
    for asset, hasTrades in assetSessionHasTrades {
        if (!hasTrades)
            continue
        minsLeft := MinutesUntilIsoUtc(assetSessionCloseTime[asset])
        if (minsLeft != "") {
            if (minsLeft > 0)
                return true
        } else if (CurrentQuarterIndex() = assetSessionStartQuarter[asset]) {
            return true
        }
    }
    return false
}

CheckMaxDailyPnlAtSessionEnd() {
    global Max_daily_profit, Max_daily_Loss, dailyPnlLimitTriggered, assetSessionQuarter
    if (dailyPnlLimitTriggered)
        return true
    if (!KalshiDailyPnlLimitsEnabled() || KalshiHasOpenOrUnsettledExposure() || KalshiTradedSessionStillOpen())
        return false

    livePnl := ComputeKalshiLivePnl()
    if (livePnl = "")
        return false

    limitName := ""
    limitValue := ""
    if ((Max_daily_profit + 0) > 0 && livePnl >= (Max_daily_profit + 0)) {
        limitName := "Max_daily_profit"
        limitValue := Max_daily_profit + 0
    } else if ((Max_daily_Loss + 0) < 0 && livePnl <= (Max_daily_Loss + 0)) {
        limitName := "Max_daily_Loss"
        limitValue := Max_daily_Loss + 0
    }
    if (limitName = "")
        return false

    ; Count any fully offset sessions that expired before this stop check.
    for asset, ticker in assetSessionQuarter
        FinalizeKalshiTradedSession(asset, ticker)
    dailyPnlLimitTriggered := true
    UpdateKalshiPnlLogStreams()
    Log("Agent daily PnL limit reached | " limitName "=" FmtPnl(limitValue) " | agent PnL=" FmtPnl(livePnl) " | no active positions | stopping script")
    stopCode()
    return true
}

UpdateKalshiPnlLogStreams() {
    global kalshiWins, kalshiCompletedTradedSessions, kalshiSkippedSessions, balanceRefreshMs
    LogStrategyField("AVERAGE FILL", FmtAverageFillOrNA(GetKalshiAverageFillForLogStream()))
    LogStrategyField("LIVE PNL", FmtPnl(ComputeKalshiLivePnl()))
    LogStrategyField("WINS", kalshiWins "/" kalshiCompletedTradedSessions)
    LogStrategyField("SKIPPED SESSIONS", kalshiSkippedSessions)
    balance := ns_ai_refresh_balance_logstream(balanceRefreshMs)
    if (balance != "")
        LogStrategyField("CREDITS", balance)
}

LogStrategyField(name, value) {
    global mode
    if (mode = "LIVE")
        LogStream(name, value)
    else
        LogStreamYellow(name, value)
}

NormalizeKalshiExchangeIndex(exchangeIndex) {
    exchangeIndex := Trim(exchangeIndex)
    if !RegExMatch(exchangeIndex, "^-?\d+$")
        return -1
    exchangeIndex += 0
    return (exchangeIndex >= -1) ? exchangeIndex : -1
}

; ==================== Market data and formatting helpers ====================
CurrentUtcNowAhk() {
    nowUtc := A_NowUTC
    if (nowUtc != "")
        return nowUtc

    out := Trim(RunCMD("powershell -NoProfile -Command ""[DateTime]::UtcNow.ToString('yyyyMMddHHmmss')""", A_ScriptDir))
    if RegExMatch(out, "^\d{14}$")
        return out
    return ""
}

FormatAssetList(assetList) {
    if !IsObject(assetList)
        return ""
    assetText := ""
    for _, asset in assetList
        assetText .= (assetText = "" ? "" : ", ") asset
    return assetText
}

CurrentQuarterIndex() {
    utc := CurrentUtcNowAhk()
    if (utc = "") {
        totalMinutes := (A_Hour + 0) * 60 + (A_Min + 0)
        return Floor(totalMinutes / 15)
    }
    hh := SubStr(utc, 9, 2) + 0
    mm := SubStr(utc, 11, 2) + 0
    totalMinutes := hh * 60 + mm
    return Floor(totalMinutes / 15)
}

SnapshotMinutesLeft(snapshot) {
    if !IsObject(snapshot)
        return ""

    if (snapshot.HasKey("closeTime") && snapshot.closeTime != "") {
        minsLeft := MinutesUntilIsoUtc(snapshot.closeTime)
        if (minsLeft != "")
            return minsLeft
    }

    if (snapshot.HasKey("minutesLeft"))
        return snapshot.minutesLeft
    return ""
}

IsSnapshotExpired(snapshot, cutoffMinutes := 0) {
    minsLeft := SnapshotMinutesLeft(snapshot)
    return (minsLeft != "" && minsLeft <= cutoffMinutes)
}

ClearKalshiMarketCache(asset) {
    global assetSnapshotCache, assetMarketRefreshTick
    if (assetSnapshotCache.HasKey(asset))
        assetSnapshotCache.Delete(asset)
    if (assetMarketRefreshTick.HasKey(asset))
        assetMarketRefreshTick.Delete(asset)
}

GetKalshiMarketSnapshot(asset, ByRef failure) {
    global assetSeriesMap, assetSnapshotCache, assetMarketRefreshTick, marketRefreshMs
    if !assetSeriesMap.HasKey(asset) {
        failure := "no Kalshi series for " asset
        return false
    }
    series := assetSeriesMap[asset]
    cached := assetSnapshotCache[asset]
    if (IsObject(cached) && A_TickCount - assetMarketRefreshTick[asset] < marketRefreshMs && !IsSnapshotExpired(cached))
        return RefreshKalshiBestAsks(cached, failure) ? cached : false

    response := LiveKalshiRead("/trade-api/v2/markets?series_ticker=" series "&status=open&limit=1", false, readFailure)
    if !IsObject(response) {
        failure := "market list " readFailure
        return false
    }
    market := response.markets[1]
    if !IsObject(market) {
        failure := "Kalshi listed no open market for " series
        return false
    }
    if (market.status != "active" || InStr(market.ticker, series "-") != 1
        || !RegExMatch(market.ticker, "^[A-Z0-9-]{1,44}$")) {
        failure := "Kalshi market list returned an inactive or invalid market"
        return false
    }
    shard := NormalizeKalshiExchangeIndex(market.exchange_index)
    minutes := MinutesUntilIsoUtc(market.close_time)
    if (shard < 0 || !IsNumericStr(minutes)) {
        failure := "invalid shard or close time for " market.ticker
        return false
    }
    if (minutes <= 0) {
        failure := "Kalshi market list still shows expired market " market.ticker
        return false
    }

    snapshot := {marketTicker: market.ticker, exchangeIndex: shard, closeTime: market.close_time}
    assetSnapshotCache[asset] := snapshot
    assetMarketRefreshTick[asset] := A_TickCount
    return RefreshKalshiBestAsks(snapshot, failure) ? snapshot : false
}

RefreshKalshiBestAsks(snapshot, ByRef failure := "") {
    failure := ""
    if (!IsObject(snapshot) || !RegExMatch(snapshot.marketTicker, "^[A-Z0-9-]{1,44}$")) {
        failure := "invalid market ticker for order book"
        return false
    }

    snapshot.up := ""
    snapshot.down := ""
    snapshot.upBid := ""
    snapshot.downBid := ""
    snapshot.upBidSize := ""
    snapshot.downBidSize := ""

    response := LiveKalshiRead("/trade-api/v2/markets/" snapshot.marketTicker "/orderbook?depth=1", false, readFailure)
    if !IsObject(response) {
        failure := "order book for " snapshot.marketTicker " " readFailure
        return false
    }
    book := response.orderbook_fp
    if !IsObject(book) {
        failure := "Kalshi omitted the order book for " snapshot.marketTicker
        return false
    }

    yesLevel := book.yes_dollars[1]
    noLevel := book.no_dollars[1]
    if (IsObject(yesLevel) && IsValidProbabilityPrice(yesLevel[1]) && IsNumericStr(yesLevel[2]) && yesLevel[2] > 0) {
        snapshot.down := Round(1 - (yesLevel[1] + 0), 4)
        snapshot.upBid := yesLevel[1] + 0
        snapshot.upBidSize := yesLevel[2] + 0
    }
    if (IsObject(noLevel) && IsValidProbabilityPrice(noLevel[1]) && IsNumericStr(noLevel[2]) && noLevel[2] > 0) {
        snapshot.up := Round(1 - (noLevel[1] + 0), 4)
        snapshot.downBid := noLevel[1] + 0
        snapshot.downBidSize := noLevel[2] + 0
    }
    if (snapshot.up = "" && snapshot.down = "") {
        failure := "Kalshi order book has no priced bids for " snapshot.marketTicker
        return false
    }
    return true
}

IsNumericStr(s) {
    s := Trim(s)
    return RegExMatch(s, "^-?\d+(\.\d+)?$")
}

MinutesUntilIsoUtc(iso) {
    ts := IsoUtcToAhk(iso)
    if (ts = "")
        return ""

    nowUtc := CurrentUtcNowAhk()
    if (nowUtc = "")
        return ""

    diff := ts
    EnvSub, diff, %nowUtc%, Seconds
    return diff / 60.0
}

IsoUtcToAhk(iso) {
    if !RegExMatch(iso, "O)^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(?:\.\d+)?(?:Z|\+00:00)$", timestamp)
        return ""
    return timestamp[1] timestamp[2] timestamp[3] timestamp[4] timestamp[5] timestamp[6]
}

; ==================== Live order preflight and reconciliation ====================
PlaceLiveKalshiEntry(asset, snapshot, signal, side, checkpointIndex) {
    global positions, orderSize, modelCheckpoints, liveConfirmedOrderIds, assetSessionHasTrades, Fill_and_Forget
    global minimumConfidence, maximumConfidence, minimumModelProbability, maximumModelProbability, minimumEntryPrice, maximumEntryPrice
    global liveIntentPath, liveSignerRetryAt, signerRetryMs

    ticker := snapshot.marketTicker
    shard := snapshot.exchangeIndex
    pos := positions[asset]
    if (side != "UP" && side != "DOWN")
        return SkipLiveEntry(asset, "invalid contract side")
    if (shard < 0 || !RegExMatch(ticker, "^[A-Z0-9-]{1,44}$") || checkpointIndex < 1 || checkpointIndex > modelCheckpoints.Length())
        return SkipLiveEntry(asset, "market routing or checkpoint is invalid")
    if ((IsObject(pos) && (pos.ticker != ticker || pos.exchangeIndex != shard)) || (Fill_and_Forget && assetSessionHasTrades[asset]))
        return SkipLiveEntry(asset, "existing strategy position prevents this checkpoint")
    if (LiveEntrySecondsLeft(snapshot.closeTime, checkpointIndex) <= 0)
        return SkipLiveEntry(asset, "the checkpoint or trading window expired")

    if (!LiveKalshiShardOpen(shard))
        return SkipLiveEntry(asset, "exchange shard is paused or its status could not be verified")

    route := "ticker=" ticker "&exchange_index=" shard

    ; Stable across agents and restarts for the same market and scheduled minute.
    clientId := "NS-FAV-" ticker "-" StrReplace(RTrim(RTrim(Format("{:.6f}", modelCheckpoints[checkpointIndex]), "0"), "."), ".", "_")
    orderIntent := ticker " | shard " shard " | " side " " KalshiFormatSize(orderSize) " | client order " clientId
    if (!WriteLiveIntent(orderIntent)) {
        PauseLiveEntries("Could not reserve the order journal at " liveIntentPath)
        return false
    }

    keepIntent := false
    try {
        orders := ReadLiveOrderList(route)
        if !IsObject(orders)
            return SkipLiveEntry(asset, "could not verify the market's order history")
        for _, order in orders {
            if (!IsObject(order) || order.ticker != ticker || order.order_id = "" || !IsNumericStr(order.fill_count_fp)
                || order.fill_count_fp < 0 || !order.HasKey("status"))
                return SkipLiveEntry(asset, "incomplete account order data")
            if (order.client_order_id = clientId || order.status = "resting" || order.status != "executed" && order.status != "canceled")
                return SkipLiveEntry(asset, "the checkpoint already has an order or the market has a nonterminal order")
            if (order.fill_count_fp > 0 && !liveConfirmedOrderIds.HasKey(order.order_id)) {
                if (assetSessionHasTrades[asset])
                    PauseLiveEntries("An external fill changed the tracked state for " ticker, ticker)
                return SkipLiveEntry(asset, "there are fills from outside this run in " ticker)
            }
        }

        expectedBefore := IsObject(pos) ? (pos.side = "UP" ? pos.size : -pos.size) : 0
        offsetsPosition := IsObject(pos) && pos.side != side
        actualBefore := ReadLiveNetPosition(route, ticker, offsetsPosition)
        if (!IsNumericStr(actualBefore))
            return SkipLiveEntry(asset, offsetsPosition ? "could not verify the position and netting for this offset" : "could not verify the signed Kalshi position")
        if (Abs(expectedBefore - actualBefore) > 0.000001) {
            if (assetSessionHasTrades[asset])
                PauseLiveEntries("Tracked position differs from Kalshi for " ticker, ticker)
            return SkipLiveEntry(asset, "the account position differs from the strategy position")
        }

        market := LiveKalshiRead("/trade-api/v2/markets/" ticker, false).market
        if (!IsObject(market) || market.ticker != ticker || (market.status != "active" && market.status != "open")
            || NormalizeKalshiExchangeIndex(market.exchange_index) != shard || market.close_time != snapshot.closeTime)
            return SkipLiveEntry(asset, "verified market status, close time or shard differs from the checkpoint")

        balance := LiveKalshiBalance(shard)
        if (!IsNumericStr(balance))
            return SkipLiveEntry(asset, "could not verify available cash on shard " shard)

        ; Funding can outlast a quote. Always read the book again after a transfer.
        Loop, 2 {
            quoteStart := DllCall("GetTickCount64", "Int64")
            quote := snapshot.Clone()
            if (!RefreshKalshiBestAsks(quote) || !IsValidProbabilityPrice(quote.up) || !IsValidProbabilityPrice(quote.down)
                || quote.up + quote.down < 1 - 0.000001)
                return SkipLiveEntry(asset, "fresh two-sided order book unavailable or crossed")
            gate := SelectModelKalshiUnderdog(signal.up, signal.down, signal.confidence, quote.up, quote.down
                , minimumConfidence, maximumConfidence, minimumModelProbability, maximumModelProbability, minimumEntryPrice, maximumEntryPrice)
            if (!gate.enter || gate.side != side)
                return SkipLiveEntry(asset, "the fresh order book no longer qualifies")
            price := (side = "UP") ? quote.up : quote.down
            availableSize := (side = "UP") ? quote.downBidSize : quote.upBidSize
            if (availableSize + 0.000001 < orderSize)
                return SkipLiveEntry(asset, "the best ask has only " KalshiFormatSize(availableSize) " contracts")

            ; Reserve the full buy cost and a fee allowance, even when the fill would offset a position.
            feeAllowance := orderSize * 0.10 + 0.01
            needed := orderSize * price + feeAllowance
            if (!LiveOrderWithinLossBudget(asset, side, orderSize, needed))
                return SkipLiveEntry(asset, "worst-case run PnL would cross Max_daily_Loss")

            if (balance + 0.000001 >= needed)
                break
            if (shard != 2 || A_Index = 2)
                return SkipLiveEntry(asset, "available shard cash $" FmtMoney(balance) " is below $" FmtMoney(needed) " including fee allowance")
            if (!FundLiveShardTwo(asset, snapshot, checkpointIndex, needed, balance, keepIntent))
                return false
        }

        secondsLeft := LiveEntrySecondsLeft(market.close_time, checkpointIndex)
        if (secondsLeft <= 0)
            return SkipLiveEntry(asset, "the checkpoint or trading window expired during preflight")
        sendBy := Min(quoteStart + 5000, DllCall("GetTickCount64", "Int64") + secondsLeft * 1000 - 1000)
        bookSide := (side = "UP") ? "bid" : "ask"
        yesPrice := (side = "UP") ? price : 1 - price
        payload := "{""ticker"":""" ticker """,""side"":""" bookSide """,""count"":""" Format("{:.2f}", orderSize)
            . """,""price"":""" Format("{:.4f}", yesPrice) """,""time_in_force"":""fill_or_kill"""
            . ",""self_trade_prevention_type"":""taker_at_cross"",""cancel_order_on_pause"":true"
            . ",""exchange_index"":" shard ",""client_order_id"":""" clientId """}"

        keepIntent := true
        Log(asset " sending Live order.")
        response := LiveKalshiRequest("POST", "/trade-api/v2/portfolio/events/orders", payload, true, sendBy)
        if (IsObject(response) && response.notSent) {
            keepIntent := false
            if (response.reason = "signer failed") {
                liveSignerRetryAt := DllCall("GetTickCount64", "Int64") + signerRetryMs
                return SkipLiveEntry(asset, "Kalshi signer failed before order submission (" response.detail ") | will recheck authentication before the next checkpoint")
            }
            return SkipLiveEntry(asset, response.reason)
        }
        if (LiveOrderRejected(response, reason)) {
            keepIntent := false
            if (response.status = 401 || response.status = 403)
                PauseLiveEntries("Kalshi rejected live order authorization (HTTP " response.status ")")
            if (reason = "fill_or_kill_insufficient_resting_volume")
                reason := "insufficient liquidity at the order price"
            return SkipLiveEntry(asset, "Kalshi rejected the limit order | " reason)
        }

        outcome := ConfirmLiveKalshiOrder(response, ticker, route, clientId, bookSide, orderSize)
        if !IsObject(outcome) {
            PauseLiveEntries("Order could not be confirmed | " ticker " | client order " clientId " | verify it in Kalshi", ticker)
            return false
        }

        if (outcome.size > 0) {
            fillRoute := route "&order_id=" outcome.orderId
            fill := ""
            Loop, 5 {
                fill := ReadLiveOrderFills(fillRoute, ticker, outcome, side, price)
                if IsObject(fill)
                    break
                Sleep 500
            }
            if !IsObject(fill) {
                PauseLiveEntries("Fill quantity, prices or fees could not be confirmed | order " outcome.orderId, ticker)
                return false
            }
        }
        expectedAfter := Round(expectedBefore + (side = "UP" ? outcome.size : -outcome.size), 2)
        positionConfirmed := false
        Loop, 5 {
            actualAfter := ReadLiveNetPosition(route, ticker, offsetsPosition)
            if (IsNumericStr(actualAfter) && Abs(actualAfter - expectedAfter) < 0.000001) {
                positionConfirmed := true
                break
            }
            Sleep 500
        }
        if (!positionConfirmed) {
            PauseLiveEntries("Net position could not be reconciled | order " outcome.orderId " | expected " expectedAfter, ticker)
            return false
        }
        if (outcome.size = 0) {
            keepIntent := false
            return SkipLiveEntry(asset, "the order is terminal with zero fills")
        }

        if (!ApplyKalshiEntry(asset, quote, side, fill.price, fill.size, fill.fees, fill.orderId)) {
            PauseLiveEntries("A confirmed fill could not be recorded | order " fill.orderId, ticker)
            return false
        }
        liveConfirmedOrderIds[fill.orderId] := true
        keepIntent := false
        if (fill.size < orderSize - 0.000001)
            PauseLiveEntries("Kalshi returned an unexpected partial fill | accounted order " fill.orderId)
        return fill
    } catch err {
        PauseLiveEntries("Unexpected error processing " ticker " at script line " err.Line, keepIntent ? ticker : "")
        return false
    } finally {
        if (!keepIntent) {
            FileDelete, %liveIntentPath%
            if FileExist(liveIntentPath)
                PauseLiveEntries("Could not clear the order journal at " liveIntentPath)
        }
    }
}

LiveOrderWithinLossBudget(asset, side, size, maxCost) {
    global Max_daily_Loss, kalshiRealizedPnl, positions, pendingKalshiSettlements
    if (Max_daily_Loss >= 0)
        return true

    ; Assume zero payoff for each open or unresolved market. Opposite contracts
    ; in the current market lock in $1 per offset, even when neither outcome is known.
    worstBefore := kalshiRealizedPnl
    for _, pos in positions
        worstBefore -= pos.size * pos.entry + pos.entryFees
    for _, pos in pendingKalshiSettlements
        worstBefore -= pos.size * pos.entry + pos.entryFees
    pos := positions[asset]
    lockedPayout := (IsObject(pos) && pos.side != side) ? Min(size, pos.size) : 0
    worstAfter := worstBefore + lockedPayout - maxCost
    return worstAfter >= Max_daily_Loss || worstAfter >= worstBefore
}

LiveEntrySecondsLeft(closeTime, checkpointIndex) {
    global modelCheckpoints
    remaining := MinutesUntilIsoUtc(closeTime)
    if (!IsNumericStr(remaining))
        return 0
    nextCheckpoint := modelCheckpoints[checkpointIndex + 1]
    return remaining * 60 - Max(20, nextCheckpoint * 60)
}

SkipLiveEntry(asset, reason) {
    Log(asset " LIVE checkpoint skipped | " reason)
    return false
}

LiveSignerReadyForEntry() {
    global liveSignerRetryAt, signerRetryMs
    if (!liveSignerRetryAt)
        return true

    now := DllCall("GetTickCount64", "Int64")
    if (now < liveSignerRetryAt)
        return false

    liveSignerRetryAt := now + signerRetryMs
    if (!IsNumericStr(LiveKalshiBalance()))
        return false

    liveSignerRetryAt := 0
    Log("Kalshi signer and authentication recovered | live checks resume at the next eligible checkpoint")
    return true
}

PauseLiveEntries(reason, uncertainTicker := "") {
    global liveEntryPaused, liveUnconfirmedTickers, kalshiHasUntrackedPosition, liveIntentPath
    liveEntryPaused := true
    if (uncertainTicker != "") {
        liveUnconfirmedTickers[uncertainTicker] := true
        kalshiHasUntrackedPosition := true
        Log("Review the market and order history in Kalshi. If an intent file exists, clear it after resolving the order: " liveIntentPath)
    }
    Log("ERROR: LIVE orders paused | " reason)
}

ReadLiveOrderList(route) {
    ; This list defaults to every account. Scope it to the primary account used for orders.
    page := LiveKalshiRead("/trade-api/v2/portfolio/orders?" route "&subaccount=0&limit=1000")
    return (IsObject(page.orders) && page.HasKey("cursor") && page.cursor = "") ? page.orders : false
}

ReadLiveNetPosition(route, ticker, requireNetting) {
    page := LiveKalshiRead("/trade-api/v2/portfolio/positions?" route "&limit=10")
    if (!IsObject(page.market_positions) || !page.HasKey("cursor") || page.cursor != "")
        return ""
    if (page.market_positions.Count() = 0)
        return 0
    row := page.market_positions[1]
    if (page.market_positions.Count() != 1 || !IsObject(row) || row.ticker != ticker
        || !IsNumericStr(row.position_fp) || (requireNetting && row.netting_enabled != 1))
        return ""
    return row.position_fp + 0
}

LiveOrderRejected(response, ByRef reason) {
    if !IsObject(response)
        return false
    reason := response.data.code
    if (response.status = 401 || response.status = 403 || response.status = 429) {
        reason := "HTTP " response.status
        return true
    }
    return (response.status >= 400 && response.status < 500
        && RegExMatch(reason, "^(fill_or_kill_insufficient_resting_volume|market_inactive|invalid_order|invalid_parameters|invalid_price|invalid_order_size|insufficient_balance|insufficient_shard_balance|market_not_found|too_many_open_orders|exchange_paused|trading_paused)$"))
}

ConfirmLiveKalshiOrder(response, ticker, route, clientId, bookSide, requestedSize) {
    data := IsObject(response) ? response.data : ""
    if (IsObject(data) && (response.status = 201 || response.status = 200)
        && data.client_order_id == clientId && RegExMatch(data.order_id, "^[a-zA-Z0-9-]+$")
        && IsNumericStr(data.fill_count) && IsNumericStr(data.remaining_count) && data.remaining_count = 0
        && data.fill_count = requestedSize)
        return {orderId: data.order_id, size: data.fill_count + 0}

    cancelAttempted := false
    Loop, 5 {
        orders := ReadLiveOrderList(route)
        if IsObject(orders) {
            for _, order in orders {
                if (!IsObject(order) || !(order.client_order_id == clientId))
                    continue
                if (order.ticker != ticker || order.book_side != bookSide || !RegExMatch(order.order_id, "^[a-zA-Z0-9-]+$")
                    || !IsNumericStr(order.initial_count_fp) || order.initial_count_fp != requestedSize)
                    return false
                if (order.status = "resting" && !cancelAttempted) {
                    cancelAttempted := true
                    LiveKalshiRequest("DELETE", "/trade-api/v2/portfolio/events/orders/" order.order_id "?" StrReplace(route, "ticker=", "market_ticker="))
                }
                if ((order.status = "executed" || order.status = "canceled")
                    && IsNumericStr(order.fill_count_fp) && order.fill_count_fp >= 0 && order.fill_count_fp <= requestedSize)
                    return {orderId: order.order_id, size: order.fill_count_fp + 0}
            }
        }
        Sleep 500
    }
    return false
}

ReadLiveOrderFills(route, ticker, outcome, side, limitPrice) {
    ; Fills uses an order ID and shard filter. Exact fee totals come from each execution.
    page := LiveKalshiRead("/trade-api/v2/portfolio/fills?" route "&limit=1000")
    if (!IsObject(page.fills) || !page.HasKey("cursor") || page.cursor != "")
        return false
    quantity := 0
    notional := 0
    fees := 0
    seen := {}
    expectedSide := (side = "UP") ? "yes" : "no"
    for _, row in page.fills {
        if (!IsObject(row) || row.order_id != outcome.orderId || row.ticker != ticker || row.outcome_side != expectedSide
            || row.fill_id = "" || seen.HasKey(row.fill_id) || !IsNumericStr(row.count_fp) || row.count_fp <= 0
            || !IsNumericStr(row.fee_cost))
            return false
        fillPrice := (side = "UP") ? row.yes_price_dollars : row.no_price_dollars
        if (!IsValidProbabilityPrice(fillPrice) || fillPrice > limitPrice + 0.000001)
            return false
        seen[row.fill_id] := true
        quantity += row.count_fp
        notional += row.count_fp * fillPrice
        fees += row.fee_cost
    }
    if (quantity <= 0 || Abs(quantity - outcome.size) > 0.000001)
        return false
    return {orderId: outcome.orderId, size: outcome.size, price: notional / quantity, fees: fees}
}

LiveKalshiSettlement(pos) {
    page := LiveKalshiRead("/trade-api/v2/portfolio/settlements?ticker=" pos.ticker "&subaccount=0&limit=10")
    if !IsObject(page.settlements)
        return false
    for _, row in page.settlements {
        if (!IsObject(row) || row.ticker != pos.ticker || NormalizeKalshiExchangeIndex(row.exchange_index) != pos.exchangeIndex)
            continue
        expectedQty := (pos.side = "UP") ? row.yes_count_fp : row.no_count_fp
        oppositeQty := (pos.side = "UP") ? row.no_count_fp : row.yes_count_fp
        if (!IsNumericStr(expectedQty) || !IsNumericStr(oppositeQty) || Abs(expectedQty - pos.size) > 0.000001 || oppositeQty != 0
            || !IsNumericStr(row.revenue_dollars) || row.revenue_dollars < 0 || row.revenue_dollars > pos.size + 0.000001) {
            PauseLiveEntries("Kalshi settlement differs from the tracked position for " pos.ticker, pos.ticker)
            return false
        }
        ; revenue_dollars is the exact payout after settlement rounding fees.
        payout := row.revenue_dollars + 0
        return {price: payout / pos.size, fees: 0}
    }
    return false
}

LiveKalshiShardOpen(shard) {
    status := LiveKalshiRead("/trade-api/v2/exchange/status", false)
    if (shard = 0)
        return status.exchange_active = 1 && status.trading_active = 1
    if IsObject(status.exchange_index_statuses) {
        for _, state in status.exchange_index_statuses {
            if (NormalizeKalshiExchangeIndex(state.exchange_index) = shard)
                return state.exchange_active = 1 && state.trading_active = 1
        }
    }
    return false
}

LiveKalshiBalance(shard := -1) {
    path := "/trade-api/v2/portfolio/balance"
    if (shard >= 0)
        path .= "?exchange_index=" shard
    response := LiveKalshiRequest("GET", path)
    if (!IsObject(response) || response.status != 200) {
        ; Kalshi can report a missing user record before a shard's first transfer.
        if (shard = 2 && IsObject(response) && response.status != 401 && response.status != 403
            && InStr(response.data.code, "user_not_found") = 1)
            return 0
        return ""
    }
    balance := response.data
    if IsNumericStr(balance.balance_dollars)
        return balance.balance_dollars + 0
    if IsNumericStr(balance.balance)
        return balance.balance / 100.0
    return ""
}

FundLiveShardTwo(asset, snapshot, checkpointIndex, needed, ByRef balance, ByRef keepIntent) {
    global liveIntentPath
    amount := Ceil((needed - balance) * 10000 - 0.000001)
    if (amount <= 0)
        return true

    ; The balance endpoint can be limited to one call per second per account.
    Sleep 1000
    sourceBalance := LiveKalshiBalance(0)
    if (!IsNumericStr(sourceBalance) || Floor(sourceBalance * 10000 + 0.000001) < amount)
        return SkipLiveEntry(asset, "shard 0 has insufficient verified cash for the shard 2 top-up")

    secondsLeft := LiveEntrySecondsLeft(snapshot.closeTime, checkpointIndex)
    if (secondsLeft <= 1)
        return SkipLiveEntry(asset, "the checkpoint or trading window expired before funding")
    transferDeadline := DllCall("GetTickCount64", "Int64") + (secondsLeft - 1) * 1000

    clientTransferId := NewLiveTransferId()
    if (clientTransferId = "" || !WriteLiveIntent("shard 0 to shard 2 | amount " amount " centicents | client transfer " clientTransferId, true))
        return SkipLiveEntry(asset, "could not record the shard funding intent")

    payload := "{""source"":""event_contract"",""destination"":""event_contract"",""amount"":" amount
        . ",""client_transfer_id"":""" clientTransferId """,""source_exchange_shard"":0,""destination_exchange_shard"":2"
        . ",""source_subaccount"":0,""destination_subaccount"":0}"

    keepIntent := true
    response := LiveKalshiRequest("POST", "/trade-api/v2/portfolio/intra_exchange_instance_transfer", payload, true, transferDeadline)
    if (IsObject(response) && response.notSent) {
        keepIntent := false
        return SkipLiveEntry(asset, "shard funding request stopped before submission | " response.reason)
    }
    if (IsObject(response) && (response.status = 400 || response.status = 401 || response.status = 403 || response.status = 429)) {
        keepIntent := false
        return SkipLiveEntry(asset, "Kalshi rejected shard funding | HTTP " response.status)
    }

    transferId := (IsObject(response) && response.status = 200) ? response.data.transfer_id : ""
    if RegExMatch(transferId, "^[A-Za-z0-9_-]{1,128}$") {
        WriteLiveIntent("Kalshi transfer " transferId, true)
        Log(asset " Shard 2 top-up requested from shard 0 | $" Format("{:.4f}", amount / 10000.0) " | transfer " transferId)
        confirmBy := DllCall("GetTickCount64", "Int64") + 10000
        while (DllCall("GetTickCount64", "Int64") < confirmBy) {
            Sleep 1000
            data := LiveKalshiRead("/trade-api/v2/portfolio/intra_exchange_instance_transfers/" transferId)
            transfer := data.transfer
            if (!IsObject(transfer) || transfer.transfer_id != transferId)
                continue
            if (transfer.status = "failed") {
                keepIntent := false
                return SkipLiveEntry(asset, "Kalshi reported that shard funding failed | transfer " transferId)
            }
            if (transfer.status = "complete") {
                keepIntent := false
                balance := LiveKalshiBalance(2)
                if (!IsNumericStr(balance) || balance + 0.000001 < needed)
                    return SkipLiveEntry(asset, "shard funding completed | available cash is still below the order requirement or could not be verified")
                Log(asset " Shard 2 funding confirmed | $" FmtMoney(balance) " available")
                return true
            }
        }
    }

    PauseLiveEntries("Shard funding needs reconciliation | client transfer " clientTransferId " | journal " liveIntentPath)
    return false
}

NewLiveTransferId() {
    VarSetCapacity(guid, 16, 0)
    VarSetCapacity(guidText, 78, 0)
    if (DllCall("Ole32\CoCreateGuid", "Ptr", &guid, "Int") != 0
        || DllCall("Ole32\StringFromGUID2", "Ptr", &guid, "Ptr", &guidText, "Int", 39, "Int") != 39)
        return ""
    return SubStr(StrGet(&guidText, "UTF-16"), 2, 36)
}

; ==================== Credentials, signed requests and order intent ====================
LiveKalshiStartup() {
    global liveApiKeyId, livePrivateKeyPath, liveSignerPath, liveIntentPath, assetSeriesMap, assets

    ; Discover NightShark's existing Kalshi credential reactions at startup, as in Kalshi v5.
    liveApiKeyId := ReadLiveCredential(ResolveLiveKalshiFile("reactions\apikey.json"))
    livePrivateKeyPath := ResolveLiveKalshiFile("reactions\privatekey.json")
    if (!RegExMatch(liveApiKeyId, "^[a-zA-Z0-9-]{1,100}$") || !InStr(ReadLiveCredential(livePrivateKeyPath), "PRIVATE KEY-----")) {
        Log("ERROR: Kalshi credentials are missing or invalid. Use the same API key and private key reactions as Kalshi v5.")
        return false
    }
    liveSignerPath := ResolveLiveKalshiFile("nightshark-signer.exe")
    if (liveSignerPath = "")
        liveSignerPath := ResolveLiveKalshiFile("lib\nightshark-signer.exe")
    if (liveSignerPath = "" || !InStr(RunCMD(LiveCommandArg(liveSignerPath) " version", A_ScriptDir, "UTF-8", "", "", 3000), "NightShark Signer")) {
        Log("ERROR: NightShark signer is missing or failed its version check.")
        return false
    }

    intentDir := A_AppData "\NightShark\KalshiLive"
    FileCreateDir, %intentDir%
    if !InStr(FileExist(intentDir), "D") {
        Log("ERROR: Could not create live order journal directory " intentDir)
        return false
    }
    ; Keep the default account's journal path so unresolved orders still block startup.
    liveIntentPath := intentDir "\" liveApiKeyId "-sub0.pending"
    if FileExist(liveIntentPath) {
        FileRead, intent, %liveIntentPath%
        Log("ERROR: Prior LIVE intent remains | " Trim(intent, " `t`r`n") " | " liveIntentPath)
        Log("Reconcile the recorded order or transfer in Kalshi before removing that file and restarting.")
        return false
    }
    if (!IsNumericStr(LiveKalshiBalance())) {
        Log("ERROR: Could not authenticate and verify the Kalshi balance.")
        return false
    }

    page := LiveKalshiRead("/trade-api/v2/portfolio/positions?count_filter=position&limit=1000")
    if (!IsObject(page.market_positions) || !page.HasKey("cursor") || page.cursor != "") {
        Log("ERROR: Could not verify existing Kalshi exposure at startup.")
        return false
    }
    for _, row in page.market_positions {
        if (!IsObject(row) || row.ticker = "" || !IsNumericStr(row.position_fp)) {
            Log("ERROR: Kalshi returned incomplete position data at startup.")
            return false
        }
        for _, asset in assets {
            if (row.position_fp != 0 && InStr(row.ticker, assetSeriesMap[asset] "-") = 1) {
                Log("ERROR: Existing unsettled position " row.ticker " | " row.position_fp " contracts | reconcile it before starting this strategy.")
                return false
            }
        }
    }
    return true
}

ResolveLiveKalshiFile(path) {
    for _, candidate in [A_ScriptDir "\" path, A_WorkingDir "\" path, path] {
        attributes := FileExist(candidate)
        if (attributes != "" && !InStr(attributes, "D"))
            return candidate
    }
    return ""
}

ReadLiveCredential(path) {
    if (path = "")
        return ""
    FileRead, body, %path%
    if (ErrorLevel)
        return ""
    try {
        config := JSON.Load(body)
        return IsObject(config.code) ? "" : Trim(config.code, " `t`n`r")
    } catch {
        return ""
    }
}

WriteLiveIntent(details, append := false) {
    global liveIntentPath
    ; CREATE_NEW is atomic across agents sharing the same API key and Windows profile.
    disposition := append ? 3 : 1
    handle := DllCall("CreateFileW", "WStr", liveIntentPath, "UInt", 0x40000000, "UInt", 0
        , "Ptr", 0, "UInt", disposition, "UInt", 0x80000080, "Ptr", 0, "Ptr")
    if (handle = -1)
        return false
    if (append && !DllCall("SetFilePointerEx", "Ptr", handle, "Int64", 0, "Ptr", 0, "UInt", 2, "Int")) {
        DllCall("CloseHandle", "Ptr", handle)
        return false
    }
    details := A_NowUTC " | " details "`r`n"
    length := StrPut(details, "UTF-8") - 1
    VarSetCapacity(bytes, length + 1, 0)
    StrPut(details, &bytes, length + 1, "UTF-8")
    wrote := DllCall("WriteFile", "Ptr", handle, "Ptr", &bytes, "UInt", length, "UIntP", written, "Ptr", 0)
    flushed := DllCall("FlushFileBuffers", "Ptr", handle)
    DllCall("CloseHandle", "Ptr", handle)
    return wrote && written = length && flushed
}

LiveKalshiRead(path, authenticated := true, ByRef failure := "") {
    response := LiveKalshiRequest("GET", path, "", authenticated)
    failure := ""
    if (!IsObject(response))
        failure := "request failed or timed out"
    else if (response.notSent)
        failure := response.reason
    else if (response.status != 200)
        failure := "returned HTTP " response.status
    else if (!IsObject(response.data))
        failure := "returned invalid JSON"
    else
        return response.data
    return false
}

LiveKalshiRequest(method, path, payload := "", authenticated := true, sendBy := "") {
    global mode, kalshiApiBase, liveApiKeyId
    if (mode != "LIVE" && (authenticated || method != "GET"))
        return {notSent: true, reason: "PAPER mode only uses public Kalshi market data"}
    if (authenticated) {
        timestamp := A_NowUTC
        EnvSub, timestamp, 19700101000000, Seconds
        timestamp := Format("{:d}", timestamp * 1000)
        signPath := StrSplit(path, "?")[1]
        signature := SignLiveKalshiMessage(timestamp method signPath, signerFailure)
        if (signature = "")
            return {notSent: true, reason: "signer failed", detail: signerFailure}
    }
    try {
        http := ComObjCreate("WinHttp.WinHttpRequest.5.1")
        http.SetTimeouts(1500, 1500, 2000, 3500)
        http.Open(method, kalshiApiBase path, false)
        http.Option(6) := false   ; Disable redirects for signed and public requests.
        http.SetRequestHeader("Cache-Control", "no-cache, no-store")
        http.SetRequestHeader("Accept", "application/json")
        if (authenticated) {
            http.SetRequestHeader("KALSHI-ACCESS-KEY", liveApiKeyId)
            http.SetRequestHeader("KALSHI-ACCESS-TIMESTAMP", timestamp)
            http.SetRequestHeader("KALSHI-ACCESS-SIGNATURE", signature)
        }
        if (payload != "")
            http.SetRequestHeader("Content-Type", "application/json")
    } catch {
        return {notSent: true, reason: "could not set up the Kalshi request"}
    }
    if (sendBy != "" && DllCall("GetTickCount64", "Int64") >= sendBy)
        return {notSent: true, reason: "the quote or order deadline expired before send"}

    try {
        if (payload != "")
            http.Send(payload)
        else
            http.Send()
        status := http.Status
        body := http.ResponseText
    } catch {
        ; A network error during Send does not establish whether Kalshi processed it.
        return false
    }
    data := ""
    try data := JSON.Load(body)
    catch
        data := ""
    return {status: status, data: data}
}

SignLiveKalshiMessage(message, ByRef failure) {
    global livePrivateKeyPath, liveSignerPath
    static timeoutMs := 3000
    cmd := LiveCommandArg(liveSignerPath) " sign --key " LiveCommandArg(livePrivateKeyPath) " --message " LiveCommandArg(message)
    output := RunCMD(cmd, A_ScriptDir, "UTF-8", "", "", timeoutMs)
    exitCode := ErrorLevel
    signature := Trim(output, " `t`n`r")
    if (exitCode = 0 && RegExMatch(signature, "^[A-Za-z0-9+/]{40,}={0,2}$"))
        return signature
    if (exitCode = -3)
        failure := "timed out after " timeoutMs " ms"
    else if (exitCode = -1)
        failure := "could not launch the signer"
    else
        failure := (exitCode = 0) ? "invalid signature output" : "signer exit code " exitCode
    return ""
}

LiveCommandArg(value) {
    ; Escape embedded quotes and double backslashes before a quote or the closing delimiter.
    value := RegExReplace(value, "(\\*)""", "$1$1\""")
    value := RegExReplace(value, "(\\+)$", "$1$1")
    return """" value """"
}
