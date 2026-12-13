-- Read-only loader for portal-generated community market price snapshots.
-- ns.PQ_MARKET_DATA is generated data: it is validated once and never written to.
-- Decoded prices are DISPLAY ONLY: they are not fed into GetMarketInsight history
-- and never recorded through telemetry.
local _, ns = ...
local Core = ns.Core

local MarketData = {}
ns.MarketData = MarketData

local MAX_BASE32_VALUE = 2 ^ 32 - 1

local state = {
    loaded = false,
    ready = false,
    generated = "",
    entries = {},  -- tag -> { fields = { ... }, rows = { { ... }, ... } }
    primary = nil,
    byItem = {},   -- itemID -> decoded row
}

local function debugLog(fmt, ...)
    local Log = Core and Core.Log
    if type(Log) == "table" and type(Log.Debug) == "function" then
        pcall(Log.Debug, "MarketData", fmt, ...)
    end
end

-- Mirrors AuctionScan's marketIdentity(): region, mode, realm, faction.
-- It is local there, so the identity is derived again from the same core bridge.
local function marketIdentity()
    local realm, region, faction
    if Core and Core.Telemetry and type(Core.Telemetry.GetCharacterIdentity) == "function" then
        pcall(function()
            realm = select(3, Core.Telemetry.GetCharacterIdentity())
        end)
    end
    if type(_G.GetCurrentRegionName) == "function" then region = _G.GetCurrentRegionName() end
    if type(_G.UnitFactionGroup) == "function" then faction = _G.UnitFactionGroup("player") end

    realm = type(realm) == "string" and realm:lower() or ""
    region = type(region) == "string" and region:lower() or ""

    local rawMode = realm:match("rppvp$") or realm:match("rp%-pvp$") or realm:match("hardcore$")
        or realm:match("pvp$") or realm:match("pve$") or realm:match("normal$")
        or realm:match("roleplay$") or realm:match("rp$")
    local mode = rawMode
    if mode == "normal" then mode = "pve" end
    if mode == "roleplay" then mode = "rp" end
    if mode == "rp-pvp" then mode = "rppvp" end

    return region, mode or "", realm, faction or "", rawMode or ""
end

local function isFinite(value)
    return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

local function validGenerated(s)
    if type(s) ~= "string" then return false end
    local year, month, day, hour, minute, second, tail =
        s:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d):(%d%d):(%d%d)(.*)$")
    if not year then return false end
    if not (tail == "Z" or tail:match("^%.%d+Z$") or tail:match("^[%+%-]%d%d:%d%d$")
        or tail:match("^%.%d+[%+%-]%d%d:%d%d$")) then return false end
    local m, d = tonumber(month), tonumber(day)
    local h, min, sec = tonumber(hour), tonumber(minute), tonumber(second)
    return m >= 1 and m <= 12 and d >= 1 and d <= 31 and h <= 23 and min <= 59 and sec <= 59
end

-- 32-bit base32: up to six digits decode directly; longer strings split into a
-- low 30-bit chunk and a high chunk scaled by 2^30. Junk, non-finite and
-- non-positive values are rejected.
local function decodeBase32(s)
    if type(s) ~= "string" or s == "" then return nil end
    if s:find("[^0-9a-zA-Z]") then return nil end
    s = s:lower()
    local value
    if #s <= 6 then
        value = tonumber(s, 32)
    else
        -- The producer writes the low 30-bit chunk first, zero-padded to six digits,
        -- then the high chunk; keep that order or large values decode to the wrong price.
        local lower = tonumber(s:sub(1, 6), 32)
        local upper = tonumber(s:sub(7), 32)
        if not lower or not upper then return nil end
        value = lower + upper * (2 ^ 30)
    end
    if not isFinite(value) or value <= 0 or value % 1 ~= 0 or value > MAX_BASE32_VALUE then
        return nil
    end
    return value
end

local function decodeRow(row, fields, key, rowIndex)
    if type(row) ~= "table" or #row ~= #fields then
        debugLog("ignoring row #%d in %s: field count mismatch", rowIndex, key)
        return nil
    end
    local copy = {}
    for i = 1, #fields do
        local cell = row[i]
        if type(cell) == "string" then
            local value = decodeBase32(cell)
            if not value then
                debugLog("ignoring row #%d in %s: invalid value for %s", rowIndex, key, fields[i])
                return nil
            end
            copy[i] = value
        elseif isFinite(cell) then
            copy[i] = cell
        else
            debugLog("ignoring row #%d in %s: invalid value for %s", rowIndex, key, fields[i])
            return nil
        end
    end
    return copy
end

-- Validation and decoding are entirely inside one pcall: bad generated data is
-- logged and ignored, never raised.
local function load()
    local ok, reason = pcall(function()
        state.entries, state.byItem, state.primary = {}, {}, nil
        state.generated, state.ready = "", false

        local data = ns.PQ_MARKET_DATA
        if type(data) ~= "table" then return "missing generated data" end
        if type(data.version) ~= "number" or data.version ~= 1 then return "unsupported version" end
        if not validGenerated(data.generated) then return "invalid generated timestamp" end
        if type(data.entries) ~= "table" then return "invalid entries" end

        local gameID = Core and Core.Game and Core.Game.id
        if type(gameID) ~= "string" or gameID == "" then return "unknown game id" end
        local region, mode, realm, faction, rawMode = marketIdentity()
        if region == "" then return "unknown region" end

        -- Compare case-insensitively; the portal may spell region/faction with a
        -- different case than the client API, but they name the same market.
        gameID = gameID:lower()
        local modes, factions = {}, {}
        local function add(list, value)
            if value and value ~= "" and not list[value] then list[value] = true end
        end
        add(modes, mode)
        add(modes, rawMode)
        add(factions, faction)
        add(factions, faction ~= "" and faction:lower() or nil)

        local exact, regionMode = {}, {}
        for m in pairs(modes) do
            add(regionMode, table.concat({ gameID, region, m }, ":"))
            for f in pairs(factions) do
                add(exact, table.concat({ gameID, region, m, realm, f }, ":"))
            end
        end
        local regionOnly = table.concat({ gameID, region }, ":")

        local bestTier, bestKeys = 0, {}
        for key, entry in pairs(data.entries) do
            if type(key) ~= "string" then
                debugLog("ignoring non-string market key")
            else
                local normalized = key:lower()
                local tier = exact[normalized] and 3
                    or (regionMode[normalized] and 2 or (normalized == regionOnly and 1 or 0))
                if tier == 0 then
                    debugLog("ignoring entry for another market: %s", key)
                elseif tier > bestTier then
                    bestTier, bestKeys = tier, { [key] = true }
                elseif tier == bestTier then
                    bestKeys[key] = true
                end
            end
        end
        if bestTier == 0 then return "no entry for the current market" end

        for key in pairs(bestKeys) do
            local entry = data.entries[key]
            if type(entry) ~= "table" or type(entry.tag) ~= "string" or entry.tag == ""
                or type(entry.fields) ~= "table" or type(entry.data) ~= "table" then
                debugLog("ignoring malformed entry: %s", key)
            else
                local fields, invalid = {}, false
                for i, field in ipairs(entry.fields) do
                    if type(field) ~= "string" then
                        debugLog("ignoring non-string field #%d in %s", i, key)
                        invalid = true
                        break
                    end
                    fields[i] = field
                end
                if not invalid and #fields > 0 then
                    local index = {}
                    for i, field in ipairs(fields) do
                        if index[field] == nil then index[field] = i end
                    end
                    local itemField = index.itemString or index.itemID or index.itemId
                        or index.item or index.id or 1
                    local decoded = {}
                    for rowIndex, rawRow in ipairs(entry.data) do
                        local row = decodeRow(rawRow, fields, key, rowIndex)
                        if row then
                            decoded[#decoded + 1] = row
                            local itemID = row[itemField]
                            if isFinite(itemID) and itemID > 0 and itemID % 1 == 0
                                and state.byItem[itemID] == nil then
                                state.byItem[itemID] = row
                            end
                        end
                    end
                    local target = state.entries[entry.tag]
                    if not target then
                        target = { fields = fields, rows = decoded }
                        state.entries[entry.tag] = target
                        if not state.primary then state.primary = target end
                    else
                        for _, row in ipairs(decoded) do
                            target.rows[#target.rows + 1] = row
                        end
                    end
                end
            end
        end

        if not state.primary then return "no usable market entry" end
        state.generated = data.generated
        state.ready = true
        return nil
    end)
    if not ok then
        debugLog("load failed: %s", tostring(reason))
    elseif reason then
        debugLog("rejected generated data: %s", tostring(reason))
    end
    state.loaded = true
end

local function ensureLoaded()
    if not state.loaded then load() end
end

local function copyFields(fields)
    local out = {}
    for i, field in ipairs(fields) do out[i] = field end
    return out
end

local function copyRows(rows)
    local out = {}
    for i, row in ipairs(rows) do
        local copy = {}
        for j = 1, #row do copy[j] = row[j] end
        out[i] = copy
    end
    return out
end

function MarketData.IsReady()
    ensureLoaded()
    return state.ready
end

function MarketData.Generated()
    ensureLoaded()
    return state.generated
end

function MarketData.GetFields()
    ensureLoaded()
    if not state.ready or not state.primary then return {} end
    return copyFields(state.primary.fields)
end

-- Get(tag) -> decoded rows for the current market (display only).
-- A nil tag returns the primary entry's rows.
function MarketData.Get(tag)
    ensureLoaded()
    if not state.ready then return {} end
    if tag == nil then
        return state.primary and copyRows(state.primary.rows) or {}
    end
    if type(tag) ~= "string" then return {} end
    local entry = state.entries[tag]
    return entry and copyRows(entry.rows) or {}
end

function MarketData.Find(itemID)
    ensureLoaded()
    if not state.ready then return nil end
    if type(itemID) == "string" then itemID = tonumber(itemID) end
    if not isFinite(itemID) or itemID <= 0 or itemID % 1 ~= 0 then return nil end
    local row = state.byItem[itemID]
    if not row then return nil end
    local copy = {}
    for i = 1, #row do copy[i] = row[i] end
    return copy
end
