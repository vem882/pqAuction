local _, ns = ...
local Core = ns.Core
if not Core then return end
local L = ns.L
local driver = CreateFrame("Frame")
local tab, window, panel, scanButton, missingButton, status, scroll, resultContent, results
local progress, progressText
local modern, page, pending, sending
local seen, quantities = {}, {}
local run, processed, total, previousTotal
local scan
local MISSING_BATCH_SIZE = 100
local PRICE_RECHECK = 86400
local EMPTY_RECHECK = 6 * 3600
local MARKET_STATE_MAX_AGE = 7 * 86400
local MAX_LISTINGS_PER_ITEM = 10000

local function readableNumber(value)
    return not (_G.issecretvalue and _G.issecretvalue(value)) and type(value) == "number"
end

local function addPrice(prices, id, price, quantity)
    if not readableNumber(id) or not readableNumber(price) or id < 1 or id > 10000000
        or id % 1 ~= 0 or price < 1 or price > 1000000000000 then return end
    if not run.target and readableNumber(quantity) and quantity > 0 then
        quantities[id] = math.min(1000000, (quantities[id] or 0) + math.floor(quantity))
    end
    price = math.floor(price)
    if not prices[id] or price < prices[id] then prices[id] = price end
end

local function marketIdentity()
    local _, _, realm = Core.Telemetry.GetCharacterIdentity()
    local region = _G.GetCurrentRegionName and _G.GetCurrentRegionName()
    local faction = _G.UnitFactionGroup and _G.UnitFactionGroup("player")
    realm = (realm or ""):lower()
    region = (region or ""):lower()
    local mode = realm:match("rppvp$") or realm:match("rp%-pvp$") or realm:match("hardcore$")
        or realm:match("pvp$") or realm:match("pve$") or realm:match("normal$")
        or realm:match("roleplay$") or realm:match("rp$")
    if mode == "normal" then mode = "pve" end
    if mode == "roleplay" then mode = "rp" end
    if mode == "rp-pvp" then mode = "rppvp" end
    return region, mode, realm, faction or ""
end

local function missingList()
    local region, mode = marketIdentity()
    local markets = ns.AuctionMissingMarkets and ns.AuctionMissingMarkets[Core.Game.id]
    return (markets and (markets[region .. ":" .. (mode or "")] or markets[region]))
        or (ns.AuctionMissing and ns.AuctionMissing[Core.Game.id])
end

local function marketState()
    local region, _, realm, faction = marketIdentity()
    local key = table.concat({ Core.Game.id, region, realm, faction }, ":")
    local global = Core.addon.db.global
    if type(global.auctionMissingProgress) ~= "table" then global.auctionMissingProgress = {} end
    local state = global.auctionMissingProgress
    local now = time()
    for identity, entry in pairs(state) do
        if type(entry) ~= "table" or type(entry.updated) ~= "number" or entry.updated < now - MARKET_STATE_MAX_AGE then
            state[identity] = nil
        end
    end
    local current = state[key] or { retry = {} }
    current.updated = now
    state[key] = current
    for id, untilTime in pairs(current.retry) do
        if type(untilTime) ~= "number" or untilTime <= now then current.retry[id] = nil end
    end
    return current
end

-- Opt-in with a TSM-aware default: on until the player turns it off, but only
-- meaningful while TSM is installed.
local function useTsmForMissing()
    local settings = Core.Telemetry and Core.Telemetry.GetSettings
    local cfg = settings and settings()
    local value = cfg and cfg.useTsmForMissing
    if value == nil then
        local TSM = ns.TSM
        return type(TSM) == "table" and type(TSM.IsAvailable) == "function" and TSM.IsAvailable() or false
    end
    return value == true
end

local function freshTsmPrice(id)
    if not useTsmForMissing() then return nil end
    local TSM = ns.TSM
    if not (type(TSM) == "table" and type(TSM.IsAvailable) == "function" and TSM.IsAvailable()) then return nil end
    if type(TSM.PriceBundle) ~= "function" then return nil end
    local ok, bundle = pcall(TSM.PriceBundle, id)
    if not ok or type(bundle) ~= "table" then return nil end
    -- TSM only reports current values; a positive Min Buyout or Recent Value
    -- is enough to skip the auction-house lookup for this target.
    for _, key in ipairs({ "DBMinBuyout", "DBRecent" }) do
        local value = bundle[key]
        if type(value) == "number" and value > 0 and value < math.huge
            and not (_G.issecretvalue and _G.issecretvalue(value)) then
            return math.floor(value)
        end
    end
    return nil
end

local function missingBatch(list, current)
    local batch, positions = {}, {}
    local first = 1
    for index, id in ipairs(list) do
        if id == current.nextId then first = index; break end
    end
    for offset = 0, #list - 1 do
        local index = (first + offset - 1) % #list + 1
        local id = list[index]
        if not current.retry[id] then
            batch[#batch + 1] = id
            positions[id] = list[index % #list + 1]
            if #batch >= MISSING_BATCH_SIZE then break end
        end
    end
    return batch, positions
end

local function setProgress(value)
    value = math.max(0, math.min(100, tonumber(value) or 0))
    if progress then progress:SetValue(value) end
    if progressText then progressText:SetText(math.floor(value) .. "%") end
end

local function reset()
    page, pending = 0, nil
    seen, quantities = {}, {}
    run, processed, total = nil, 0, nil
    setProgress(0)
    if scanButton then
        scanButton:SetText(L["Scan and share"])
        scanButton:Enable()
        local missing = missingList()
        missingButton:SetText(L["Find missing prices"])
        missingButton:SetEnabled(type(missing) == "table" and #missing > 0)
        results:SetText("")
        scroll:SetVerticalScroll(0)
        status:SetText(L["Find listed buyout prices and share them by realm and faction through Sync."])
    end
end

local function continueScan(delay)
    local current = run
    C_Timer.After(delay, function() if run == current and current then scan() end end)
end

local function displayPrices(updates, ids)
    table.sort(ids)
    local lines = {}
    for i = 1, #ids do
        local id = ids[i]
        local name = (C_Item and C_Item.GetItemNameByID and C_Item.GetItemNameByID(id))
            or (Core.DB and Core.DB.GetItemName(id)) or (_G.GetItemInfo and _G.GetItemInfo(id)) or ("#" .. id)
        local money = _G.GetCoinTextureString and _G.GetCoinTextureString(updates[id])
            or string.format("%dg %02ds %02dc", math.floor(updates[id] / 10000),
                math.floor(updates[id] / 100) % 100, updates[id] % 100)
        lines[i] = name .. "   " .. money
    end
    results:SetText(table.concat(lines, "\n"))
    resultContent:SetHeight(math.max(1, results:GetStringHeight()))
    scroll:SetVerticalScroll(0)
end

local function finishTarget(price, skipped, fromTsm)
    local target = run.target
    pending, page, total = nil, 0, nil
    if price then
        -- A TSM quote is display-only: mark the target handled without an AH
        -- query and without putting a native_scan event into the share queue.
        if not fromTsm then
            ns.Telemetry.QueueNativeAuctionPrices({ [target.id] = price }, nil, nil, true)
        end
        run.found = run.found + 1
        displayPrices({ [target.id] = price }, { target.id })
    elseif skipped then
        run.skipped = run.skipped + 1
    end
    run.market.nextId = run.positions[target.id]
    if not skipped then
        run.market.retry[target.id] = time() + (price and PRICE_RECHECK or EMPTY_RECHECK)
    end
    run.checked = run.checked + 1
    status:SetText(string.format(L["Missing prices: %d/%d checked · %d found · %d without buyout · %d skipped"],
        run.checked, run.limit, run.found, run.checked - run.found - run.skipped, run.skipped))
    setProgress(math.floor(run.checked * 100 / run.limit))
    if run.checked >= run.limit then
        run = nil
        scanButton:Enable()
        missingButton:SetText(L["Find missing prices"])
    else
        run.index, run.target = run.index + 1, nil
        continueScan(0.5)
    end
end

-- Seller strings live only in the running scan. Queue just count and price statistics.
local function summarizeListings()
    local summaries = {}
    if not run.listings or run.incompleteListings then return summaries end
    for id, item in pairs(run.listings) do
        local prices = item.prices
        if prices then
            table.sort(prices)
            local n = #prices
            local middle = math.floor((n + 1) / 2)
            local median = math.floor((prices[middle] + prices[math.floor(n / 2) + 1]) / 2)
            summaries[id] = {
                lowest = prices[1], askn = n, askmed = median, askmax = prices[n],
                sellers = not item.missingOwner and not (item.shortOwners and item.fullOwners) and item.sellerCount or nil,
            }
        end
    end
    return summaries
end

local function recordListing(id, price, owner, hasFullOwner)
    local item = run.listings[id]
    if not item then
        item = { prices = {}, owners = {}, sellerCount = 0 }
        run.listings[id] = item
    end
    if not item.prices then return end
    if #item.prices == MAX_LISTINGS_PER_ITEM then
        item.prices, item.owners = nil, nil
        return
    end
    item.prices[#item.prices + 1] = price
    if (_G.issecretvalue and _G.issecretvalue(owner)) or type(owner) ~= "string" or owner == "" then
        item.missingOwner = true
        return
    end
    if hasFullOwner then item.fullOwners = true else item.shortOwners = true end
    local key = owner:lower()
    if not item.owners[key] then
        item.owners[key] = true
        item.sellerCount = item.sellerCount + 1
    end
end

local function finish(prices, last)
    pending = nil
    if run.target then
        local target = run.target
        local price = prices[target.id]
        if price then target.price = math.min(target.price or price, price) end
        if last then finishTarget(target.price) else continueScan(0.5) end
        return
    end
    local updates, ids = {}, {}
    for id, price in pairs(prices) do
        if not seen[id] or price < seen[id] then
            seen[id] = price
            updates[id] = price
            ids[#ids + 1] = id
        end
    end
    ns.Telemetry.QueueNativeAuctionPrices(updates, last and quantities or nil,
        last and summarizeListings() or nil)
    displayPrices(updates, ids)
    local queued = ns.Telemetry.NativeAuctionPriceCount()
    local percent = last and 100 or total and total > 0 and math.min(99, math.floor(processed / total * 100))
    setProgress(percent or 0)
    if percent and modern and not last then
        status:SetText(string.format(L["About %d%% · %d prices queued for Sync"], percent, queued))
    elseif percent then
        status:SetText(string.format(L["%d%% · %d prices queued for Sync"], percent, queued))
    else
        status:SetText(string.format(L["Batch %d · %d prices queued · Total unknown"], page, queued))
    end
    if last then
        if modern and processed > 0 then previousTotal = processed end
        local missing = missingList()
        if missing then
            local current = marketState()
            for _, id in ipairs(missing) do
                if seen[id] then current.retry[id] = time() + PRICE_RECHECK end
            end
        end
        run = nil
        scanButton:SetText(L["Scan again"])
        missingButton:SetEnabled(type(missing) == "table" and #missing > 0)
    else
        continueScan(0.5)
    end
end

local function readModern(rows)
    local prices = {}
    processed = processed + #(rows or {})
    total = previousTotal
    for _, row in ipairs(rows or {}) do
        addPrice(prices, row.itemKey and row.itemKey.itemID, row.minPrice, row.totalQuantity)
    end
    finish(prices, C_AuctionHouse.HasFullBrowseResults())
end

local function readLegacy()
    local count, reportedTotal = GetNumAuctionItems("list")
    local prices = {}
    for i = 1, count do
        local _, _, quantity, _, _, _, _, _, _, buyout, _, _, _, owner, ownerFull, _, id, complete =
            GetAuctionItemInfo("list", i)
        local readable = readableNumber(quantity) and readableNumber(buyout) and quantity > 0
        if run.listings and ((_G.issecretvalue and _G.issecretvalue(complete)) or complete ~= true
            or not readable or not readableNumber(id)) then
            run.incompleteListings = true
        end
        if readable then
            local price = math.ceil(buyout / quantity)
            addPrice(prices, id, price, quantity)
            if run.listings and not run.incompleteListings and price >= 1 and price <= 1000000000000
                and id >= 1 and id <= 10000000 and id % 1 == 0 then
                local hasFullOwner = not (_G.issecretvalue and _G.issecretvalue(ownerFull))
                    and type(ownerFull) == "string" and ownerFull ~= ""
                recordListing(id, price, hasFullOwner and ownerFull or owner, hasFullOwner)
            end
        end
    end
    page = page + 1
    processed = processed + count
    if readableNumber(reportedTotal) then total = reportedTotal end
    local pageSize = _G.NUM_AUCTION_ITEMS_PER_PAGE or 50
    local last = count < pageSize or (total and page * pageSize >= total)
    if last and (not total or processed ~= total) then run.incompleteListings = true end
    finish(prices, last)
end

scan = function()
    if pending or not run then return end
    -- Never drive a query while TSM owns the auction UI: its hooks own that
    -- browse page, and a PandaQuest request would fight with TSM's.
    local TSM = ns.TSM
    if type(TSM) == "table" and type(TSM.IsAuctionUIVisible) == "function" and TSM.IsAuctionUIVisible() then
        reset()
        status:SetText(L["TSM auction UI is open — close it or use TSM prices."])
        return
    end
    local auctionParent = _G.AuctionHouseFrame or _G.AuctionFrame
    if not auctionParent or not auctionParent:IsShown() then
        reset()
        status:SetText(L["Open the auction house to start a scan."])
        return
    end
    if not Core.IsTelemetryWanted() then
        reset()
        status:SetText(L["Enable the Telemetry module to share prices through Sync."])
        return
    end
    if ns.Telemetry.NativeAuctionPriceCount() >= ns.Telemetry.MAX_NATIVE_AUCTION_PRICES then
        reset()
        status:SetText(L["Reload or log out to save this scan before continuing."])
        return
    end
    local ready = modern and C_AuctionHouse.IsThrottledMessageSystemReady or CanSendAuctionQuery
    if ready and not ready() then
        continueScan(1)
        return
    end
    if run.ids then
        local target = run.target or { id = run.ids[run.index], started = GetTime() }
        run.target = target
        -- Missing-price mode: a fresh TSM quote settles this target without
        -- any AH query and without a queued native_scan event.
        local tsmPrice = freshTsmPrice(target.id)
        if tsmPrice then
            finishTarget(tsmPrice, nil, true)
            return
        end
        if not target.name then
            target.name = (C_Item and C_Item.GetItemNameByID and C_Item.GetItemNameByID(target.id))
                or (_G.GetItemInfo and _G.GetItemInfo(target.id))
                or (GetLocale() == "enUS" and Core.DB and Core.DB.GetItemName(target.id))
            if _G.issecretvalue and _G.issecretvalue(target.name) then target.name = nil end
            if type(target.name) ~= "string" or target.name == "" then
                target.name = nil
                if GetTime() - target.started >= 3 then finishTarget(nil, true); return end
                if not target.requested and C_Item and C_Item.RequestLoadItemDataByID then
                    target.requested = true
                    C_Item.RequestLoadItemDataByID(target.id)
                end
                continueScan(0.25)
                return
            end
        end
    end
    local target = run.target
    local search = target and target.name or ""
    local request = {}
    pending, sending = request, true
    local ok
    if modern then
        if page == 0 then
            ok = pcall(C_AuctionHouse.SendBrowseQuery, { searchString = search, sorts = {}, filters = {}, itemClassFilters = {} })
        else
            ok = pcall(C_AuctionHouse.RequestMoreBrowseResults)
        end
    else
        ok = pcall(QueryAuctionItems, search, nil, nil, page, false, nil, false, target ~= nil, nil)
    end
    sending = false
    if not ok then
        if target then finishTarget(nil, true); return end
        reset()
        status:SetText(L["The auction request failed. Try scanning again."])
        return
    end
    C_Timer.After(20, function()
        if pending == request then
            reset()
            status:SetText(L["The auction request timed out. Try scanning again."])
        end
    end)
end

local function otherSearch()
    if not sending and run and window and window:IsVisible() then
        reset()
        status:SetText(L["Another auction search started. Scan again to begin a new list."])
    end
end

local function saveWindowPosition()
    local store = _G.PandaQuestAuctionMarket
    if store == nil then
        store = { version = 1, prices = {}, alerts = {}, wishlist = {} }
        _G.PandaQuestAuctionMarket = store
    elseif type(store) ~= "table" then return end
    local point, _, relPoint, x, y = window:GetPoint(1)
    store.scannerPosition = {
        point = point or "CENTER", relPoint = relPoint or "CENTER",
        x = tonumber(x) or 0, y = tonumber(y) or 0,
    }
end

local function tooltip(frame, text)
    frame:SetScript("OnEnter", function(self)
        if not GameTooltip then return end
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip:SetText(text, nil, nil, nil, nil, true)
        GameTooltip:Show()
    end)
    frame:SetScript("OnLeave", function() if GameTooltip then GameTooltip:Hide() end end)
end

local function ensureWindow()
    if window then return window end
    local store = _G.PandaQuestAuctionMarket
    local pos = type(store) == "table" and type(store.scannerPosition) == "table" and store.scannerPosition or nil
    local point = pos and (pos.point == "TOPLEFT" or pos.point == "CENTER") and pos.point or "CENTER"
    local relPoint = pos and (pos.relPoint == "TOPLEFT" or pos.relPoint == "CENTER") and pos.relPoint or "CENTER"
    local x = pos and tonumber(pos.x) or 0
    local y = pos and tonumber(pos.y) or 0

    window = CreateFrame("Frame", "PandaQuestAuctionWindow", UIParent, "BackdropTemplate")
    window:SetSize(720, 520)
    window:SetPoint(point, UIParent, relPoint, x, y)
    window:SetFrameStrata("DIALOG")
    window:SetFrameLevel(1000)
    window:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8X8", edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border", edgeSize = 16,
        insets = { left = 5, right = 5, top = 5, bottom = 5 } })
    window:SetBackdropColor(0.045, 0.04, 0.045, 0.97)
    window:SetBackdropBorderColor(0.36, 0.28, 0.10, 1)
    window:SetMovable(true)
    window:EnableMouse(true)
    if _G.UISpecialFrames then _G.UISpecialFrames[#_G.UISpecialFrames + 1] = window:GetName() end

    -- Only the title bar drags, so the controls underneath never move with it.
    local bar = CreateFrame("Frame", nil, window, "BackdropTemplate")
    bar:SetPoint("TOPLEFT", 6, -6)
    bar:SetPoint("TOPRIGHT", -6, -6)
    bar:SetHeight(36)
    bar:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8X8", edgeFile = "Interface\\Buttons\\WHITE8X8", edgeSize = 1 })
    bar:SetBackdropColor(0.11, 0.09, 0.06, 1)
    bar:SetBackdropBorderColor(0.32, 0.25, 0.10, 1)
    bar:RegisterForDrag("LeftButton")
    bar:SetScript("OnDragStart", function() window:StartMoving() end)
    bar:SetScript("OnDragStop", function() window:StopMovingOrSizing(); saveWindowPosition() end)

    local icon = bar:CreateTexture(nil, "ARTWORK")
    icon:SetSize(24, 24)
    icon:SetPoint("LEFT", 9, 0)
    icon:SetTexture("Interface\\Icons\\INV_Misc_Coin_01")

    local title = bar:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
    title:SetPoint("LEFT", icon, "RIGHT", 8, 0)
    title:SetText(L["PandaQuest auction prices"])
    title:SetTextColor(1, 0.84, 0.35)

    local subtitle = bar:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    subtitle:SetPoint("LEFT", title, "RIGHT", 12, 0)
    subtitle:SetText(L["Shared market observations"])
    subtitle:SetTextColor(0.72, 0.68, 0.58)

    local close = CreateFrame("Button", nil, bar, "UIPanelCloseButton")
    close:SetPoint("RIGHT", -3, 0)
    close:SetScript("OnClick", function() window:Hide() end)

    panel = CreateFrame("Frame", nil, window, "BackdropTemplate")
    panel:SetPoint("TOPLEFT", 10, -48)
    panel:SetPoint("BOTTOMRIGHT", -10, 10)
    panel:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8X8" })
    panel:SetBackdropColor(0.055, 0.05, 0.055, 1)

    status = panel:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    status:SetPoint("TOPLEFT", 14, -14)
    status:SetPoint("RIGHT", -14, 0)
    status:SetJustifyH("LEFT")
    status:SetWordWrap(true)
    status:SetTextColor(0.95, 0.88, 0.70)

    scanButton = CreateFrame("Button", "PandaQuestAuctionScanButton", panel, "UIPanelButtonTemplate")
    scanButton:SetSize(180, 28)
    scanButton:SetPoint("TOPLEFT", 14, -52)
    scanButton:SetScript("OnClick", function()
        if run then reset(); return end
        reset()
        run = { listings = not modern and {} or nil }
        missingButton:Disable()
        scanButton:SetText(L["Stop scan"])
        status:SetText(L["Waiting for auction results…"])
        scan()
    end)
    tooltip(scanButton, L["Scan all visible auction pages and queue the lowest buyout prices."])

    missingButton = CreateFrame("Button", "PandaQuestAuctionMissingButton", panel, "UIPanelButtonTemplate")
    missingButton:SetSize(210, 28)
    missingButton:SetPoint("LEFT", scanButton, "RIGHT", 10, 0)
    missingButton:SetText(L["Find missing prices"])
    missingButton:SetScript("OnClick", function()
        if run then reset(); return end
        reset()
        local list = missingList()
        if type(list) ~= "table" or #list == 0 then return end
        local current = marketState()
        local batch, positions = missingBatch(list, current)
        if #batch == 0 then
            status:SetText(L["All missing-price targets were checked recently. Try again later."])
            return
        end
        run = { ids = batch, index = 1, found = 0, skipped = 0, checked = 0,
            limit = #batch, market = current, positions = positions }
        scanButton:Disable()
        missingButton:SetText(L["Stop scan"])
        status:SetText(L["Waiting for auction results…"])
        scan()
    end)
    tooltip(missingButton, L["Look up items with no recent shared price observation."])

    local hint = panel:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    hint:SetPoint("TOPLEFT", scanButton, "BOTTOMLEFT", 0, -10)
    hint:SetPoint("RIGHT", -14, 0)
    hint:SetJustifyH("LEFT")
    hint:SetTextColor(0.62, 0.60, 0.56)
    hint:SetText(L["The auction house stays usable while this window is open. Prices are queued for Sync."])

    local progressFrame = CreateFrame("Frame", nil, panel, "BackdropTemplate")
    progressFrame:SetSize(230, 18)
    progressFrame:SetPoint("TOPLEFT", hint, "BOTTOMLEFT", 0, -12)
    progressFrame:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8X8", edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border", edgeSize = 8,
        insets = { left = 2, right = 2, top = 2, bottom = 2 } })
    progressFrame:SetBackdropColor(0.02, 0.02, 0.025, 1)
    progressFrame:SetBackdropBorderColor(0.35, 0.28, 0.12, 1)

    progress = CreateFrame("StatusBar", nil, progressFrame)
    progress:SetPoint("TOPLEFT", 3, -3)
    progress:SetPoint("BOTTOMRIGHT", -3, 3)
    progress:SetStatusBarTexture("Interface\\TargetingFrame\\UI-StatusBar")
    progress:SetStatusBarColor(0.86, 0.66, 0.23)
    progress:SetMinMaxValues(0, 100)
    progressText = progress:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    progressText:SetPoint("CENTER")
    progressText:SetText("0%")

    local resultsLabel = panel:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    resultsLabel:SetPoint("TOPLEFT", progressFrame, "BOTTOMLEFT", 0, -14)
    resultsLabel:SetText(L["Latest observations"])
    resultsLabel:SetTextColor(0.86, 0.72, 0.36)

    local resultsBox = CreateFrame("Frame", nil, panel, "BackdropTemplate")
    resultsBox:SetPoint("TOPLEFT", resultsLabel, "BOTTOMLEFT", -5, -8)
    resultsBox:SetPoint("BOTTOMRIGHT", panel, "BOTTOMRIGHT", -30, 14)
    resultsBox:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8X8", edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border", edgeSize = 10,
        insets = { left = 3, right = 3, top = 3, bottom = 3 } })
    resultsBox:SetBackdropColor(0.025, 0.025, 0.035, 1)
    resultsBox:SetBackdropBorderColor(0.28, 0.23, 0.11, 1)

    scroll = CreateFrame("ScrollFrame", nil, resultsBox, "UIPanelScrollFrameTemplate")
    scroll:SetPoint("TOPLEFT", 4, -4)
    scroll:SetPoint("BOTTOMRIGHT", -4, 4)
    resultContent = CreateFrame("Frame", nil, scroll)
    resultContent:SetSize(1, 1)
    scroll:SetScrollChild(resultContent)
    scroll:SetScript("OnSizeChanged", function(self, width)
        resultContent:SetWidth(math.max(1, width))
    end)
    results = resultContent:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    results:SetPoint("TOPLEFT")
    results:SetPoint("RIGHT")
    results:SetJustifyH("LEFT")

    window:SetScript("OnShow", function() window:Raise() end)
    window:SetScript("OnHide", function() reset() end)

    reset()
    return window
end

local function openWindow()
    -- The dashboard can open this window before the auction house has ever been
    -- shown, so detect the client's auction API here too.
    if modern == nil then
        local ah = _G.C_AuctionHouse
        modern = _G.AuctionHouseFrame and ah and ah.SendBrowseQuery and ah.GetBrowseResults
            and ah.RequestMoreBrowseResults and ah.HasFullBrowseResults or false
    end
    ensureWindow()
    window:Show()
    window:Raise()
end

local function toggleWindow()
    if window and window:IsShown() then window:Hide() else openWindow() end
end

-- The PandaQuest dashboard's Auction tab can open the same scanner.
ns.OpenAuctionScanner = openWindow

local function createTab(parent)
    -- The PQ tab is only an opener: its content lives in a separate, centred
    -- window, leaving the auction house's pages, search and filters untouched.
    local template = parent == _G.AuctionHouseFrame and "AuctionHouseFrameTabTemplate" or "CharacterFrameTabButtonTemplate"
    tab = CreateFrame("Button", "PandaQuestAuctionTab", parent, template)
    local previous = parent.AuctionsTab or parent.SellTab or parent.BuyTab
    if previous then
        tab:SetPoint("LEFT", previous, "RIGHT", -15, 0)
    else
        tab:SetPoint("BOTTOMLEFT", parent, "BOTTOMLEFT", 20, -28)
    end
    tab:SetText("PQ")
    tab:SetScript("OnClick", toggleWindow)
end

local function setup()
    if tab then return end
    local parent = _G.AuctionHouseFrame or _G.AuctionFrame
    if not parent or not parent:IsShown() then return end
    local ah = _G.C_AuctionHouse
    modern = parent == _G.AuctionHouseFrame and ah and ah.SendBrowseQuery and ah.GetBrowseResults
        and ah.RequestMoreBrowseResults and ah.HasFullBrowseResults
    if not modern and not (QueryAuctionItems and GetNumAuctionItems and GetAuctionItemInfo) then return end
    createTab(parent)
    if modern then
        driver:RegisterEvent("AUCTION_HOUSE_BROWSE_RESULTS_UPDATED")
        driver:RegisterEvent("AUCTION_HOUSE_BROWSE_RESULTS_ADDED")
        hooksecurefunc(ah, "SendBrowseQuery", otherSearch)
        hooksecurefunc(ah, "RequestMoreBrowseResults", otherSearch)
    else
        driver:RegisterEvent("AUCTION_ITEM_LIST_UPDATE")
        hooksecurefunc(_G, "QueryAuctionItems", otherSearch)
    end
end

driver:RegisterEvent("AUCTION_HOUSE_SHOW")
driver:SetScript("OnEvent", function(_, event, rows)
    if event == "AUCTION_HOUSE_SHOW" then
        if not tab then C_Timer.After(0, setup) end
    elseif pending and window and window:IsVisible() then
        if event == "AUCTION_HOUSE_BROWSE_RESULTS_UPDATED" and page == 0 then
            page = 1
            readModern(C_AuctionHouse.GetBrowseResults())
        elseif event == "AUCTION_HOUSE_BROWSE_RESULTS_ADDED" then
            page = page + 1
            readModern(rows)
        elseif event == "AUCTION_ITEM_LIST_UPDATE" then
            readLegacy()
        end
    end
end)
