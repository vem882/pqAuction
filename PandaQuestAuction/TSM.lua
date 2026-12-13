-- Read-only adapter over TradeSkillMaster's public addon API.
-- Only the integration idea is our own work; no TradeSkillMaster code or data is used.
-- Copyright (C) 2026 PandaQuest contributors -- GPLv3.
local _, ns = ...
if type(ns) ~= "table" then return end

local M = {}
ns.TSM = M

local CACHE_TTL = 5 * 60
local SOURCES = { "DBMinBuyout", "DBRecent", "DBMarket", "DBHistorical" }
local floor, huge = math.floor, math.huge
local cache, cacheProfile, sourceSet = {}, nil, nil

local function now()
    return (time and time()) or (_G.GetTime and _G.GetTime()) or 0
end

-- WoW can hand out secret values; they must never be converted or compared.
local function secret(value)
    local check = _G.issecretvalue
    if type(check) ~= "function" then return false end
    local ok, result = pcall(check, value)
    return ok and result == true
end

local function api()
    local tsm = _G.TSM_API
    return type(tsm) == "table" and tsm or nil
end

local function addonLoaded()
    local check = C_AddOns and C_AddOns.IsAddOnLoaded
    if type(check) == "function" then
        local ok, loaded = pcall(check, "TradeSkillMaster")
        if ok and loaded == true then return true end
    end
    local legacy = _G.IsAddOnLoaded
    if type(legacy) == "function" then
        local ok, loaded = pcall(legacy, "TradeSkillMaster")
        if ok and loaded == true then return true end
    end
    return false
end

function M.IsAvailable()
    local tsm = api()
    if not tsm or type(tsm.GetCustomPriceValue) ~= "function" then return false end
    -- C_AddOns is the primary signal; clients without it (or with a stale
    -- report) fall back to the presence of the public TSM_API table itself.
    return addonLoaded() or type(tsm) == "table"
end

local function formatItemString(itemID)
    if secret(itemID) then return nil end
    local ok, id = pcall(tonumber, itemID)
    if not ok or type(id) ~= "number" or id ~= id or id == huge or id == -huge then return nil end
    if id < 1 or id > 2147483647 then return nil end
    local integer = floor(id)
    if integer ~= id then return nil end
    return "i:" .. string.format("%d", integer)
end

function M.ItemString(itemID)
    if not M.IsAvailable() then return nil end
    return formatItemString(itemID)
end

-- TSM profiles can hold different price data, so a profile switch drops the
-- cache. On a reload this whole module-local table starts empty again.
local function profileToken()
    local tsm = api()
    if not tsm or type(tsm.GetActiveProfile) ~= "function" then return "" end
    local ok, profile = pcall(tsm.GetActiveProfile)
    if not ok or secret(profile) or type(profile) ~= "string" then return "" end
    return profile
end

local function syncProfile()
    local token = profileToken()
    if token ~= cacheProfile then
        cache = {}
        cacheProfile = token
    end
end

local function buildSourceSet()
    local set = {}
    for _, source in ipairs(SOURCES) do set[source] = true end
    local tsm = api()
    if not tsm or type(tsm.GetPriceSourceKeys) ~= "function" then return set end
    local result = {}
    local ok, returned = pcall(tsm.GetPriceSourceKeys, result)
    if not ok then return set end
    local keys = type(returned) == "table" and returned or result
    for key, value in pairs(keys) do
        if type(key) == "string" and key ~= "" and not secret(key) then set[key] = true end
        if type(value) == "string" and value ~= "" and not secret(value) then set[value] = true end
    end
    return set
end

local function allowedSources()
    if not sourceSet then sourceSet = buildSourceSet() end
    return sourceSet
end

local function lookup(item, source, fresh)
    local key = (cacheProfile or "") .. "|" .. item .. "|" .. source
    if not fresh then
        local hit = cache[key]
        if hit and now() - hit.at < CACHE_TTL then return hit.value end
    end
    local tsm = api()
    if not tsm or type(tsm.GetCustomPriceValue) ~= "function" then return nil end
    local ok, value = pcall(tsm.GetCustomPriceValue, source, item)
    if not ok then return nil end
    if secret(value) or type(value) ~= "number" or value ~= value or value <= 0
        or value == huge or value == -huge then
        cache[key] = nil
        return nil
    end
    local copper = floor(value)
    if copper <= 0 then
        cache[key] = nil
        return nil
    end
    cache[key] = { value = copper, at = now() }
    return copper
end

function M.Price(itemID, source)
    if not M.IsAvailable() then return nil end
    if type(source) ~= "string" or not allowedSources()[source] then return nil end
    local item = formatItemString(itemID)
    if not item then return nil end
    syncProfile()
    return lookup(item, source, false)
end

function M.PriceBundle(itemID)
    if not M.IsAvailable() then return {} end
    local item = formatItemString(itemID)
    if not item then return {} end
    syncProfile()
    local bundle = {}
    for _, source in ipairs(SOURCES) do
        bundle[source] = lookup(item, source, true)
    end
    return bundle
end

function M.IsAuctionUIVisible()
    if not M.IsAvailable() then return false end
    local tsm = api()
    if type(tsm.IsUIVisible) ~= "function" then return false end
    local ok, visible = pcall(tsm.IsUIVisible, "AUCTION")
    if not ok or secret(visible) then return false end
    return visible == true
end

function M.GroupPath(itemID)
    if not M.IsAvailable() then return nil end
    local item = formatItemString(itemID)
    if not item then return nil end
    local tsm = api()
    if type(tsm.GetGroupPathByItem) ~= "function" then return nil end
    local ok, path = pcall(tsm.GetGroupPathByItem, item)
    if not ok or secret(path) or type(path) ~= "string" or path == "" then return nil end
    return path
end

function M.Refresh()
    cache, cacheProfile, sourceSet = {}, nil, nil
end

return M
