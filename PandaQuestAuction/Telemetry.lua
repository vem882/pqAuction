-- Auction price recording in the same upload store as the core addon.
local _, ns = ...
local Core = ns.Core
if not Core then return end

local settings = Core.Telemetry.GetSettings
local Log, L = Core.Log, ns.L
local floor, format = math.floor, string.format
local M = {}
ns.Telemetry = M

-- A small local read model for PandaQuest's market page.  It deliberately
-- stores observations, not seller names or raw listings.
local MAX_MARKET_PRICES = 12000
local HISTORY_WINDOW = 24 * 86400
local MAX_HISTORY_POINTS = 144
local function unixNow()
    return (time and time()) or 0
end
local function rememberPrices(prices, source)
    local store = _G.PandaQuestAuctionMarket
    if type(store) ~= "table" or store.version ~= 1 or type(store.prices) ~= "table" then
        store = { version = 1, prices = {}, alerts = {}, wishlist = {} }
        _G.PandaQuestAuctionMarket = store
    end
    local now, count = unixNow(), 0
    for id, row in pairs(store.prices) do
        if type(row) ~= "table" or type(row.at) ~= "number" or now - row.at > 30 * 86400 then
            store.prices[id] = nil
        else
            count = count + 1
        end
    end
    for id, copper in pairs(prices or {}) do
        if type(id) == "number" and type(copper) == "number" and copper > 0 then
            local old, price = store.prices[id], math.floor(copper)
            -- Reading the same Blizzard browse page can happen several times
            -- while the dashboard redraws.  Keep a useful observation history,
            -- not duplicate redraw noise.
            local history = old and old.history or {}
            while #history > 0 and (type(history[1]) ~= "table" or now - (history[1].at or 0) > HISTORY_WINDOW) do
                table.remove(history, 1)
            end
            local last = history[#history]
            if not last or last.money ~= price or now - last.at >= 300 then
                history[#history + 1] = { at = now, money = price }
            end
            while #history > MAX_HISTORY_POINTS do table.remove(history, 1) end
            store.prices[id] = { money = price, previous = old and old.money or nil,
                at = now, source = source, history = history }
            count = count + (old and 0 or 1)
        end
    end
    -- Keep the newest observations if an unusually large scan filled the cache.
    while count > MAX_MARKET_PRICES do
        local oldestId, oldest = nil, now
        for id, row in pairs(store.prices) do
            if row.at < oldest then oldestId, oldest = id, row.at end
        end
        if not oldestId then break end
        store.prices[oldestId], count = nil, count - 1
    end
end

function M.GetMarketPrices()
    local store = _G.PandaQuestAuctionMarket
    return type(store) == "table" and type(store.prices) == "table" and store.prices or {}
end

function M.GetPriceHistory(itemId)
    local row = M.GetMarketPrices()[itemId]
    return row and type(row.history) == "table" and row.history or {}
end

-- Keep recommendations deliberately conservative.  They are based only on
-- observations the player actually collected during the past day; they are
-- not a substitute for a realm-wide price source or a promise of profit.
function M.GetMarketInsight(itemId, now)
    now = now or unixNow()
    local row = M.GetMarketPrices()[itemId]
    if type(row) ~= "table" or type(row.money) ~= "number" or type(row.at) ~= "number" then return nil end

    local values = {}
    for _, point in ipairs(type(row.history) == "table" and row.history or {}) do
        if type(point) == "table" and type(point.money) == "number" and type(point.at) == "number"
            and now - point.at <= HISTORY_WINDOW then
            values[#values + 1] = point.money
        end
    end
    -- A current price can exist before a history entry was retained by an
    -- older SavedVariables version.  Use it once, rather than reporting an
    -- empty market to the player.
    if #values == 0 then values[1] = row.money end
    table.sort(values)
    local count, low, high = #values, values[1], values[#values]
    local middle = floor((count + 1) / 2)
    local median = count % 2 == 0 and floor((values[middle] + values[middle + 1]) / 2) or values[middle]
    local age = math.max(0, now - row.at)
    local freshness = age <= 15 * 60 and "fresh" or (age <= 60 * 60 and "aging" or "stale")
    local signal = "insufficient"
    local rawChange = median > 0 and (row.money - median) * 100 / median or 0
    local change = rawChange >= 0 and floor(rawChange + 0.5) or -floor(-rawChange + 0.5)
    if count >= 3 then
        if change <= -15 then signal = "buy"
        elseif change >= 15 then signal = "sell"
        else signal = "fair" end
    end
    return {
        age = age, freshness = freshness, samples = count, low = low, high = high,
        median = median, change = change, signal = signal, source = row.source,
    }
end

local function alertStore()
    local store = _G.PandaQuestAuctionMarket
    if type(store) ~= "table" or store.version ~= 1 or type(store.prices) ~= "table" then
        store = { version = 1, prices = {}, alerts = {}, wishlist = {} }
        _G.PandaQuestAuctionMarket = store
    end
    if type(store.alerts) ~= "table" then store.alerts = {} end
    if type(store.wishlist) ~= "table" then store.wishlist = {} end
    return store
end

function M.GetPriceAlert(itemId)
    return alertStore().alerts[itemId]
end

function M.ClearPriceAlert(itemId)
    alertStore().alerts[itemId] = nil
end

function M.IsWishlisted(itemId)
    return alertStore().wishlist[itemId] == true
end

function M.ToggleWishlist(itemId)
    local store = alertStore()
    store.wishlist[itemId] = not store.wishlist[itemId] or nil
    return store.wishlist[itemId] == true
end

function M.SetPriceAlert(itemId, threshold, direction)
    if type(itemId) ~= "number" or type(threshold) ~= "number"
        or (direction ~= "below" and direction ~= "above") then return false end
    alertStore().alerts[itemId] = { threshold = math.floor(threshold), direction = direction, fired = false }
    return true
end

local function checkAlerts(prices)
    for id, price in pairs(prices or {}) do
        local alert = alertStore().alerts[id]
        local matched = alert and ((alert.direction == "below" and price <= alert.threshold)
            or (alert.direction == "above" and price >= alert.threshold))
        if matched and not alert.fired then
            alert.fired = true
            if RaidNotice_AddMessage and RaidWarningFrame then
                RaidNotice_AddMessage(RaidWarningFrame, "PQ alert: " .. (Core.DB.GetItemName(id) or ("Item #" .. id)),
                    ChatTypeInfo["RAID_WARNING"])
            end
            if PlaySound and SOUNDKIT and SOUNDKIT.RAID_WARNING then PlaySound(SOUNDKIT.RAID_WARNING) end
        elseif alert and not matched then
            alert.fired = false
        end
    end
end

-- Atlas and other scanners use Blizzard's browse cache too.  Read the public
-- result rows when the market page opens, without depending on their internals.
function M.CaptureVisibleAuctionPrices()
    if not (C_AuctionHouse and C_AuctionHouse.GetBrowseResults) then return end
    local prices = {}
    for _, row in ipairs(C_AuctionHouse.GetBrowseResults() or {}) do
        local id = row.itemKey and row.itemKey.itemID
        local price = row.minPrice
        if type(id) == "number" and type(price) == "number" and price > 0 then
            prices[id] = not prices[id] and price or math.min(prices[id], price)
        end
    end
    if next(prices) then
        rememberPrices(prices, "auction house")
        checkAlerts(prices)
    end
end

-- Keep the newest full scan separate from quest recording and its rolling event buffer.
local pendingAuctionScan
local nativeAuctionScan
local MAX_SCAN_PRICES = 10000
M.MAX_NATIVE_AUCTION_PRICES = 50000

-- The PQ auction tab asks for explicit consent on each requested page.
function M.QueueNativeAuctionPrices(prices, quantities, listings, targeted)
    if not Core.IsTelemetryWanted() then return 0 end
    local scan = nativeAuctionScan or { at = unixNow(), events = {}, byItem = {} }
    local added = 0
    for id, copper in pairs(prices) do
        local event = scan.byItem[id]
        if event then
            event.money = math.min(event.money, copper)
            event.count = nil
            event.askn, event.askmed, event.askmax, event.sellers = nil, nil, nil, nil
        elseif #scan.events < M.MAX_NATIVE_AUCTION_PRICES then
            event = { e = "AP", t = 0, item = id, money = copper, kind = "native_scan" }
            scan.events[#scan.events + 1] = event
            scan.byItem[id] = event
            added = added + 1
        end
        -- One price event per item can combine targeted and full scans in the same session.
        if targeted and scan.byItem[id] then scan.byItem[id].targeted = true end
    end
    for id, quantity in pairs(quantities or {}) do
        local event = scan.byItem[id]
        if event then event.count = quantity end
    end
    for id, distribution in pairs(listings or {}) do
        local event = scan.byItem[id]
        if event then
            event.money = distribution.lowest
            event.askn, event.askmed, event.askmax = distribution.askn, distribution.askmed, distribution.askmax
            event.sellers = distribution.sellers
            event.t = math.min(30 * 86400, math.max(0, unixNow() - scan.at))
        end
    end
    if #scan.events > 0 then nativeAuctionScan = scan end
    rememberPrices(prices, "scan")
    checkAlerts(prices)
    return added
end

function M.NativeAuctionPriceCount()
    return nativeAuctionScan and #nativeAuctionScan.events or 0
end

local auctionatorHooked
local scanPrices
local function hookAuctionator()
    local addon = _G.Auctionator
    local database = addon and addon.Database
    local bus = addon and addon.EventBus
    if auctionatorHooked or not (database and database.ProcessScan and bus and bus.Register
        and _G.hooksecurefunc) then return end
    local completed = {}
    local fullScan = addon.FullScan and addon.FullScan.Events
    if fullScan and fullScan.ScanComplete then
        completed[#completed + 1] = fullScan.ScanComplete
    end
    -- Auctionator's Full Scan button can run the summary scanner on the modern auction house.
    -- PricesProcessed also fires for ordinary searches, so only listen for ScanComplete.
    local summaryScan = addon.IncrementalScan and addon.IncrementalScan.Events
    if summaryScan and summaryScan.ScanComplete then
        completed[#completed + 1] = summaryScan.ScanComplete
    end
    if #completed == 0 then return end
    auctionatorHooked = true
    _G.hooksecurefunc(database, "ProcessScan", function(_, items)
        scanPrices = nil
        if not Core.IsTelemetryWanted() or not settings().shareAuctionScans
            or type(items) ~= "table" then return end
        local prices = {}
        for key, listings in pairs(items) do
            local id = tonumber(key)
            if id and id >= 1 and id <= 10000000 and id % 1 == 0 and type(listings) == "table" then
                local cheapest
                for _, listing in ipairs(listings) do
                    local copper = type(listing) == "table" and listing.price
                    if type(copper) == "number" and not (_G.issecretvalue and _G.issecretvalue(copper))
                        and copper >= 1 and copper <= 1000000000000 and (not cheapest or copper < cheapest) then
                        cheapest = copper
                    end
                end
                if cheapest then prices[id] = floor(cheapest) end
            end
        end
        scanPrices = prices
    end)
    bus:Register({ ReceiveEvent = function()
        local prices = scanPrices
        scanPrices = nil
        if not prices or not Core.IsTelemetryWanted() or not settings().shareAuctionScans then return end
        local ids = {}
        for id in pairs(prices) do ids[#ids + 1] = id end
        table.sort(ids)
        local count = math.min(MAX_SCAN_PRICES, #ids)
        if count == 0 then return end
        local events = {}
        for index = 1, count do
            local id = ids[index]
            events[index] = { e = "AP", t = 0, item = id, money = prices[id], kind = "auctionator" }
        end
        pendingAuctionScan = { at = unixNow(), events = events }
        rememberPrices(prices, "auctionator")
        checkAlerts(prices)
        Log.Print("Queued %d of %d Auctionator prices. Log out or reload to send them with Sync.", count, #ids)
    end }, completed)
end

function ns.SavePendingScans()
    if settings().shareAuctionScans and pendingAuctionScan then
        Core.Telemetry.StoreSupplementalSession(pendingAuctionScan.at, pendingAuctionScan.events, "-auction")
    end
    if nativeAuctionScan then
        local all = nativeAuctionScan.events
        for first = 1, #all, MAX_SCAN_PRICES do
            local events = {}
            for i = first, math.min(#all, first + MAX_SCAN_PRICES - 1) do
                events[#events + 1] = all[i]
            end
            Core.Telemetry.StoreSupplementalSession(nativeAuctionScan.at, events, "-pq-auction-" .. first)
        end
    end
    pendingAuctionScan, nativeAuctionScan = nil, nil
end

function ns.ClearAuctionatorScan()
    scanPrices = nil
    pendingAuctionScan = nil
end

function ns.DiscardPendingScans()
    ns.ClearAuctionatorScan()
    nativeAuctionScan = nil
end

local function syncAge()
    local store = _G.PandaQuestSync
    local ack = store and tonumber(store.ackUploadedThrough)
    if not ack or ack <= 0 then return L["never"] end
    local seconds = math.max(0, unixNow() - ack)
    if seconds < 60 then return L["just now"] end
    if seconds < 3600 then return format(L["%d min ago"], floor(seconds / 60)) end
    if seconds < 86400 then return format(L["%d h ago"], floor(seconds / 3600)) end
    return format(L["%d d ago"], floor(seconds / 86400))
end

function ns.AppendSyncStatus(lines)
    if pendingAuctionScan then
        lines[#lines + 1] = format(L["Auctionator prices queued until logout or reload: %d"], #pendingAuctionScan.events)
    end

    if nativeAuctionScan then
        lines[#lines + 1] = format(L["PQ auction prices queued until logout or reload: %d"], #nativeAuctionScan.events)
    end

    -- Display-only status: the TSM price reads never record a telemetry event.
    local TSM = ns.TSM
    if type(TSM) == "table" then
        local available = type(TSM.IsAvailable) == "function" and TSM.IsAvailable() or false
        lines[#lines + 1] = format(L["TSM prices: %s (app synced %s)"],
            available and L["available"] or L["unavailable"], syncAge())
    end
end

local events = CreateFrame("Frame")
events:RegisterEvent("ADDON_LOADED")
events:RegisterEvent("AUCTION_HOUSE_SHOW")
events:SetScript("OnEvent", function(_, event, name)
    if event == "AUCTION_HOUSE_SHOW" or name == "Auctionator" then hookAuctionator() end
end)
hookAuctionator()
