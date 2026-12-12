-- Local account-scoped capture. This data is separate from public price observations.
local _, ns = ...
local Core = ns.Core
if not Core then return end
local driver = CreateFrame("Frame")
local auctionOpen, mailboxOpen, mailboxReadPending
local MAX_LISTINGS, MAX_SALES = 500, 500

local function plain(value, expected)
    return not (issecretvalue and issecretvalue(value)) and type(value) == expected
end

local function integer(value, minimum, maximum)
    if plain(value, "number") and value >= minimum and value <= maximum and value % 1 == 0 then
        return value
    end
end

local function game()
    return Core.Game and Core.Game.id
end

local function settings()
    return Core.Telemetry.GetSettings()
end

-- Early login can report no realm, and the core's identity then ends in "-Unknown". When the realm
-- resolves later, fold those receipts into the real character instead of keeping two ledgers.
local UNKNOWN_SUFFIX = "-Unknown"

local function copyById(into, from)
    if type(into) ~= "table" or type(from) ~= "table" then return end
    local seen = {}
    for i = 1, #into do
        local row = into[i]
        if row and row.id then seen[row.id] = true end
    end
    for i = 1, #from do
        local row = from[i]
        if row and row.id and not seen[row.id] then
            into[#into + 1] = row
            seen[row.id] = true
        end
    end
end

local function mergeCharacter(into, from)
    into.sales = type(into.sales) == "table" and into.sales or {}
    copyById(into.sales, from.sales)
    table.sort(into.sales, function(a, b) return (a.observedAt or 0) < (b.observedAt or 0) end)
    while #into.sales > MAX_SALES do table.remove(into.sales, 1) end
    into.saleTimings = type(into.saleTimings) == "table" and into.saleTimings or {}
    copyById(into.saleTimings, from.saleTimings)
    into.nextSale = math.max(into.nextSale or 0, from.nextSale or 0)
    into.nextTiming = math.max(into.nextTiming or 0, from.nextTiming or 0)
    local postings = type(into.postings) == "table" and into.postings or {}
    for id, at in pairs(type(from.postings) == "table" and from.postings or {}) do
        if postings[id] == nil then postings[id] = at end
    end
    into.postings = postings
    local fromSnapshot = from.snapshot
    if type(fromSnapshot) == "table" and (type(into.snapshot) ~= "table"
        or (fromSnapshot.observedAt or 0) > (into.snapshot.observedAt or 0)) then
        into.snapshot = fromSnapshot
    end
end

local function mergeUnknown(store, key, name, realm)
    if realm == "Unknown" or type(store) ~= "table" or type(store.characters) ~= "table" then return end
    local oldKey = name .. UNKNOWN_SUFFIX
    if oldKey == key then return end
    local old = store.characters[oldKey]
    if not old then return end
    local current = store.characters[key]
    if current then mergeCharacter(current, old) else current = old end
    store.characters[key] = current
    store.characters[oldKey] = nil
end

local function forgetPostings()
    local store = _G.PandaQuestOwnAuctions
    if not store or store.game ~= game() then return end
    for _, character in pairs(store.characters or {}) do character.postings = nil end
end

function ns.ApplyOwnSettings()
    local store = _G.PandaQuestOwnAuctions
    if type(store) == "table" and store.version == 1 and store.game == game() then
        store.enabled = settings().recordOwnAuctions == true
        if not store.enabled then forgetPostings() end
    end
end

local function record()
    if not settings().recordOwnAuctions then return end
    local gameId = game()
    if not gameId then return end
    local key, name, realm = Core.Telemetry.GetCharacterIdentity()
    local store = _G.PandaQuestOwnAuctions
    if store == nil then
        store = { version = 1, game = gameId, characters = {} }
        _G.PandaQuestOwnAuctions = store
    end
    if type(store) == "table" and store.game == gameId and store.version == nil then
        store.version, store.characters = 1, {}
    end
    if type(store) ~= "table" or store.version ~= 1 or store.game ~= gameId
        or type(store.characters) ~= "table" then return end
    mergeUnknown(store, key, name, realm)
    store.enabled = true
    local character = store.characters[key]
    if not character then
        character = { sales = {}, nextSale = 0 }
        store.characters[key] = character
    end
    character.name, character.realm = name, realm
    character.region = GetCurrentRegionName and GetCurrentRegionName() or nil
    character.faction = UnitFactionGroup and UnitFactionGroup("player") or nil
    return character
end

local function money(value)
    return integer(value, 0, 1000000000000)
end

local function listing(itemId, quantity, buyout, bid, expiresAt)
    itemId = integer(itemId, 1, 10000000)
    quantity = integer(quantity, 1, 1000000)
    if not itemId or not quantity then return end
    return { itemId = itemId, quantity = quantity, buyout = money(buyout), bid = money(bid), expiresAt = expiresAt }
end

local function notePosting(auctionId)
    if not settings().recordOwnAuctions then return end
    auctionId = integer(auctionId, 1, 9007199254740991)
    local now = integer(GetServerTime(), 1, 253402300799)
    if not auctionId or not now then return end
    local character = record()
    if not character then return end
    local postings = character.postings or {}
    local count, oldestId, oldest = 0, nil, now + 1
    for id, posted in pairs(postings) do
        if now - posted > 7 * 86400 then
            postings[id] = nil
        else
            count = count + 1
            if posted < oldest then oldestId, oldest = id, posted end
        end
    end
    if postings[auctionId] then return end
    if count >= MAX_LISTINGS then postings[oldestId] = nil end
    postings[auctionId] = now
    character.postings = postings
end

local function noteSold(character, auctionId, itemId, now)
    local postings = character.postings
    if not postings then return end
    local postedAt = postings[auctionId]
    if not postedAt then return end
    postings[auctionId] = nil
    if now < postedAt or now - postedAt > 7 * 86400 then return end
    local samples = character.saleTimings or {}
    character.nextTiming = (character.nextTiming or 0) + 1
    samples[#samples + 1] = {
        id = string.format("%d-%d", now, character.nextTiming),
        itemId = itemId, postedAt = postedAt, seenSoldAt = now,
    }
    if #samples > MAX_SALES then table.remove(samples, 1) end
    character.saleTimings = samples
end

local function saveListings(modern)
    if not auctionOpen or not settings().recordOwnAuctions then return end
    local now = GetServerTime()
    local rows, soldItems = {}, {}
    local count
    if modern then
        count = C_AuctionHouse.GetNumOwnedAuctions()
    else
        count = GetNumAuctionItems("owner")
    end
    if not integer(count, 0, MAX_LISTINGS) then return end
    for i = 1, count do
        local row
        if modern then
            local info = C_AuctionHouse.GetOwnedAuctionInfo(i)
            if not plain(info, "table") or not plain(info.itemKey, "table")
                or not plain(info.status, "number") then return end
            local active = Enum and Enum.AuctionStatus and Enum.AuctionStatus.Active
            if info.status == (active or 0) then
                local seconds = integer(info.timeLeftSeconds, 1, 604800)
                row = listing(info.itemKey.itemID, info.quantity, info.buyoutAmount, info.bidAmount,
                    seconds and now + seconds)
                if not row then return end
            elseif Enum and Enum.AuctionStatus and info.status == Enum.AuctionStatus.Sold then
                local auctionId = integer(info.auctionID, 1, 9007199254740991)
                local itemId = integer(info.itemKey.itemID, 1, 10000000)
                if auctionId and itemId then soldItems[auctionId] = itemId end
            end
        else
            local _, _, quantity, _, _, _, _, _, _, buyout, bid, _, _, _, _, sold, itemId =
                GetAuctionItemInfo("owner", i)
            if not plain(sold, "number") then return end
            if sold == 0 then
                row = listing(itemId, quantity, buyout, bid)
                if not row then return end
            end
        end
        if row then rows[#rows + 1] = row end
    end
    local character = record()
    if character then
        character.snapshot = { observedAt = now, listings = rows }
        for auctionId, itemId in pairs(soldItems) do noteSold(character, auctionId, itemId, now) end
    end
end

-- The invoice expiry is unique to a mail, and itemId is stable once the database is ready. Without
-- them two genuine repeat sales of the same item for the same money collapsed into one receipt.
local function fingerprint(row)
    return string.format("%s|%s|%d|%d|%d|%d", tostring(row.itemName or ""), tostring(row.itemId or ""),
        row.quantity or 0, row.gross or 0, row.net or 0, row.invoiceExpiresAt or 0)
end

-- Mail invoices expose an item name but not its ID.  Resolve it against the
-- installed PandaQuest item database so Sold rows can keep their real icon,
-- tooltip and market-detail link.  The map is built lazily once per session.
local idsByName
local function itemIdByName(name)
    if type(name) ~= "string" or name == "" or not (Core.DB and Core.DB.IterateItemIDs) then return nil end
    if not idsByName then
        idsByName = {}
        for id in Core.DB.IterateItemIDs() do
            local itemName = Core.DB.GetItemName(id)
            if itemName and not idsByName[itemName] then idsByName[itemName] = id end
        end
    end
    return idsByName[name]
end

local function readSales()
    if not mailboxOpen or not settings().recordOwnAuctions then return end
    -- A busy mailbox is not a reason to skip the whole visit: only an implausible count is.
    local count = integer(GetInboxNumItems(), 0, 1000)
    if not count then return end
    local character = record()
    if not character then return end
    local now = GetServerTime()
    local used, existing = {}, {}
    for _, row in ipairs(character.sales) do
        local key = fingerprint(row)
        existing[key] = existing[key] or {}
        table.insert(existing[key], row)
    end
    for i = 1, count do
        -- Ignore the counterparty and all mail bodies. Temporary invoices have no settled sale.
        local kind, name, _, gross, _, deposit, cut, _, _, _, quantity = GetInboxInvoiceInfo(i)
        if plain(kind, "string") and kind == "seller" and plain(name, "string") and #name > 0 and #name <= 256 then
            local _, _, _, _, _, _, daysLeft = GetInboxHeaderInfo(i)
            gross, deposit, cut = money(gross), money(deposit) or 0, money(cut) or 0
            if gross and gross > 0 and plain(daysLeft, "number") and daysLeft >= 0 and daysLeft <= 90 then
                local row = {
                    itemId = itemIdByName(name), itemName = name, quantity = integer(quantity, 1, 1000000) or 1,
                    gross = gross, net = math.max(0, gross + deposit - cut), observedAt = now,
                    invoiceExpiresAt = math.floor(now + daysLeft * 86400 + 0.5),
                }
                local key = fingerprint(row)
                local match
                for _, old in ipairs(existing[key] or {}) do
                    if not used[old] and math.abs(old.invoiceExpiresAt - row.invoiceExpiresAt) <= 300 then
                        match = old
                        break
                    end
                end
                if match then
                    used[match] = true
                else
                    character.nextSale = character.nextSale + 1
                    row.id = string.format("%d-%d", now, character.nextSale)
                    character.sales[#character.sales + 1] = row
                end
            end
        end
    end
    while #character.sales > MAX_SALES do table.remove(character.sales, 1) end
end

driver:RegisterEvent("PLAYER_LOGIN")
driver:RegisterEvent("AUCTION_HOUSE_SHOW")
driver:RegisterEvent("AUCTION_HOUSE_CLOSED")
if C_AuctionHouse and C_AuctionHouse.GetNumOwnedAuctions and C_AuctionHouse.GetOwnedAuctionInfo then
    driver:RegisterEvent("OWNED_AUCTIONS_UPDATED")
    -- Some clients expose owned auctions without the modern creation event.
    pcall(driver.RegisterEvent, driver, "AUCTION_HOUSE_AUCTION_CREATED")
end
if GetNumAuctionItems and GetAuctionItemInfo then
    driver:RegisterEvent("AUCTION_OWNED_LIST_UPDATE")
end
if GetInboxNumItems and GetInboxInvoiceInfo and GetInboxHeaderInfo then
    driver:RegisterEvent("MAIL_SHOW")
    driver:RegisterEvent("MAIL_CLOSED")
    driver:RegisterEvent("MAIL_INBOX_UPDATE")
end
driver:SetScript("OnEvent", function(_, event, auctionId)
    if event == "PLAYER_LOGIN" then
        ns.ApplyOwnSettings()
    elseif event == "AUCTION_HOUSE_SHOW" then
        auctionOpen = true
    elseif event == "AUCTION_HOUSE_CLOSED" then
        auctionOpen = false
    elseif event == "AUCTION_HOUSE_AUCTION_CREATED" then
        notePosting(auctionId)
    elseif event == "OWNED_AUCTIONS_UPDATED" then
        saveListings(true)
    elseif event == "AUCTION_OWNED_LIST_UPDATE" then
        saveListings(false)
    elseif event == "MAIL_SHOW" then
        mailboxOpen = true
        -- The first inbox update can arrive before our flag is set; read once on open as well.
        if settings().recordOwnAuctions then
            C_Timer.After(0, function() if mailboxOpen then readSales() end end)
        end
    elseif event == "MAIL_CLOSED" then
        mailboxOpen = false
    elseif event == "MAIL_INBOX_UPDATE" and mailboxOpen and settings().recordOwnAuctions and not mailboxReadPending then
        mailboxReadPending = true
        C_Timer.After(0, function()
            mailboxReadPending = false
            readSales()
        end)
    end
end)
