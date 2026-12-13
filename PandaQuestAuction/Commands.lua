-- Local price quotes from an installed Auctionator or TradeSkillMaster.
local _, ns = ...
local Core = ns.Core
if not Core then return end
local Log, L = Core.Log, ns.L

function ns.Price(arg)
    local shareItem = arg:match("^(.-)%s+%-%-share$")
    local share = shareItem ~= nil
    arg = shareItem or arg
    local shared = false
    if arg == "" then
        Log.Print("Usage: /pq price <item name, ID, or link> [--share]")
        return
    end
    local itemID = tonumber(arg:match("^%d+$") or arg:match("|Hitem:(%d+)[:|]"))
    local db = Core.DB
    if not itemID then
        local query = arg:lower()
        for id in db.IterateItemIDs() do
            local name = db.GetItemName(id)
            if name and name:lower() == query then
                if itemID then
                    Log.Print("Several items are named %s. Shift-click the item into chat to use its link.", arg)
                    return
                end
                itemID = id
            end
        end
        if not itemID then
            local lookup = C_Item and C_Item.GetItemInfoInstant or _G.GetItemInfoInstant
            itemID = lookup and lookup(arg)
        end
        if not itemID then
            Log.Print("Item not found: %s. Shift-click the item into chat to use its link.", arg)
            return
        end
    end
    if not itemID or itemID < 1 or itemID > 2147483647 then
        Log.Print("Usage: /pq price <item name, ID, or link> [--share]")
        return
    end
    Log.Print("%s (item ID: %d)", db.GetItemName(itemID) or "Item", itemID)
    local Auctionator = _G.Auctionator
    local api = Auctionator and Auctionator.API and Auctionator.API.v1
    local function recordShare(kind, copper)
        if not (share and copper >= 1 and copper <= 1000000000000 and itemID <= 10000000) then return end
        local telemetry = Core.Telemetry
        if telemetry and telemetry.Record and telemetry.Record("AP", { item = itemID, money = copper, kind = kind }) then
            shared = true
        end
    end
    local function quote(label, source, lookup, ...)
        if type(lookup) ~= "function" then return false end
        local ok, copper = pcall(lookup, ...)
        if not ok or (issecretvalue and issecretvalue(copper)) then return false end
        if type(copper) ~= "number" or not (copper > 0 and copper < math.huge) then return false end
        copper = math.floor(copper)
        Log.Print("%s: %s", label, Core.FormatMoneyCoins(copper))
        recordShare(source, copper)
        return true
    end
    local scan = quote("Auctionator scan", "auctionator", api and api.GetAuctionPriceByItemID, "PandaQuest", itemID)

    -- TSM values come only through the optional bridge, never through TSM's own API.
    local TSM = ns.TSM
    local tsmAvailable = type(TSM) == "table" and type(TSM.IsAvailable) == "function" and TSM.IsAvailable() or false
    local itemString = tsmAvailable and type(TSM.ItemString) == "function" and TSM.ItemString(itemID) or nil
    local function tsmValue(source)
        if not itemString or type(TSM.Price) ~= "function" then return nil end
        local ok, copper = pcall(TSM.Price, itemID, source)
        if not ok or (issecretvalue and issecretvalue(copper)) then return nil end
        if type(copper) ~= "number" or not (copper > 0 and copper < math.huge) then return nil end
        return math.floor(copper)
    end
    local function tsmQuote(label, source, shareKind)
        local copper = tsmValue(source)
        if not copper then return false end
        Log.Print("%s: %s", label, Core.FormatMoneyCoins(copper))
        -- Only recent and market have a sharing kind; the other two are display-only.
        if shareKind then recordShare(shareKind, copper) end
        return true
    end
    local minBuyout = tsmQuote(L["Min Buyout"], "DBMinBuyout", nil)
    local recent = tsmQuote(L["Recent Value"], "DBRecent", "tsm_recent")
    local market = tsmQuote(L["Market Value"], "DBMarket", "tsm_market")
    local historical = tsmQuote(L["Historical Price"], "DBHistorical", nil)
    if not tsmAvailable then
        Log.Print(L["TradeSkillMaster prices are unavailable. Install and enable TSM, then reload to see its four price sources."])
    end
    if shared then
        Log.Print("Price queued for public sharing by realm. Log out or reload, then run Sync.")
    elseif share and (scan or minBuyout or recent or market or historical) then
        Log.Print("Price could not be queued. Check that PandaQuest data sharing is enabled.")
    end
    if not scan and not minBuyout and not recent and not market and not historical then
        Log.Print("No Auctionator or TradeSkillMaster price available for item %d.", itemID)
    end
end
