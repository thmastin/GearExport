local _, addon = ...
local S, F = addon.Sync, addon.Forever

function F.ParseItemString(item, itemString)
    if type(item) ~= "table" or type(itemString) ~= "string" then return end
    local fields = {}
    for field in (itemString .. ":"):gmatch("(.-):") do fields[#fields + 1] = field end
    if fields[1] ~= "item" then return end
    if fields[3] ~= nil then
        local enchantID = fields[3] == "" and 0 or tonumber(fields[3])
        if enchantID and enchantID >= 0 and enchantID % 1 == 0 then item.enchantID = enchantID end
    end
    local gemIDs, hasGemFields = {}, false
    for index = 4, 7 do
        if fields[index] ~= nil then
            hasGemFields = true
            local gemID = tonumber(fields[index])
            if gemID and gemID >= 0 and gemID % 1 == 0 then gemIDs[index - 3] = gemID end
        end
    end
    if hasGemFields then item.gemIDs = gemIDs end
    local enchantID = item.enchantID
    if enchantID and enchantID > 0 and type(WoWSyncCompat.ReadEnchantTooltipLine) == "function" then
        local ok, name = pcall(WoWSyncCompat.ReadEnchantTooltipLine, itemString)
        if ok and type(name) == "string" and name ~= "" then item.enchantName = name end
    end
    if enchantID and enchantID > 0 then item.enchantNameState = item.enchantName and "OBSERVED" or "UNKNOWN" end
end

local function Meta(issues)
    table.sort(issues)
    return { completeness = #issues > 0 and "partial" or "complete",
        reason = #issues > 0 and table.concat(issues, "; ") or nil }
end

S.collectors.character = function()
    local issues = {}
    local data = {
        name = F.Read("Name", UnitName, 1, "string", issues, "player"),
        realm = F.Read("Realm", GetRealmName, 1, "string", issues),
        class = F.Read("Class", UnitClass, 2, "string", issues, "player"),
        level = F.Number("Level", UnitLevel, issues, "player"),
        faction = F.Read("Faction", UnitFactionGroup, 1, "string", issues, "player"),
        moneyCopper = F.Number("MoneyCopper", GetMoney, issues),
        xp = F.Number("XP", UnitXP, issues, "player"),
        xpMax = F.Number("XPMax", UnitXPMax, issues, "player"),
        clientVersion = F.Read("ClientVersion", GetBuildInfo, 1, "string", issues),
        clientBuild = F.Read("ClientBuild", GetBuildInfo, 2, "string", issues),
        interface = F.Read("Interface", GetBuildInfo, 4, "number", issues),
        clientFamily = "Forever",
    }
    local played = S.played
    if played then
        if played.guid ~= UnitGUID("player") then
            issues[#issues + 1] = "Playtime response belongs to a different character"
        else
            data.playedSeconds, data.levelPlayedSeconds = played.total, played.levelSeconds
            if data.playedSeconds == nil then issues[#issues + 1] = "Total playtime unavailable" end
            if data.levelPlayedSeconds == nil then issues[#issues + 1] = "Level playtime unavailable" end
        end
    else
        issues[#issues + 1] = "Playtime response not observed"
    end
    return data, Meta(issues)
end

S.collectors.location = function()
    local issues = {}
    local data = { zone = F.Read("Zone", GetRealZoneText, 1, "string", issues),
        subzone = F.Read("Subzone", GetSubZoneText, 1, "string", issues) }
    data.mapID = F.Number("MapID", type(C_Map) == "table" and C_Map.GetBestMapForUnit, issues, "player")
    if data.mapID then
        -- Protect the complete vector access, including field lookup and GetXY.
        local function Coordinates()
            local position = C_Map.GetPlayerMapPosition(data.mapID, "player")
            return position:GetXY()
        end
        local x = F.Read("PositionX", Coordinates, 1, "number", issues)
        local y = F.Read("PositionY", Coordinates, 2, "number", issues)
        if x and y and x >= 0 and x <= 1 and y >= 0 and y <= 1 then
            data.x, data.y = math.floor(x * 10000 + 0.5) / 100, math.floor(y * 10000 + 0.5) / 100
        else issues[#issues + 1] = "Position unknown" end
    end
    return data, Meta(issues)
end

-- Forever 70245 uses ItemLocation/C_Item and C_PaperDollInfo as runtime-observed.
-- Do not route
-- through the Classic legacy readers merely because IsRetail() is false.
S.collectors.equipment = function()
    local data, issues, observed, pending = { slots = {} }, {}, 0, false
    local itemAPI = type(C_Item) == "table" and C_Item or {}
    local paperAPI = type(C_PaperDollInfo) == "table" and C_PaperDollInfo or {}
    local locations = type(ItemLocation) == "table" and ItemLocation or {}
    for slot = 1, 19 do
        local label = "Equipment slot " .. slot
        -- An unknown slot has an unknown row; nil is reserved for confirmed EMPTY.
        data.slots[slot] = {}
        local actual = F.Number(label, paperAPI.GetInventorySlotInfoForInvSlot, issues, slot)
        if actual == slot then
            local location = F.Read(label .. " location", locations.CreateFromEquipmentSlot,
                1, "table", issues, locations, slot)
            local exists
            if location then exists = F.Read(label .. " presence", itemAPI.DoesItemExist,
                1, "boolean", issues, location) end
            if exists == false then
                data.slots[slot], observed = nil, observed + 1
            elseif exists == true then
                observed = observed + 1
                local item = data.slots[slot]
                local before = #issues
                local id = F.Number(label .. " ID", itemAPI.GetItemID, issues, location)
                if id and id > 0 then item.itemID = id
                else issues[#issues + 1] = label .. " identity pending" end
                local link = F.Read(label .. " link", itemAPI.GetItemLink, 1, "string", issues, location)
                local reference = link and link:match("(item:[^|]+)")
                local digits, suffix; if reference then digits, suffix = reference:match("^item:(%d+)(.*)$") end
                local linkID = digits and tonumber(digits) or nil
                if not reference or #reference > 512 or reference:find("[%c|]") or not linkID or linkID <= 0 or (suffix ~= "" and suffix:sub(1, 1) ~= ":") then
                    reference, linkID = nil, nil
                end
                if linkID and linkID > 0 and (not item.itemID or linkID == item.itemID) then
                    item.itemString, item.itemID = reference, linkID
                    F.ParseItemString(item, reference)
                else
                    link = nil
                    issues[#issues + 1] = label .. " link identity unavailable or inconsistent"
                end
                -- Location-specific level, not the generic item's base level.
                item.itemLevel = F.Number(label .. " level", itemAPI.GetCurrentItemLevel, issues, location)
                -- GetItemLink may be unavailable while the item is loading.
                -- GetItemInfo accepts an item ID as well as a link; use the
                -- observed ID as a conservative name/level fallback without
                -- constructing a variant link or overwriting an observed name.
                local itemInfoRef = link or (item.itemID and item.itemID > 0 and item.itemID)
                if itemInfoRef then
                    item.name = F.Read(label .. " name", itemAPI.GetItemInfo, 1, "string", issues, itemInfoRef)
                    if item.name then
                        item.nameSource = "C_Item.GetItemInfo"
                        item.nameObservedAt = S.Now()
                    elseif item.itemID and type(itemAPI.RequestLoadItemDataByID) == "function" then
                        S.requestedForeverItemInfo = S.requestedForeverItemInfo or {}
                        if not S.requestedForeverItemInfo[item.itemID] then
                            local requested = pcall(itemAPI.RequestLoadItemDataByID, item.itemID)
                            if requested then S.requestedForeverItemInfo[item.itemID] = true end
                        end
                        pending = true
                    end
                    local required = F.Read(label .. " required level", itemAPI.GetItemInfo, 5, "number", issues, itemInfoRef)
                    if required and required >= 0 and required % 1 == 0 then item.requiredLevel = required
                    else issues[#issues + 1] = label .. " required level unknown" end
                end
                if #issues > before then pending = true end
                -- GetItemStats is collected separately for exact item variants, but this equipped-slot
                -- collector has no validated Forever-client tooltip comparison for effective values.
                issues[#issues + 1] = label .. " effective stat semantics unverified for Forever 1.60.1 build " .. tostring(addon.Forever.build)
                item.stats = nil
            end
        else
            issues[#issues + 1] = label .. " mapping unknown"
        end
    end
    if observed == 0 then return nil, { reason = "Forever equipment APIs unavailable or no slot presence established" } end
    local meta = Meta(issues)
    meta.retry = pending
    return data, meta
end

-- Preserve canonical section order, but never read deferred subsystems.
