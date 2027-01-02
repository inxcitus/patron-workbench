local _, ns = ...
local L = ns.L
local ADDON = "PatronWorkbench"
local TITLE = "Patron Order Workbench"
local CALLER = ADDON
local function Reply(text) print("|cff00ccff" .. TITLE .. "|r: " .. text) end
local function Say(text)
    if PatronWorkbenchDB and PatronWorkbenchDB.debugMessages == true then Reply(text) end
end
local PQ = CreateFrame("Frame", "PatronWorkbenchFrame", UIParent, "BasicFrameTemplateWithInset")
PQ:Hide()
local templateRegions = { PQ:GetRegions() }
local templateChildren = { PQ:GetChildren() }

local rows, orders, displayedOrders, pendingCraft = {}, {}, {}, nil
local done, pendingComplete = {}, nil
local crafted = {}
local craftSent   -- orderID (string) we sent Create for and are waiting to finish

-- The claimed order, except one we have just completed (the game keeps returning it for a short while)
local function GetClaimed()
    local c = C_CraftingOrders.GetClaimedOrder and C_CraftingOrders.GetClaimedOrder()
    if c and c.orderID and done[tostring(c.orderID)] then return nil end
    return c
end
local planCache = {}
local rebuildCache
local canRequest = true
local requestToken = 0
local activeCallback = nil
local ROW_H, VISIBLE = 26, 18

local AH_CUT = 0.95
local FIRST_CRAFT_MOXIE = 10
local PRICE_STALE_AFTER_DAYS = 3
local MOXIE_BY_PROFESSION = {}
local BAG_REWARDS = { [227713] = true, [246585] = true }

local function InitMoxieMap()
    if not Enum or not Enum.Profession then return end
    local P = Enum.Profession
    local map = {
        [P.Alchemy] = 3256, [P.Blacksmithing] = 3257, [P.Enchanting] = 3258,
        [P.Engineering] = 3259, [P.Herbalism] = 3260, [P.Inscription] = 3261,
        [P.Jewelcrafting] = 3262, [P.Leatherworking] = 3263, [P.Mining] = 3264,
        [P.Skinning] = 3265, [P.Tailoring] = 3266,
    }
    for k, v in pairs(map) do
        if k then MOXIE_BY_PROFESSION[k] = v end
    end
end
InitMoxieMap()

-- ---------- helpers ----------
local function DB()
    PatronWorkbenchDB = PatronWorkbenchDB or {}
    return PatronWorkbenchDB
end

local function Ignored()
    local db = DB()
    db.ignored = db.ignored or {}
    return db.ignored
end

local function ExclusionOverride(id)
    local t = Ignored()
    local value = t[tostring(id)]
    if value == nil then value = t[id] end
    return value
end

local function IsOrderExcluded(id, profit, learned)
    if learned == false then return true end
    local override = ExclusionOverride(id)
    if override ~= nil then return override and true or false end
    local hideNonProfitable = DB().hideNonProfitable
    if hideNonProfitable == nil then hideNonProfitable = true end
    return hideNonProfitable and profit ~= nil and profit < 0 or false
end

local function SetExcluded(id, v)
    local t = Ignored()
    t[id] = nil
    t[tostring(id)] = v and true or false
end

local function SameID(a, b)
    if a == nil or b == nil then return false end
    return a == b or tostring(a) == tostring(b)
end

local function Money(c)
    if not c then return "-" end
    local silver = math.floor(math.abs(c) / 100 + 0.5)
    local neg = c < 0 and silver > 0
    local s = silver == 0 and "0|A:coin-silver:0:0|a" or C_CurrencyInfo.GetCoinTextureString(silver * 100)
    return neg and ("|cffff4040-" .. s .. "|r") or s
end

local function RebuildCached(bucketName, key, loader)
    if not rebuildCache then return loader() end
    local bucket = rebuildCache[bucketName]
    local cached = bucket[key]
    if cached ~= nil then
        if cached == false then return nil end
        return cached
    end
    local value = loader()
    if value == nil then bucket[key] = false else bucket[key] = value end
    return value
end

local function RecipeSchematic(spellID, isRecraft)
    if not C_TradeSkillUI.GetRecipeSchematic then return nil end
    local recraft = isRecraft and true or false
    local key = tostring(spellID) .. ":" .. (recraft and "1" or "0")
    return RebuildCached("schematics", key, function()
        return C_TradeSkillUI.GetRecipeSchematic(spellID, recraft)
    end)
end

local function RecipeInfo(spellID)
    if not C_TradeSkillUI.GetRecipeInfo then return nil end
    return RebuildCached("recipeInfos", spellID, function()
        return C_TradeSkillUI.GetRecipeInfo(spellID)
    end)
end

local function Price(itemID)
    if not itemID then return nil end
    return RebuildCached("prices", itemID, function()
        if Auctionator and Auctionator.API and Auctionator.API.v1 then
            local ok, p = pcall(Auctionator.API.v1.GetAuctionPriceByItemID, CALLER, itemID)
            if ok and type(p) == "number" and p > 0 then return p end
        end
        return nil
    end)
end

local function PriceAgeDays(itemID)
    local api = Auctionator and Auctionator.API and Auctionator.API.v1
    local getAge = api and api.GetAuctionAgeByItemID
    if not itemID or type(getAge) ~= "function" then return nil end
    return RebuildCached("priceAges", itemID, function()
        local ok, age = pcall(getAge, CALLER, itemID)
        if ok and type(age) == "number" and age >= 0 then return age end
        return nil
    end)
end

local function RewardPriceUnknown(order)
    for _, reward in ipairs(order.npcOrderRewards or {}) do
        if reward.itemLink then
            local itemID = C_Item.GetItemInfoInstant(reward.itemLink)
            if not itemID or (not BAG_REWARDS[itemID] and not Price(itemID)) then return true end
        end
    end
    return false
end

local function PriceAgeStatus(itemIDs)
    local seen, maxAge, ageUnknown = {}, nil, false
    for _, itemID in ipairs(itemIDs) do
        if itemID and not seen[itemID] then
            seen[itemID] = true
            if Price(itemID) then
                local age = PriceAgeDays(itemID)
                if age == nil then
                    ageUnknown = true
                elseif maxAge == nil or age > maxAge then
                    maxAge = age
                end
            end
        end
    end
    return maxAge, ageUnknown, maxAge ~= nil and maxAge >= PRICE_STALE_AFTER_DAYS or false
end

local function PriceConfidence(order, mats)
    local materialIDs, rewardIDs = {}, {}
    for _, material in ipairs(mats or {}) do materialIDs[#materialIDs + 1] = material.itemID end
    for _, reward in ipairs(order.npcOrderRewards or {}) do
        if reward.itemLink then
            local itemID = C_Item.GetItemInfoInstant(reward.itemLink)
            if itemID and not BAG_REWARDS[itemID] then rewardIDs[#rewardIDs + 1] = itemID end
        end
    end
    local materialAge, materialAgeUnknown, materialStale = PriceAgeStatus(materialIDs)
    local rewardAge, rewardAgeUnknown, rewardStale = PriceAgeStatus(rewardIDs)
    local maxAge
    if materialAge ~= nil then maxAge = materialAge end
    if rewardAge ~= nil and (maxAge == nil or rewardAge > maxAge) then maxAge = rewardAge end
    return maxAge, materialAgeUnknown or rewardAgeUnknown, materialStale or rewardStale,
        materialAgeUnknown or materialStale, rewardAgeUnknown or rewardStale
end

local function ItemCount(itemID)
    if not itemID or not C_Item.GetItemCount then return 0 end
    return RebuildCached("itemCounts", itemID, function()
        return C_Item.GetItemCount(itemID, true, false, true, true) or 0
    end)
end

local function TierTag(itemID)
    local f = C_TradeSkillUI and C_TradeSkillUI.GetItemReagentQualityByItemInfo
    local q = f and f(itemID)
    if type(q) == "number" and q > 0 then return " [T" .. q .. "]" end
    return ""
end

local function ItemName(itemID)
    local n = C_Item.GetItemNameByID(itemID)
    if not n and C_Item.RequestLoadItemDataByID then C_Item.RequestLoadItemDataByID(itemID) end
    return n
end

local function IsSoulbound(itemID)
    if not C_Item.GetItemInfo then return false end
    local bind = select(14, C_Item.GetItemInfo(itemID))
    return Enum.ItemBind and bind == Enum.ItemBind.OnAcquire
end

local function CurrentProfession()
    if C_TradeSkillUI.GetChildProfessionInfo then
        local child = C_TradeSkillUI.GetChildProfessionInfo()
        if child and child.profession then return child.profession end
    end
    if ProfessionsFrame and ProfessionsFrame.professionInfo and ProfessionsFrame.professionInfo.profession then
        return ProfessionsFrame.professionInfo.profession
    end
    if C_TradeSkillUI.GetBaseProfessionInfo then
        local base = C_TradeSkillUI.GetBaseProfessionInfo()
        if base and base.profession then return base.profession end
    end
end

local function SkillLineID()
    if C_TradeSkillUI.GetProfessionChildSkillLineID then
        return C_TradeSkillUI.GetProfessionChildSkillLineID()
    end
end

local function ResultName(code)
    for k, v in pairs(Enum.CraftingOrderResult or {}) do
        if v == code then return k end
    end
    return tostring(code)
end

local function MakeCallback(fn)
    if C_FunctionContainers and C_FunctionContainers.CreateCallback then
        return C_FunctionContainers.CreateCallback(fn)
    end
    return fn
end

-- Concentration on patron orders with a quality requirement (Q2+):
--   "prefer" = require it for quality, or use it when it lowers material value
--   "off"    = never; preserve it for personal orders
local function ConcMode()
    local m = DB().concMode
    if m == "off" then return "off" end
    -- Restore the pre-Auto default, including profiles that were migrated to Auto.
    DB().concMode = "prefer"
    return "prefer"
end

-- Soulbound Midnight finishing reagents in fill priority: Resourcefulness, then Ingenuity, higher rarity first.
-- Multicraft is left out: the extra items of a proc on a patron order are not kept by the crafter.
local FINISHING_REAGENTS = {
    { itemID = 247726 }, -- Resourceful Routing
    { itemID = 247725 }, -- Resourceful Rebar
    { itemID = 247788, ingenuity = true }, -- Ingenious Identity
    { itemID = 260630, ingenuity = true }, -- Ingenious Identifier
}
-- Per-order slot choices for this session: nil = automatic, false = none, itemID = that reagent.
local finishingChoices = {}

for _, reagent in ipairs(FINISHING_REAGENTS) do
    if C_Item.RequestLoadItemDataByID then C_Item.RequestLoadItemDataByID(reagent.itemID) end
end

local function FinishingEnabled()
    return DB().finishingReagents ~= false
end

local function FinishingChoice(orderID, dataSlotIndex)
    local choices = finishingChoices[tostring(orderID)]
    if not choices or dataSlotIndex == nil then return nil end
    return choices[dataSlotIndex]
end

local function FinishingSlotLocked(slot, spellID)
    if not (Professions and Professions.GetReagentSlotStatus) then return false end
    local recipeInfo = RecipeInfo(spellID)
    if not recipeInfo then return false end
    local ok, locked = pcall(Professions.GetReagentSlotStatus, slot, recipeInfo)
    return ok and locked and true or false
end

local function RegularMats(mats)
    local out = {}
    for _, m in ipairs(mats or {}) do
        if not m.finishing then out[#out + 1] = m end
    end
    return out
end

local function DescribeReagent(entry)
    if type(entry) ~= "table" then return end
    local reagent, dataSlotIndex
    local ri = entry.reagentInfo
    if type(ri) == "table" then
        if type(ri.reagent) == "table" then reagent = ri.reagent end
        dataSlotIndex = ri.dataSlotIndex
        reagent = reagent or ri
    end
    local r = entry.reagent
    if type(r) == "table" then
        if type(r.reagent) == "table" and (r.reagent.itemID or r.reagent.currencyID) then
            reagent = r.reagent
            dataSlotIndex = dataSlotIndex or r.dataSlotIndex
        elseif r.itemID or r.currencyID then
            reagent = reagent or r
            dataSlotIndex = dataSlotIndex or r.dataSlotIndex
        end
    end
    reagent = reagent or entry
    local itemID = reagent.itemID
    local currencyID = reagent.currencyID
    if itemID == 0 then itemID = nil end
    if currencyID == 0 then currencyID = nil end
    dataSlotIndex = dataSlotIndex or entry.dataSlotIndex
    return itemID, currencyID, dataSlotIndex
end

local function CollectSupplied(order)
    local supplied = { items = {}, currencies = {} }
    local function add(itemID, currencyID)
        if itemID and itemID ~= 0 then supplied.items[itemID] = true end
        if currencyID and currencyID ~= 0 then supplied.currencies[currencyID] = true end
    end
    for _, entry in ipairs(order.reagents or {}) do
        local itemID, currencyID = DescribeReagent(entry)
        add(itemID, currencyID)
    end
    if order.isRecraft and order.orderID and C_TradeSkillUI.GetItemSlotModificationsForOrder then
        local ok, mods = pcall(C_TradeSkillUI.GetItemSlotModificationsForOrder, order.orderID)
        if ok and type(mods) == "table" then
            for _, modification in pairs(mods) do
                if type(modification) == "table" then
                    local reagent = modification.reagent or modification
                    if type(reagent) == "table" then add(reagent.itemID, reagent.currencyID) end
                end
            end
        end
    end
    return supplied
end

local function SlotKind(slot)
    local t = slot.reagentType
    local basic = (Enum.CraftingReagentType and Enum.CraftingReagentType.Basic) or 1
    local finishing = (Enum.CraftingReagentType and (Enum.CraftingReagentType.Finishing or Enum.CraftingReagentType.FinishingReagent)) or 2
    local optional = (Enum.CraftingReagentType and (Enum.CraftingReagentType.Modifying or Enum.CraftingReagentType.Optional)) or 0
    if t == basic or t == 1 then return "basic" end
    if t == finishing or t == 2 then return "finishing" end
    if t == optional or t == 0 then
        if slot.required then return "requiredOptional" end
        return "optional"
    end
    return "other"
end

local function SlotIsCustomer(slot, supplied, customerAll)
    if customerAll and SlotKind(slot) == "basic" then return true end
    for _, rg in ipairs(slot.reagents or {}) do
        if rg.itemID and supplied.items[rg.itemID] then return true end
        if rg.currencyID and supplied.currencies[rg.currencyID] then return true end
    end
    return false
end

local function CustomerReagent(slot, supplied)
    local found
    for _, rg in ipairs(slot.reagents or {}) do
        if (rg.itemID and supplied.items[rg.itemID]) or (rg.currencyID and supplied.currencies[rg.currencyID]) then
            found = rg
        end
    end
    return found or slot.reagents and slot.reagents[1]
end

local function ReagentInfo(rg, quantity, dataSlotIndex)
    if not rg or quantity <= 0 then return nil end
    local reagent = {}
    if rg.itemID and rg.itemID ~= 0 then reagent.itemID = rg.itemID end
    if rg.currencyID and rg.currencyID ~= 0 then reagent.currencyID = rg.currencyID end
    if not reagent.itemID and not reagent.currencyID then return nil end
    return { reagent = reagent, quantity = quantity, dataSlotIndex = dataSlotIndex }
end

local function OperationQuality(info)
    if type(info) ~= "table" then return nil end
    -- Blizzard's operation info already reports the resulting Q rank here,
    -- including when concentration is applied. The crafting UI uses this value
    -- to index recipeInfo.qualityIDs; info.quality is not the result rank.
    local q = info.craftingQuality
    if type(q) == "number" and q > 0 then return q end
    return nil
end

local function OperationInfo(spellID, reagentInfos, orderID, concentrating, isRecraft)
    local parts = { tostring(spellID), tostring(orderID), concentrating and "1" or "0", isRecraft and "R" or "N" }
    for _, entry in ipairs(reagentInfos or {}) do
        local reagent = entry.reagent or {}
        parts[#parts + 1] = table.concat({
            tostring(reagent.itemID or ""), tostring(reagent.currencyID or ""),
            tostring(entry.quantity or ""), tostring(entry.dataSlotIndex or ""),
        }, ":")
    end
    local key = table.concat(parts, "|")
    return RebuildCached("operations", key, function()
        local ok, info
        -- For new crafts the reagents already include the patron's allocation.
        -- Use the same recipe estimate as the crafting details form.
        if not isRecraft and C_TradeSkillUI.GetCraftingOperationInfo then
            ok, info = pcall(C_TradeSkillUI.GetCraftingOperationInfo, spellID, reagentInfos, nil, concentrating)
        end
        if (not ok or type(info) ~= "table") and C_TradeSkillUI.GetCraftingOperationInfoForOrder then
            ok, info = pcall(C_TradeSkillUI.GetCraftingOperationInfoForOrder, spellID, reagentInfos, orderID, concentrating)
        end
        if ok and type(info) == "table" then
            return {
                craftingQuality = OperationQuality(info),
                concentrationCost = tonumber(info.concentrationCost),
                concentrationCurrencyID = (tonumber(info.concentrationCurrencyID) or 0) > 0
                    and tonumber(info.concentrationCurrencyID) or nil,
            }
        end
        return nil
    end)
end

-- The expansions offered in the list, newest first. The Blacksmithing skill line provides the localized name.
local ALL_EXPANSIONS, LAST_USED = "all", "last"
local EXPANSIONS = {
    { key = "midnight", skillLineID = 2907, name = "Midnight" },
    { key = "khazAlgar", skillLineID = 2872, name = "Khaz Algar" },
}

local function ExpansionLabel(expansion)
    local ok, info = pcall(C_TradeSkillUI.GetProfessionInfoBySkillLineID, expansion.skillLineID)
    local name = ok and info and info.expansionName
    return name and name ~= "" and name or expansion.name
end

local function ExpansionKey(info)
    for _, expansion in ipairs(EXPANSIONS) do
        if info and info.expansionName == ExpansionLabel(expansion) then return expansion.key end
    end
end

local function ShowsAllExpansions()
    return PQ.singleExpansion == nil
end

local function ExpansionOf(spellID)
    local ok, info = pcall(C_TradeSkillUI.GetProfessionInfoByRecipeID, spellID)
    if ok and info and (info.professionID or 0) > 0 then return info.professionID, info.expansionName end
end

-- Every expansion has its own concentration; without a skill line the selected expansion counts.
local function ConcentrationCurrencyID(currencyID, skillLine)
    if type(currencyID) == "number" and currencyID > 0 then return currencyID end
    if C_TradeSkillUI.GetConcentrationCurrencyID then
        skillLine = skillLine or SkillLineID()
        if skillLine then
            local ok, id = pcall(C_TradeSkillUI.GetConcentrationCurrencyID, skillLine)
            if ok and type(id) == "number" and id > 0 then return id end
        end
    end
end

local function ConcentrationBalance(currencyID)
    currencyID = ConcentrationCurrencyID(currencyID)
    if not currencyID then return nil end
    local info = C_CurrencyInfo.GetCurrencyInfo(currencyID)
    return info and tonumber(info.quantity) or nil
end

local function CanAffordConcentration(op)
    if not op or not op.concentrationCost then return false end
    if op.concentrationCost <= 0 then return true end
    local balance = ConcentrationBalance(op.concentrationCurrencyID)
    return balance ~= nil and balance >= op.concentrationCost
end

local function CopyList(list)
    local out = {}
    for i, v in ipairs(list) do out[i] = v end
    return out
end

local function Append(dst, src)
    for _, v in ipairs(src) do dst[#dst + 1] = v end
end

-- Cost of materials supplied by the player (not the patron). Quality slots: cheapest combination of pure tiers that reaches minQuality.
-- Only quality reagents + spark/optional reagents NOT supplied by the patron are passed to CraftRecipe.
local function Analyze(order, sharedStock, concModeOverride)
    local schematic = RecipeSchematic(order.spellID, order.isRecraft)
    local supplied = CollectSupplied(order)
    local customerAll = Enum.CraftingOrderReagentsType and order.reagentState == Enum.CraftingOrderReagentsType.All
    local isRecraft = order.isRecraft or order.outputItemGUID ~= nil
    local minQ = order.minQuality or 0
    if minQ < 0 then minQ = 0 end

    local customerOp = {}
    local crafterOpExtras = {}
    local crafterSlots = {}
    local fixedMats = {}
    local baseCost, unk = 0, false
    local priceIDs = {}

    local function Available(itemID)
        if not itemID then return 0 end
        if sharedStock then
            if sharedStock[itemID] == nil then sharedStock[itemID] = ItemCount(itemID) end
            return sharedStock[itemID]
        end
        return ItemCount(itemID)
    end

    local function addCost(itemID, qty)
        if not itemID or qty <= 0 then return end
        priceIDs[#priceIDs + 1] = itemID
        local p = Price(itemID)
        if p then baseCost = baseCost + p * qty else unk = true end
    end

    local function addMat(itemID, qty)
        if not itemID or qty <= 0 then return end
        fixedMats[#fixedMats + 1] = { itemID = itemID, need = qty }
    end

    local function considerOptional(slot, required)
        local qty = slot.quantityRequired or 1
        if qty <= 0 then qty = 1 end
        if SlotIsCustomer(slot, supplied, false) or (customerAll and not isRecraft) then
            if SlotIsCustomer(slot, supplied, false) then
                local rg = CustomerReagent(slot, supplied)
                local info = rg and ReagentInfo(rg, qty, slot.dataSlotIndex)
                if info then customerOp[#customerOp + 1] = info end
            end
            return
        end
        if not required then return end
        local picked, pickedOwned, pickedPrice, ownedPrice
        for _, rg in ipairs(slot.reagents or {}) do
            if rg.currencyID and not rg.itemID then
                picked = picked or rg
            elseif rg.itemID then
                local owned = Available(rg.itemID) >= qty
                -- count soulbound items only if you actually own them (they cannot be bought, but you already have them)
                if owned or not IsSoulbound(rg.itemID) then
                    local p = Price(rg.itemID) or math.huge
                    priceIDs[#priceIDs + 1] = rg.itemID
                    if owned and (not pickedOwned or p < ownedPrice) then
                        pickedOwned, ownedPrice = rg, p
                    end
                    if not picked or p < pickedPrice then
                        picked, pickedPrice = rg, p
                    end
                end
            end
        end
        if not picked then picked = slot.reagents and slot.reagents[1] end
        picked = pickedOwned or picked
        local info = picked and ReagentInfo(picked, qty, slot.dataSlotIndex)
        if not info then return end
        crafterOpExtras[#crafterOpExtras + 1] = info
        if picked.itemID then
            addCost(picked.itemID, qty)
            addMat(picked.itemID, qty)
        end
    end

    for _, slot in ipairs(schematic and schematic.reagentSlotSchematics or {}) do
        local kind = SlotKind(slot)
        if kind == "basic" and not isRecraft then
            local reagents = slot.reagents or {}
            local qty = slot.quantityRequired or 0
            local quality = #reagents > 1
            if SlotIsCustomer(slot, supplied, customerAll) then
                if quality then
                    local rg = CustomerReagent(slot, supplied)
                    local info = rg and ReagentInfo(rg, qty, slot.dataSlotIndex)
                    if info then customerOp[#customerOp + 1] = info end
                end
            elseif qty > 0 then
                if quality then
                    crafterSlots[#crafterSlots + 1] = slot
                    for _, rg in ipairs(reagents) do
                        if rg.itemID then priceIDs[#priceIDs + 1] = rg.itemID end
                    end
                else
                    local rg = reagents[1]
                    if rg and rg.itemID then
                        addCost(rg.itemID, qty)
                        addMat(rg.itemID, qty)
                    end
                end
            end
        elseif kind == "requiredOptional" then
            considerOptional(slot, true)
        elseif kind == "optional" or kind == "finishing" then
            considerOptional(slot, false)
        end
    end

    -- Split the required quantity of a quality slot between tiers (the game allows mixing tiers in one slot).
    -- Preferred tier first, then other tiers you have in your bags; whatever you lack is bought in the preferred tier.
    local function TakeFromStock(stock, itemID, qty)
        if not itemID or qty <= 0 then return qty end
        local have = stock[itemID]
        if have == nil then have = Available(itemID) end
        local used = math.min(have, qty)
        stock[itemID] = have - used
        return qty - used
    end

    local function AllocateSlot(slot, tier, qty, stock)
        local reagents = slot.reagents or {}
        local entries = {}
        if qty <= 0 then return entries end
        stock = stock or {}
        if type(tier) == "table" then
            for t, rg in ipairs(reagents) do
                local amount = tier[t] or 0
                if amount > 0 and rg.itemID then
                    local have = stock[rg.itemID]
                    if have == nil then have = Available(rg.itemID) end
                    local used = math.min(have, amount)
                    stock[rg.itemID] = have - used
                    entries[#entries + 1] = { rg = rg, qty = amount, buyQty = amount - used }
                end
            end
            return entries
        end
        local tierOrder, others = {}, {}
        if reagents[tier] and reagents[tier].itemID then tierOrder[1] = tier end
        for t, rg in ipairs(reagents) do
            if t ~= tier and rg.itemID then others[#others + 1] = t end
        end
        if minQ > 1 then
            table.sort(others, function(a, b) return a > b end)      -- higher tier first (protect quality)
        else
            table.sort(others, function(a, b)                         -- quality does not matter: cheapest first
                local pa = Price(reagents[a].itemID) or math.huge
                local pb = Price(reagents[b].itemID) or math.huge
                if pa ~= pb then return pa < pb end
                return a < b
            end)
        end
        for _, t in ipairs(others) do tierOrder[#tierOrder + 1] = t end
        local take, buy, remaining = {}, {}, qty
        for _, t in ipairs(tierOrder) do
            if remaining <= 0 then break end
            local have = stock[reagents[t].itemID]
            if have == nil then have = Available(reagents[t].itemID) end
            local use = math.min(have, remaining)
            if use > 0 then take[t] = use; remaining = remaining - use end
            stock[reagents[t].itemID] = have - use
        end
        if remaining > 0 then
            local t = tierOrder[1] or tier
            take[t] = (take[t] or 0) + remaining
            buy[t] = (buy[t] or 0) + remaining
        end
        for t = 1, #reagents do
            if take[t] and take[t] > 0 then
                entries[#entries + 1] = { rg = reagents[t], qty = take[t], buyQty = buy[t] or 0 }
            end
        end
        return entries
    end

    local function buildOp(choice, useConc)
        local infos = {}
        Append(infos, customerOp)
        Append(infos, crafterOpExtras)
        local cost, purchaseCost = baseCost, 0
        local missingPrice = unk
        local stock = {}
        for _, m in ipairs(fixedMats) do
            local missing = TakeFromStock(stock, m.itemID, m.need)
            if missing > 0 then
                local p = Price(m.itemID)
                if p then purchaseCost = purchaseCost + p * missing else missingPrice = true end
            end
        end
        for i, slot in ipairs(crafterSlots) do
            for _, a in ipairs(AllocateSlot(slot, choice[i] or 1, slot.quantityRequired or 0, stock)) do
                local info = ReagentInfo(a.rg, a.qty, slot.dataSlotIndex)
                if info then infos[#infos + 1] = info end
                if a.rg.itemID then
                    local p = Price(a.rg.itemID)
                    if p then cost = cost + p * a.qty else missingPrice = true end
                    if p then purchaseCost = purchaseCost + p * a.buyQty elseif a.buyQty > 0 then missingPrice = true end
                end
            end
        end
        local op = OperationInfo(order.spellID, infos, order.orderID, useConc, isRecraft)
        return OperationQuality(op), op, cost, purchaseCost, missingPrice, infos
    end

    local n = #crafterSlots

    -- tier you own in sufficient quantity (cheapest of the owned ones); otherwise the cheapest from the auction house
    local function PickTier(slot)
        local qty = slot.quantityRequired or 0
        local ownedTier, ownedPrice, cheapTier, cheapPrice
        for t, rg in ipairs(slot.reagents or {}) do
            if rg.itemID then
                local p = Price(rg.itemID) or math.huge
                if Available(rg.itemID) >= qty and (not ownedTier or p < ownedPrice) then
                    ownedTier, ownedPrice = t, p
                end
                if not cheapTier or p < cheapPrice then cheapTier, cheapPrice = t, p end
            end
        end
        return ownedTier or cheapTier or 1
    end

    local choice = {}
    for i = 1, n do choice[i] = (minQ > 1) and 1 or PickTier(crafterSlots[i]) end
    local best = nil

    -- Minimize the AH spend after current stock is used; break ties by full market value.
    local function consider(useConc)
        local quality, op, cost, purchaseCost, missingPrice, infos = buildOp(choice, useConc)
        if not quality and minQ > 1 then return end
        local reached = minQ <= 1 or (quality and quality >= minQ)
        if minQ > 1 and not reached then return end
        if useConc and not CanAffordConcentration(op) then return end
        local better = not best
        if best then
            if missingPrice ~= best.unk then
                better = not missingPrice
            elseif purchaseCost < best.purchaseCost then
                better = true
            elseif purchaseCost == best.purchaseCost and cost < best.cost then
                better = true
            elseif purchaseCost == best.purchaseCost and cost == best.cost and best.conc and not useConc then
                better = true
            end
        end
        if better then
            best = {
                choice = CopyList(choice), quality = quality, cost = cost, purchaseCost = purchaseCost, op = op,
                conc = useConc, unk = missingPrice, operationInfos = infos,
            }
        end
    end

    local function rec(i, useConc)
        if i > n then
            consider(useConc)
            return
        end
        local maxTier = math.min(3, #(crafterSlots[i].reagents or {}))
        if maxTier < 1 then maxTier = 1 end
        for tier = 1, maxTier do
            choice[i] = tier
            rec(i + 1, useConc)
        end
    end

    local concMode = concModeOverride or ConcMode()
    local combinationCount = 1
    for _, slot in ipairs(crafterSlots) do
        combinationCount = combinationCount * math.max(1, math.min(3, #(slot.reagents or {})))
    end
    if minQ <= 1 then
        consider(false)
    elseif combinationCount <= 81 then
        if concMode == "prefer" or concMode == "concentration" then
            rec(1, true)
            if concMode == "prefer" and not best then rec(1, false) end
        else
            rec(1, false)
        end
    else
        for i = 1, n do choice[i] = math.min(3, #(crafterSlots[i].reagents or {})) end
        if concMode == "prefer" or concMode == "concentration" then
            consider(true)
            if concMode == "prefer" and not best then consider(false) end
        else
            consider(false)
        end
    end

    if best and minQ > 1 then
        local guard = 0
        choice = CopyList(best.choice)
        while guard < 8 do
            guard = guard + 1
            local improved = false
            for i = 1, n do
                if choice[i] > 1 then
                    choice[i] = choice[i] - 1
                    local quality, op, cost, purchaseCost, missingPrice, infos = buildOp(choice, best.conc)
                    local reached = minQ <= 1 or (quality and quality >= minQ)
                    local affordable = (not best.conc) or CanAffordConcentration(op)
                    local better
                    if missingPrice ~= best.unk then
                        better = not missingPrice
                    else
                        better = (purchaseCost < best.purchaseCost)
                            or (purchaseCost == best.purchaseCost and cost < best.cost)
                    end
                    if reached and affordable and better then
                        best = {
                            choice = CopyList(choice), quality = quality, cost = cost,
                            purchaseCost = purchaseCost, op = op,
                            conc = best.conc, unk = missingPrice, operationInfos = infos,
                        }
                        improved = true
                        break
                    else
                        choice[i] = choice[i] + 1
                    end
                end
            end
            if not improved then break end
        end
    end

    if best and minQ > 1 then
        local function MixCount(quantity, tiers)
            local count = 1
            for i = 1, tiers - 1 do count = count * (quantity + i) / i end
            return math.floor(count + 0.5)
        end
        local function VisitMixes(quantity, tiers, visit)
            local mix = {}
            local function walk(tier, remaining)
                if tier == tiers then
                    mix[tier] = remaining
                    return visit(CopyList(mix)) ~= false
                end
                for amount = 0, remaining do
                    mix[tier] = amount
                    if not walk(tier + 1, remaining - amount) then return false end
                end
                return true
            end
            walk(1, quantity)
        end
        local function BetterMix(purchaseCost, cost, missingPrice, current)
            if missingPrice ~= current.unk then return not missingPrice end
            return purchaseCost < current.purchaseCost
                or (purchaseCost == current.purchaseCost and cost < current.cost)
        end

        -- Check affordable mixed-tier purchases too, with a queue-plan-wide budget.
        -- Older recipes can have many possible splits. Sample across each slot's
        -- full range so the budget doesn't spend all its checks on one end.
        -- The pure-tier search above has already found the safe quality baseline.
        local maxMixesPerSlot = 500
        local maxMixChecks = 24
        local mixChecksRemaining = maxMixChecks
        for _ = 1, 2 do
            if mixChecksRemaining <= 0 then break end
            local eligibleSlots = 0
            for _, slot in ipairs(crafterSlots) do
                local quantity = slot.quantityRequired or 0
                local tiers = math.min(3, #(slot.reagents or {}))
                if quantity > 0 and tiers > 1 and MixCount(quantity, tiers) <= maxMixesPerSlot then
                    eligibleSlots = eligibleSlots + 1
                end
            end
            local slotsRemaining = eligibleSlots
            local improved = false
            for i, slot in ipairs(crafterSlots) do
                local quantity = slot.quantityRequired or 0
                local tiers = math.min(3, #(slot.reagents or {}))
                local mixCount = quantity > 0 and tiers > 1 and MixCount(quantity, tiers) or 0
                if mixCount > 0 and mixCount <= maxMixesPerSlot then
                    if mixChecksRemaining <= 0 then break end
                    local slotBudget = math.min(mixCount, math.ceil(mixChecksRemaining / math.max(1, slotsRemaining)))
                    local slotChecks = 0
                    local mixIndex, nextSampleIndex = 0, 1
                    local slotBest = best
                    VisitMixes(quantity, tiers, function(mix)
                        mixIndex = mixIndex + 1
                        if mixIndex ~= nextSampleIndex then return true end
                        if slotChecks >= slotBudget or mixChecksRemaining <= 0 then return false end
                        slotChecks = slotChecks + 1
                        mixChecksRemaining = mixChecksRemaining - 1
                        local trial = CopyList(slotBest.choice)
                        trial[i] = mix
                        local quality, op, cost, purchaseCost, missingPrice, infos = buildOp(trial, slotBest.conc)
                        local reached = quality and quality >= minQ
                        local affordable = (not slotBest.conc) or CanAffordConcentration(op)
                        if reached and affordable and BetterMix(purchaseCost, cost, missingPrice, slotBest) then
                            slotBest = {
                                choice = trial, quality = quality, cost = cost,
                                purchaseCost = purchaseCost, op = op,
                                conc = slotBest.conc, unk = missingPrice, operationInfos = infos,
                            }
                        end
                        if slotChecks >= slotBudget or mixChecksRemaining <= 0 then return false end
                        nextSampleIndex = math.floor(slotChecks * (mixCount - 1) / math.max(1, slotBudget - 1)) + 1
                        return true
                    end)
                    slotsRemaining = slotsRemaining - 1
                    if slotBest ~= best then
                        best = slotBest
                        improved = true
                    end
                end
            end
            if not improved then break end
        end
    end

    local reachQ, reachQc, useConcentration, qualityOK, qualityKnown, cost, purchaseCost, unknownPrice, operationInfos, op, concentrationCost, concentrationCurrencyID
    if not best then
        for i = 1, n do choice[i] = PickTier(crafterSlots[i]) end
        local q, op0, cost0, purchaseCost0, miss0, infos = buildOp(choice, false)
        local qC, concentrationOp
        if minQ > 1 then qC, concentrationOp = buildOp(choice, true) else qC = q end
        reachQ, reachQc = q, qC
        useConcentration = false
        qualityKnown = minQ <= 1 or q ~= nil
        qualityOK = minQ <= 1 or (q ~= nil and q >= minQ)
        cost, purchaseCost, unknownPrice = cost0, purchaseCost0, miss0
        operationInfos = infos
        op = op0
        concentrationCost = concentrationOp and tonumber(concentrationOp.concentrationCost) or 0
        concentrationCurrencyID = concentrationOp and concentrationOp.concentrationCurrencyID
    else
        local without = best.conc and select(1, buildOp(best.choice, false)) or best.quality
        local with, concentrationOp
        if best.conc then
            with, concentrationOp = best.quality, best.op
        elseif minQ > 1 then
            with, concentrationOp = buildOp(best.choice, true)
        else
            with = best.quality
        end
        reachQ, reachQc = without, with
        useConcentration = best.conc and true or false
        qualityKnown = true
        qualityOK = minQ <= 1 or (best.quality ~= nil and best.quality >= minQ)
        cost, purchaseCost, unknownPrice = best.cost, best.purchaseCost, best.unk
        operationInfos = best.operationInfos
        op = best.op
        concentrationCost = concentrationOp and tonumber(concentrationOp.concentrationCost) or 0
        concentrationCurrencyID = concentrationOp and concentrationOp.concentrationCurrencyID
    end

    -- Finishing slots the crafter may fill; the reagents are assigned across the queue in RebuildNow.
    local finishingSlots = {}
    if not isRecraft then
        for _, slot in ipairs(schematic and schematic.reagentSlotSchematics or {}) do
            if SlotKind(slot) == "finishing" and not SlotIsCustomer(slot, supplied, false)
                and not FinishingSlotLocked(slot, order.spellID) then
                local qty = slot.quantityRequired or 1
                if qty <= 0 then qty = 1 end
                local accepted, candidates = {}, {}
                for _, rg in ipairs(slot.reagents or {}) do
                    if rg.itemID then accepted[rg.itemID] = rg end
                end
                for _, reagent in ipairs(FINISHING_REAGENTS) do
                    if accepted[reagent.itemID] then
                        priceIDs[#priceIDs + 1] = reagent.itemID
                        candidates[#candidates + 1] = { itemID = reagent.itemID, ingenuity = reagent.ingenuity, rg = accepted[reagent.itemID] }
                    end
                end
                if #candidates > 0 then
                    finishingSlots[#finishingSlots + 1] = { dataSlotIndex = slot.dataSlotIndex, qty = qty, candidates = candidates }
                end
            end
        end
    end

    -- Market value of the basic reagents the craft consumes, the patron's included: a Resourcefulness proc
    -- returns saved reagents to the crafter whoever supplied them.
    local reagentValue = cost
    for _, entry in ipairs(order.reagents or {}) do
        if entry.isBasicReagent ~= false then
            local itemID = DescribeReagent(entry)
            local quantity = tonumber(entry.reagentInfo and entry.reagentInfo.quantity) or tonumber(entry.quantity) or 0
            if itemID and quantity > 0 then
                priceIDs[#priceIDs + 1] = itemID
                local p = Price(itemID)
                if p then reagentValue = reagentValue + p * quantity end
            end
        end
    end

    -- Keep the exact allocation that produced the quoted quality and concentration cost.
    -- CraftRecipe takes only the crafter's entries. Fixed materials already include required extras.
    local craftInfos, needByID = {}, {}
    for _, m in ipairs(fixedMats) do
        needByID[m.itemID] = (needByID[m.itemID] or 0) + m.need
    end
    local fixedEntryCount = #customerOp + #crafterOpExtras
    for i = #customerOp + 1, #operationInfos do
        local info = operationInfos[i]
        craftInfos[#craftInfos + 1] = info
        local itemID = info.reagent.itemID
        if i > fixedEntryCount and itemID then
            needByID[itemID] = (needByID[itemID] or 0) + info.quantity
        end
    end
    local mats, need = {}, {}
    for itemID, qty in pairs(needByID) do
        local have = Available(itemID)
        mats[#mats + 1] = { itemID = itemID, need = qty, have = have }
        if qty > have then need[#need + 1] = { itemID = itemID, qty = qty - have } end
    end

    local recipeInfo = RecipeInfo(order.spellID)
    local learned = (not recipeInfo) or recipeInfo.learned ~= false
    local firstCraft = recipeInfo and recipeInfo.firstCraft and true or false

    local resolvedConcentrationCost = concentrationCost or 0
    if useConcentration and op then
        resolvedConcentrationCost = tonumber(op.concentrationCost) or resolvedConcentrationCost
    end
    return {
        need = need, cost = cost, purchaseCost = purchaseCost,
        craftInfos = craftInfos, operationInfos = operationInfos,
        unk = unknownPrice, mats = mats,
        minQ = minQ, reachQ = reachQ, reachQc = reachQc, useConcentration = useConcentration,
        qualityOK = qualityOK and learned, qualityKnown = qualityKnown, learned = learned, firstCraft = firstCraft,
        concentrationCost = resolvedConcentrationCost,
        concentrationCurrencyID = concentrationCurrencyID or (op and op.concentrationCurrencyID),
        priceIDs = priceIDs, isRecraft = isRecraft, finishingSlots = finishingSlots, reagentValue = reagentValue,
    }
end

local function RewardValue(order)
    local v = 0
    for _, rw in ipairs(order.npcOrderRewards or {}) do
        if rw.itemLink then
            local id = C_Item.GetItemInfoInstant(rw.itemLink)
            local count = tonumber(rw.count) or 1
            if id and not BAG_REWARDS[id] then
                local p = Price(id)
                if p then v = v + p * AH_CUT * count end
            end
        end
    end
    return v
end

local FIRST_CRAFT_ATLAS = "professions_icon_firsttimecraft"
local EXPIRY_ATLAS = "worldquest-icon-clock"
local NAME_BADGE_HEIGHT = 12
local EXPIRY_WARNING_SECONDS = 2 * 60 * 60

local SKILL_UP_BADGES = {
    [Enum.TradeskillRelativeDifficulty.Easy] = { atlas = "Professions-Icon-Skill-Low", tooltip = PROFESSIONS_SKILL_UP_EASY },
    [Enum.TradeskillRelativeDifficulty.Medium] = { atlas = "Professions-Icon-Skill-Medium", tooltip = PROFESSIONS_SKILL_UP_MEDIUM },
    [Enum.TradeskillRelativeDifficulty.Optimal] = { atlas = "Professions-Icon-Skill-High", tooltip = PROFESSIONS_SKILL_UP_OPTIMAL },
}

local function SkillUpInfo(spellID)
    local recipeInfo = C_TradeSkillUI.GetRecipeInfo(spellID)
    if not (recipeInfo and recipeInfo.learned and recipeInfo.canSkillUp) then return nil end
    local badge = SKILL_UP_BADGES[recipeInfo.relativeDifficulty]
    if not badge then return nil end
    return { atlas = badge.atlas, tooltip = badge.tooltip, difficulty = recipeInfo.relativeDifficulty, count = tonumber(recipeInfo.numSkillUps) or 0 }
end

local function OrderSecondsLeft(order)
    if not order or not order.expirationTime then return nil end
    return math.max(order.expirationTime - C_CraftingOrders.GetCraftingOrderTime(), 0)
end

local function OrderResults(order, firstCraft, profession)
    local results = {}
    for _, rw in ipairs(order.npcOrderRewards or {}) do
        if rw.itemLink then
            local id, _, _, _, icon = C_Item.GetItemInfoInstant(rw.itemLink)
            results[#results + 1] = { link = rw.itemLink, itemID = id, icon = icon, count = rw.count }
        elseif rw.currencyType then
            local ci = C_CurrencyInfo.GetCurrencyInfo(rw.currencyType)
            results[#results + 1] = { currencyID = rw.currencyType, icon = ci and ci.iconFileID, count = rw.count }
        end
    end
    if firstCraft and profession then
        local moxieID = MOXIE_BY_PROFESSION[profession]
        if moxieID then
            local already = false
            for _, r in ipairs(results) do
                if r.currencyID == moxieID then already = true break end
            end
            if not already then
                local ci = C_CurrencyInfo.GetCurrencyInfo(moxieID)
                results[#results + 1] = { currencyID = moxieID, icon = ci and ci.iconFileID, count = FIRST_CRAFT_MOXIE, firstCraft = true }
            end
        end
    end
    return results
end

local function PriceKey(ids)
    local parts, seen = {}, {}
    for _, id in ipairs(ids or {}) do
        if not seen[id] then
            seen[id] = true
            local p = Price(id)
            parts[#parts + 1] = tostring(id) .. "=" .. (p and tostring(math.floor(p)) or "?")
        end
    end
    table.sort(parts)
    return table.concat(parts, ",")
end

local function SupplyKey(order)
    local parts = {}
    for _, entry in ipairs(order.reagents or {}) do
        local itemID, currencyID = DescribeReagent(entry)
        parts[#parts + 1] = tostring(itemID or currencyID or "?")
    end
    table.sort(parts)
    return table.concat(parts, ",") .. "#" .. tostring(order.minQuality or 0) .. (order.isRecraft and "R" or "") .. ":" .. tostring(order.reagentState)
end

local function RefreshMatCounts(plan)
    for _, m in ipairs(plan.mats or {}) do
        m.have = ItemCount(m.itemID)
    end
    local need = {}
    for _, m in ipairs(plan.mats or {}) do
        local miss = math.max(0, m.need - m.have)
        if miss > 0 then need[#need + 1] = { itemID = m.itemID, qty = miss } end
    end
    plan.need = need
end

local function CountKey(ids)
    local parts, seen = {}, {}
    for _, id in ipairs(ids or {}) do
        if not seen[id] then
            seen[id] = true
            parts[#parts + 1] = id .. "=" .. ItemCount(id)
        end
    end
    table.sort(parts)
    return table.concat(parts, ",")
end

local function PreferQualityPlan(first, second)
    if not first then return second end
    if not second then return first end
    if first.qualityOK ~= second.qualityOK then
        return first.qualityOK and first or second
    end
    if first.unk ~= second.unk then
        return first.unk and second or first
    end
    if first.cost ~= second.cost then
        return first.cost < second.cost and first or second
    end
    if first.purchaseCost ~= second.purchaseCost then
        return first.purchaseCost < second.purchaseCost and first or second
    end
    -- Equal value: save concentration for personal orders.
    if first.useConcentration ~= second.useConcentration then
        return first.useConcentration and second or first
    end
    return first
end

local function InvolvesConcentration(plan)
    if not plan then return false end
    if plan.useConcentration or (tonumber(plan.concentrationCost) or 0) > 0 then return true end
    return plan.reachQc ~= nil and plan.reachQc ~= plan.reachQ
end

local function ConcentrationStillValid(cached, balance)
    if cached.concentrationBalance == balance then return true end
    return not (InvolvesConcentration(cached) or InvolvesConcentration(cached.concentrationPlan)
        or InvolvesConcentration(cached.noConcentrationPlan))
end

local function PlanFor(order)
    local key = SupplyKey(order)
    local concMode = ConcMode()
    local recipeInfo = RecipeInfo(order.spellID)
    local learned = (not recipeInfo) or recipeInfo.learned ~= false
    local firstCraft = recipeInfo and recipeInfo.firstCraft and true or false
    -- Recraft slot modifications can be revealed only after claim; don't reuse
    -- a pre-claim plan for them. Regular orders have all plan inputs in SupplyKey.
    local cacheSafe = not (order.isRecraft or order.outputItemGUID ~= nil)
    local cached = planCache[tostring(order.orderID)]
    local expansionID = ExpansionOf(order.spellID)
    local concentrationCurrencyID = ConcentrationCurrencyID(nil, expansionID)
    if not concentrationCurrencyID and cached then
        concentrationCurrencyID = cached.concentrationBalanceCurrencyID
    end
    local concentrationBalance = ConcentrationBalance(concentrationCurrencyID)
    if cacheSafe and cached and cached.key == key and cached.learned == learned
        and cached.firstCraft == firstCraft and cached.concMode == concMode
        and cached.concentrationBalanceCurrencyID == concentrationCurrencyID and ConcentrationStillValid(cached, concentrationBalance)
        and cached.priceKey == PriceKey(cached.priceIDs)
        and cached.countKey == CountKey(cached.priceIDs) then
        RefreshMatCounts(cached)
        if cached.concentrationPlan then RefreshMatCounts(cached.concentrationPlan) end
        if cached.noConcentrationPlan then RefreshMatCounts(cached.noConcentrationPlan) end
        return cached
    end
    local plan = Analyze(order)
    if concMode == "prefer" and (order.minQuality or 0) > 1 and plan.useConcentration then
        local concentrationPlan = plan
        local noConcentrationPlan = Analyze(order, nil, "off")
        plan = PreferQualityPlan(concentrationPlan, noConcentrationPlan)
        if plan == concentrationPlan then
            plan.noConcentrationPlan = noConcentrationPlan
        else
            plan.concentrationPlan = concentrationPlan
        end
        local trackedPriceIDs = {}
        Append(trackedPriceIDs, concentrationPlan.priceIDs or {})
        Append(trackedPriceIDs, noConcentrationPlan.priceIDs or {})
        plan.priceIDs = trackedPriceIDs
    end
    plan.key = key
    plan.concMode = concMode
    plan.concentrationBalanceCurrencyID = concentrationCurrencyID or plan.concentrationCurrencyID
    plan.concentrationBalance = ConcentrationBalance(plan.concentrationBalanceCurrencyID)
    plan.priceKey = PriceKey(plan.priceIDs)
    plan.countKey = CountKey(plan.priceIDs)
    -- Unknown Auctionator prices are safe to cache too: PriceKey above invalidates
    -- the plan as soon as a quote appears, while CountKey catches inventory changes.
    if cacheSafe and plan.qualityKnown then planCache[tostring(order.orderID)] = plan end
    return plan
end

-- Fill an order's finishing slots from the shared stock. take(itemID, qty) returns the remaining count and,
-- with qty > 0, consumes it. Each reagent must keep the required quality and the concentration affordable.
local function AssignFinishing(e, take)
    e.finishing = {}
    if not FinishingEnabled() then return end
    local minQ = e.minQ or 1
    for _, slot in ipairs(e.finishingSlots or {}) do
        local choice = FinishingChoice(e.order.orderID, slot.dataSlotIndex)
        local entry = { dataSlotIndex = slot.dataSlotIndex, candidates = {}, choice = choice }
        for _, candidate in ipairs(slot.candidates) do
            if ItemCount(candidate.itemID) >= slot.qty then
                entry.candidates[#entry.candidates + 1] = candidate.itemID
                local wanted
                if choice == nil then
                    wanted = (not candidate.ingenuity or e.useConcentration) and take(candidate.itemID, 0) >= slot.qty
                else
                    wanted = choice == candidate.itemID
                end
                local info = wanted and not entry.itemID and ReagentInfo(candidate.rg, slot.qty, slot.dataSlotIndex)
                if info then
                    local fits, trialOp = true, nil
                    if minQ > 1 then
                        local trial = CopyList(e.operationInfos or {})
                        trial[#trial + 1] = info
                        trialOp = OperationInfo(e.order.spellID, trial, e.order.orderID, e.useConcentration, e.isRecraft)
                        local quality = OperationQuality(trialOp)
                        fits = quality ~= nil and quality >= minQ
                        if fits and e.useConcentration then fits = CanAffordConcentration(trialOp) end
                    end
                    if fits then
                        entry.itemID = candidate.itemID
                        take(candidate.itemID, slot.qty)
                        e.operationInfos = CopyList(e.operationInfos or {})
                        e.operationInfos[#e.operationInfos + 1] = info
                        e.craftInfos = CopyList(e.craftInfos or {})
                        e.craftInfos[#e.craftInfos + 1] = info
                        e.mats = CopyList(e.mats or {})
                        e.mats[#e.mats + 1] = {
                            itemID = candidate.itemID, need = slot.qty, have = ItemCount(candidate.itemID), finishing = true,
                        }
                        if trialOp and e.useConcentration and trialOp.concentrationCost then
                            e.concentrationCost = trialOp.concentrationCost
                        end
                    else
                        entry.skipped = true
                    end
                end
            end
        end
        if #entry.candidates > 0 then e.finishing[#e.finishing + 1] = entry end
    end
end

local function CanCraftNow(e)
    if e.excluded or e.learned == false or e.qualityOK == false or e.qualityKnown == false then return false end
    for _, m in ipairs(e.mats or {}) do
        if (m.have or 0) < (m.need or 0) then return false end
    end
    return true
end

local Rebuild
local SORT_COLUMNS = {
    name = { descending = false, value = function(e) return (e.name or ""):lower() end },
    patron = { descending = false, value = function(e) return (e.patron or ""):lower() end },
    commission = { descending = true, value = function(e) return tonumber(e.commission) end },
    rewards = { descending = true, value = function(e) return tonumber(e.reward) end },
    profit = { descending = true, value = function(e) return tonumber(e.profit) end },
    use = { descending = true, value = function(e) return e.excluded and 0 or 1 end },
    cost = { descending = false, value = function(e) return tonumber(e.cost) end },
    materials = { descending = false, value = function(e)
        local missing = 0
        for _, material in ipairs(e.mats or {}) do
            missing = missing + math.max(0, (material.need or 0) - (material.have or 0))
        end
        return missing
    end },
    quality = { descending = false, value = function(e) return tonumber(e.minQ) end },
    concentration = { descending = false, value = function(e)
        return tonumber(e.useConcentration and e.concentrationCost or e.concentrationOptionCost or e.concentrationCost)
    end },
}

local function SortsBefore(a, b)
    local db = DB()
    local getValue = SORT_COLUMNS[db.orderSortColumn].value
    local av, bv = getValue(a), getValue(b)
    if av ~= bv then
        if av == nil then return false end
        if bv == nil then return true end
        if db.orderSortDescending then return av > bv end
        return av < bv
    end
    if (a.unk == true) ~= (b.unk == true) then return not a.unk end
    local an, bn = (a.name or ""):lower(), (b.name or ""):lower()
    if an ~= bn then return an < bn end
    return tostring(a.order.orderID) < tostring(b.order.orderID)
end

local function SortOrders()
    local db = DB()
    local column = db.orderSortColumn
    if not SORT_COLUMNS[column] then
        column = "profit"
        db.orderSortColumn = column
    end
    if type(db.orderSortDescending) ~= "boolean" then
        db.orderSortDescending = SORT_COLUMNS[column].descending
    end

    local pinnedEntry
    local claimed = GetClaimed()
    local pinnedOrderID = claimed and claimed.orderID
        or (pendingCraft and pendingCraft.order and pendingCraft.order.orderID)
    if pinnedOrderID and db.pinnedClaimedOrderID == tostring(pinnedOrderID) then
        for i = #orders, 1, -1 do
            if SameID(orders[i].order.orderID, pinnedOrderID) then
                pinnedEntry = table.remove(orders, i)
                break
            end
        end
    elseif db.pinnedClaimedOrderID
        and not (pendingCraft and db.pinnedClaimedOrderID == tostring(pendingCraft.order.orderID)) then
        db.pinnedClaimedOrderID = nil
        db.pinnedClaimedOrderPosition = nil
    end

    table.sort(orders, function(a, b)
        if a.expansionRank ~= b.expansionRank then return a.expansionRank < b.expansionRank end
        return SortsBefore(a, b)
    end)

    if pinnedEntry then
        local position = math.floor(tonumber(db.pinnedClaimedOrderPosition) or 1)
        -- Stay inside the section of its expansion.
        local first, last = 1, 1
        for _, e in ipairs(orders) do
            if e.expansionRank < pinnedEntry.expansionRank then first = first + 1 end
            if e.expansionRank <= pinnedEntry.expansionRank then last = last + 1 end
        end
        position = math.max(first, math.min(position, last))
        table.insert(orders, position, pinnedEntry)
    end
end

local function RebuildNow()
    local claimedNow = GetClaimed()
    local pinnedOrderID = claimedNow and claimedNow.orderID
        or (pendingCraft and pendingCraft.order and pendingCraft.order.orderID)
    local previousClaimedPosition
    if pinnedOrderID then
        for i, e in ipairs(orders) do
            if SameID(e.order.orderID, pinnedOrderID) then
                previousClaimedPosition = i
                break
            end
        end
        local db = DB()
        local claimedID = tostring(pinnedOrderID)
        if db.pinnedClaimedOrderID ~= claimedID then
            db.pinnedClaimedOrderID = claimedID
            db.pinnedClaimedOrderPosition = previousClaimedPosition or 1
        elseif type(db.pinnedClaimedOrderPosition) ~= "number" then
            db.pinnedClaimedOrderPosition = previousClaimedPosition or 1
        end
    else
        DB().pinnedClaimedOrderID = nil
        DB().pinnedClaimedOrderPosition = nil
    end
    wipe(orders)
    local profession = PQ.profession or CurrentProfession()
    local source = PQ.fetched
    if not source then source = C_CraftingOrders.GetCrafterOrders() or {} end
    local list = {}
    local seen = {}
    for _, o in ipairs(source) do
        if claimedNow and SameID(o.orderID, claimedNow.orderID) then o = claimedNow end
        if o.orderID and not seen[tostring(o.orderID)] then
            seen[tostring(o.orderID)] = true
            list[#list + 1] = o
        end
    end
    if claimedNow and claimedNow.orderID and not seen[tostring(claimedNow.orderID)] then
        if claimedNow.orderType == nil or claimedNow.orderType == Enum.CraftingOrderType.Npc then
            list[#list + 1] = claimedNow
        end
    end

    local expansionRanks = {}
    if ShowsAllExpansions() and C_TradeSkillUI.GetChildProfessionInfos then
        for i, info in ipairs(C_TradeSkillUI.GetChildProfessionInfos() or {}) do expansionRanks[info.professionID] = i end
    end

    for _, o in ipairs(list) do
        if (o.orderType == nil or o.orderType == Enum.CraftingOrderType.Npc)
            and not done[tostring(o.orderID)] then
            local plan = PlanFor(o)
            local commission = (tonumber(o.tipAmount) or 0) - (tonumber(o.consortiumCut) or 0)
            local reward = RewardValue(o)
            local rewardUnk = RewardPriceUnknown(o)
            local out = C_TradeSkillUI.GetRecipeOutputItemData(o.spellID)
            local name = (out and out.itemID and ItemName(out.itemID))
                or (C_Spell.GetSpellName(o.spellID)) or ("Recipe " .. tostring(o.spellID))
            local outputItemID = out and out.itemID
            local expansionID, expansionName = ExpansionOf(o.spellID)
            orders[#orders + 1] = {
                expansionID = expansionID, expansionName = expansionName,
                expansionRank = expansionRanks[expansionID or 0] or 0,
                order = o, name = name, patron = o.customerName or "?",
                outputItemID = outputItemID, outputLink = out and out.hyperlink,
                outputIcon = (out and out.icon) or (outputItemID and C_Item.GetItemIconByID(outputItemID)),
                commission = commission, reward = reward, cost = plan.cost, purchaseCost = plan.purchaseCost,
                profit = commission + reward - plan.cost,
                need = plan.need, craftInfos = plan.craftInfos, operationInfos = plan.operationInfos, unk = plan.unk or rewardUnk,
                materialUnk = plan.unk, rewardUnk = rewardUnk, mats = plan.mats,
                minQ = plan.minQ > 0 and plan.minQ or (o.minQuality or 1),
                results = OrderResults(o, false, profession),
                reachQ = plan.reachQ, reachQc = plan.reachQc,
                useConcentration = plan.useConcentration, qualityOK = plan.qualityOK,
                qualityKnown = plan.qualityKnown,
                learned = plan.learned, concentrationCost = plan.concentrationCost,
                concentrationCurrencyID = ConcentrationCurrencyID(plan.concentrationCurrencyID, expansionID),
                concentrationPlan = plan.concentrationPlan,
                noConcentrationPlan = plan.noConcentrationPlan,
                isRecraft = plan.isRecraft, finishingSlots = plan.finishingSlots, reagentValue = plan.reagentValue,
                excluded = IsOrderExcluded(o.orderID, commission + reward - plan.cost, plan.learned),
                firstCraftAvailable = plan.firstCraft,
                skillUp = SkillUpInfo(o.spellID),
            }
        end
    end
    -- Show first-craft Moxie once per recipe, not once per queued order.
    local firstCraftCandidates = {}
    for _, e in ipairs(orders) do
        if e.firstCraftAvailable and e.learned ~= false then
            local key = tostring(e.order.spellID)
            local current = firstCraftCandidates[key]
            if not current or (current.excluded and not e.excluded)
                or (current.excluded == e.excluded and e.profit > current.profit) then
                firstCraftCandidates[key] = e
            end
        end
    end
    for _, e in pairs(firstCraftCandidates) do
        e.firstCraft = true
        e.results = OrderResults(e.order, true, profession)
    end
    for _, e in ipairs(orders) do
        e.excluded = IsOrderExcluded(e.order.orderID, e.profit, e.learned)
        e.firstCraftAvailable = nil
    end
    for _, e in ipairs(orders) do
        e.priceAge, e.priceAgeUnknown, e.stalePrice, e.materialPriceApprox, e.rewardPriceApprox = PriceConfidence(e.order, e.mats)
        e.priceApprox = e.materialPriceApprox or e.rewardPriceApprox
    end

    -- Treat the concentration of each expansion as a budget of its own and prioritize the most
    -- valuable concentration uses while honoring the selected Prefer / Off mode.
    local concMode = ConcMode()
    local concentrationCandidates = {}
    local concentrationPools = {}
    local function PoolOf(e)
        local key = e.concentrationCurrencyID or 0
        local pool = concentrationPools[key]
        if not pool then
            local balance = key ~= 0 and ConcentrationBalance(key) or math.huge
            pool = { planned = balance, remaining = balance, approx = false, lowestSelectedRate = math.huge, highestUnfundedRate = 0 }
            concentrationPools[key] = pool
        end
        return pool
    end
    for _, e in ipairs(orders) do
        e.wantConcentration = false
        e.concentrationSelected = false
        e.concentrationReserved = false
        e.concentrationOptionCost = nil
        e.plannedConcentrationProfit = nil
        local exclusionOverride = ExclusionOverride(e.order.orderID)
        local manuallyExcluded = exclusionOverride == true
        if concMode ~= "off" and e.learned ~= false and not manuallyExcluded and e.minQ > 1 then
            local currentPlan = {
                qualityOK = e.qualityOK, unk = e.materialUnk, cost = e.cost, purchaseCost = e.purchaseCost,
                useConcentration = e.useConcentration, concentrationCost = e.concentrationCost,
                concentrationCurrencyID = e.concentrationCurrencyID,
            }
            local noConc, withConc
            if e.useConcentration then
                withConc = currentPlan
                noConc = e.noConcentrationPlan or Analyze(e.order, nil, "off")
            else
                noConc = currentPlan
                withConc = e.concentrationPlan or Analyze(e.order, nil, "concentration")
            end
            if withConc and withConc.qualityOK and withConc.useConcentration then
                e.concentrationCurrencyID = e.concentrationCurrencyID or withConc.concentrationCurrencyID
                local mandatory = not noConc.qualityOK
                local cost = tonumber(withConc.concentrationCost) or 0
                local benefit
                if mandatory then
                    benefit = e.commission + e.reward - withConc.cost
                else
                    -- If the order already meets quality without concentration,
                    -- only the material-cost savings are a benefit of spending it.
                    benefit = noConc.cost - withConc.cost
                end
                e.concentrationOptionCost = cost
                e.concentrationMandatory = mandatory
                e.concentrationBenefit = benefit
                local _, noAgeUnknown, noStale = PriceConfidence(e.order, noConc.mats)
                local _, withAgeUnknown, withStale = PriceConfidence(e.order, withConc.mats)
                local uncertain = e.unk or noConc.unk or withConc.unk
                    or noAgeUnknown or noStale or withAgeUnknown or withStale
                local canRank = concMode == "prefer"
                local optionalSavingsKnown = not noConc.unk and not withConc.unk
                local projectedProfit = e.commission + e.reward - withConc.cost
                local hiddenByProfit = DB().hideNonProfitable ~= false
                    and exclusionOverride == nil and projectedProfit < 0
                if canRank and not hiddenByProfit
                    and (mandatory or (optionalSavingsKnown and benefit > 0)) then
                    local rate = cost > 0 and benefit / cost or math.huge
                    concentrationCandidates[#concentrationCandidates + 1] = {
                        entry = e, mandatory = mandatory, cost = cost,
                        benefit = benefit, rate = rate, uncertain = uncertain,
                        projectedProfit = projectedProfit,
                    }
                end
            end
        end
    end

    table.sort(concentrationCandidates, function(a, b)
        if a.rate ~= b.rate then return a.rate > b.rate end
        if a.projectedProfit ~= b.projectedProfit then return a.projectedProfit > b.projectedProfit end
        return tostring(a.entry.order.orderID) < tostring(b.entry.order.orderID)
    end)
    for _, candidate in ipairs(concentrationCandidates) do
        local pool = PoolOf(candidate.entry)
        if candidate.uncertain then pool.approx = true end
        if candidate.cost <= pool.planned then
            candidate.entry.wantConcentration = true
            candidate.entry.concentrationSelected = true
            candidate.entry.plannedConcentrationProfit = candidate.projectedProfit
            pool.planned = pool.planned - candidate.cost
            pool.lowestSelectedRate = math.min(pool.lowestSelectedRate, candidate.rate)
        else
            candidate.entry.concentrationReserved = true
            pool.highestUnfundedRate = math.max(pool.highestUnfundedRate, candidate.rate)
        end
    end
    for _, e in ipairs(orders) do
        local pool = PoolOf(e)
        e.concentrationShadowValue = math.min(pool.highestUnfundedRate, pool.lowestSelectedRate)
        e.concentrationShadowApprox = pool.approx
    end

    -- Reserve shared bag stock for priced, higher-profit included orders first.
    -- Re-analyze an order only when an earlier order consumed one of the
    -- materials in its plan; unaffected orders can keep their cached analysis.
    local planning, queuedNeed = {}, {}
    local concentrationPlanChanged = false
    for _, e in ipairs(orders) do
        if (not e.excluded or e.wantConcentration) and (e.qualityOK ~= false or e.wantConcentration) then
            planning[#planning + 1] = e
            if e.useConcentration ~= e.wantConcentration then concentrationPlanChanged = true end
            for _, m in ipairs(RegularMats(e.mats)) do
                queuedNeed[m.itemID] = (queuedNeed[m.itemID] or 0) + m.need
            end
        end
    end
    local hasSharedDemand = false
    for itemID, qty in pairs(queuedNeed) do
        if qty > ItemCount(itemID) then hasSharedDemand = true; break end
    end
    if hasSharedDemand or concentrationPlanChanged then
        table.sort(planning, function(a, b)
            if a.unk ~= b.unk then return not a.unk end
            if a.priceApprox ~= b.priceApprox then return not a.priceApprox end
            local aProfit = a.wantConcentration and (a.plannedConcentrationProfit or a.profit) or a.profit
            local bProfit = b.wantConcentration and (b.plannedConcentrationProfit or b.profit) or b.profit
            if aProfit ~= bProfit then return aProfit > bProfit end
            if a.purchaseCost ~= b.purchaseCost then return a.purchaseCost > b.purchaseCost end
            return tostring(a.order.orderID) < tostring(b.order.orderID)
        end)
        local sharedStock = {}

        local function ApplyQueuePlan(e, plan)
            e.cost, e.purchaseCost, e.materialUnk = plan.cost, plan.purchaseCost, plan.unk
            e.unk = e.materialUnk or e.rewardUnk
            e.profit = e.commission + e.reward - plan.cost
            e.need, e.mats, e.craftInfos = plan.need, plan.mats, plan.craftInfos
            e.operationInfos = plan.operationInfos
            e.minQ = plan.minQ > 0 and plan.minQ or (e.order.minQuality or 1)
            e.reachQ, e.reachQc = plan.reachQ, plan.reachQc
            e.useConcentration, e.qualityOK = plan.useConcentration, plan.qualityOK
            e.qualityKnown, e.learned = plan.qualityKnown, plan.learned
            e.concentrationCost = plan.concentrationCost
            e.concentrationCurrencyID = plan.concentrationCurrencyID or e.concentrationCurrencyID
            e.isRecraft = plan.isRecraft
            e.finishingSlots, e.reagentValue = plan.finishingSlots, plan.reagentValue
            e.priceAge, e.priceAgeUnknown, e.stalePrice, e.materialPriceApprox, e.rewardPriceApprox = PriceConfidence(e.order, e.mats)
            e.priceApprox = e.materialPriceApprox or e.rewardPriceApprox
        end

        for _, e in ipairs(planning) do
            local stockAffected = false
            for _, m in ipairs(RegularMats(e.mats)) do
                if sharedStock[m.itemID] == nil then sharedStock[m.itemID] = ItemCount(m.itemID) end
                if sharedStock[m.itemID] < m.have then stockAffected = true end
            end
            local modeChanged = e.useConcentration ~= e.wantConcentration
            local plan
            if modeChanged or stockAffected then
                plan = Analyze(e.order, sharedStock, e.wantConcentration and "concentration" or "off")
            end

            if e.wantConcentration then
                local wouldUse, cost
                if plan then
                    wouldUse, cost = plan.useConcentration, plan.concentrationCost or 0
                else
                    wouldUse, cost = e.useConcentration, e.concentrationCost or 0
                end
                local pool = PoolOf(e)
                if not wouldUse or cost > pool.remaining then
                    e.concentrationReserved = true
                    e.concentrationSelected = false
                    e.wantConcentration = false
                    plan = Analyze(e.order, sharedStock, "off")
                else
                    pool.remaining = pool.remaining - cost
                    e.concentrationSelected = true
                end
            end

            if plan then ApplyQueuePlan(e, plan) end

            if e.qualityOK ~= false then
                for _, m in ipairs(RegularMats(e.mats)) do
                    if sharedStock[m.itemID] == nil then sharedStock[m.itemID] = ItemCount(m.itemID) end
                    sharedStock[m.itemID] = math.max(0, sharedStock[m.itemID] - m.need)
                end
            end
        end
    end

    -- Finishing reagents go to the orders that can be crafted now first, then by the value of the reagents
    -- they consume, since Resourcefulness saves a share of exactly those.
    local finishingStock = {}
    local function TakeFinishing(itemID, qty)
        if finishingStock[itemID] == nil then finishingStock[itemID] = ItemCount(itemID) end
        if qty > 0 then finishingStock[itemID] = math.max(0, finishingStock[itemID] - qty) end
        return finishingStock[itemID]
    end
    local finishingOrder = {}
    for _, e in ipairs(orders) do
        e.excluded = IsOrderExcluded(e.order.orderID, e.commission + e.reward - e.cost, e.learned)
        e.canCraftNow = CanCraftNow(e)
        finishingOrder[#finishingOrder + 1] = e
    end
    table.sort(finishingOrder, function(a, b)
        if a.canCraftNow ~= b.canCraftNow then return a.canCraftNow end
        local av, bv = tonumber(a.reagentValue) or 0, tonumber(b.reagentValue) or 0
        if av ~= bv then return av > bv end
        return tostring(a.order.orderID) < tostring(b.order.orderID)
    end)
    for _, e in ipairs(finishingOrder) do AssignFinishing(e, TakeFinishing) end

    for _, e in ipairs(orders) do
        e.marketProfit = e.commission + e.reward - e.cost
        e.profit = e.marketProfit
        e.excluded = IsOrderExcluded(e.order.orderID, e.profit, e.learned)
        e.concentrationOpportunityCost = 0
        e.concentrationNetGain = nil
        local concentrationCost = e.useConcentration and e.concentrationCost
            or e.concentrationOptionCost
        if not e.excluded and e.concentrationSelected and concentrationCost and e.concentrationBenefit then
            e.concentrationOpportunityCost = concentrationCost * e.concentrationShadowValue
            e.concentrationNetGain = e.concentrationBenefit - e.concentrationOpportunityCost
        end
    end

    -- Keep the claimed order at its original queue position while the rest follows the selected column.
    SortOrders()
    PQ:Refresh()
end

Rebuild = function()
    if InCombatLockdown() then
        PQ.dirty = true
        return
    end
    -- Keep fast API lookups consistent for this one synchronous pass only.
    -- A later bag, price, or currency update gets a fresh cache.
    if rebuildCache then return RebuildNow() end
    rebuildCache = { prices = {}, priceAges = {}, itemCounts = {}, operations = {}, schematics = {}, recipeInfos = {} }
    xpcall(RebuildNow, geterrorhandler())
    rebuildCache = nil
end

local statesPending = false
local function ApplyStates()
    statesPending = false
    if not PQ:IsShown() then return end
    if InCombatLockdown() then
        PQ.dirty = true
        return
    end
    local claimed = GetClaimed()
    local cid = claimed and tostring(claimed.orderID) or false
    if cid ~= PQ.lastClaimedID then
        if cid then planCache[cid] = nil end
        if PQ.lastClaimedID then planCache[PQ.lastClaimedID] = nil end
        PQ.lastClaimedID = cid
        Rebuild()
        return
    end
    PQ:Refresh()
end

local function UpdateStates()
    if statesPending then return end
    statesPending = true
    C_Timer.After(0, ApplyStates)
end

-- The game returns the orders of the selected expansion. It is only switched for the moment of a request, and the
-- Blizzard page does not get to see it: refreshing that page from here would block clicks on bag items.
local function RestoreSkillLine()
    local away = PQ.awayLine
    if not away then return end
    PQ.awayLine = nil
    if SkillLineID() == away then C_TradeSkillUI.SetProfessionChildSkillLineID(PQ.homeLine) end
    local page = ProfessionsFrame.OrdersPage
    if page:IsVisible() then page:RegisterEvent("TRADE_SKILL_LIST_UPDATE") end
end

local function SelectSkillLine(id)
    RestoreSkillLine()
    local home = SkillLineID()
    if home == id then return end
    PQ.homeLine, PQ.awayLine = home, id
    ProfessionsFrame.OrdersPage:UnregisterEvent("TRADE_SKILL_LIST_UPDATE")
    C_TradeSkillUI.SetProfessionChildSkillLineID(id)
end

local function SendOrderRequest(offset, token)
    local prof = PQ.profession or CurrentProfession()
    if not prof then return end
    if activeCallback and activeCallback.Cancel then activeCallback:Cancel() end
    local cb = MakeCallback(function(result, _, _, expectMoreRows, respOffset)
        if token ~= requestToken then return end
        local page = C_CraftingOrders.GetCrafterOrders() or {}
        RestoreSkillLine()
        local okResult = Enum.CraftingOrderResult and Enum.CraftingOrderResult.Ok
        local throttle = Enum.CraftingOrderResult and (
            result == Enum.CraftingOrderResult.ThrottleViolation or result == Enum.CraftingOrderResult.Timeout)
        if okResult and result ~= okResult then
            if throttle and (PQ.requestRetries or 0) < 4 then
                PQ.requestRetries = (PQ.requestRetries or 0) + 1
                canRequest = false
                C_Timer.After(1.0, function()
                    if token ~= requestToken then return end
                    SendOrderRequest(offset, token)
                end)
                return
            end
            Say(L["Could not load patron orders (%s). Click Refresh to try again."]:format(ResultName(result)))
            PQ.expansionLoad.failed = true
            PQ:LoadNextExpansion()
            return
        end
        PQ.requestRetries = 0
        Append(PQ.expansionLoad.orders, page)
        local nextOffset = (tonumber(respOffset) or offset or 0) + #page
        if expectMoreRows and #page > 0 and nextOffset > (offset or 0) then
            C_Timer.After(0.05, function()
                if token ~= requestToken then return end
                SendOrderRequest(nextOffset, token)
            end)
            return
        end
        PQ:LoadNextExpansion()
    end)
    activeCallback = cb
    local ST = Enum.CraftingOrderSortType or {}
    local function send()
        -- The window was closed meanwhile; opening it requests again.
        if (SkillLineID() or 0) == 0 then return end
        SelectSkillLine(PQ.expansionLoad.current)
        C_CraftingOrders.RequestCrafterOrders({
            orderType = Enum.CraftingOrderType.Npc,
            profession = prof,
            searchFavorites = false,
            initialNonPublicSearch = false,
            primarySort = { sortType = ST.ItemName or 0, reversed = false },
            secondarySort = { sortType = ST.MaxTip or ST.Tip or ST.ItemName or 0, reversed = false },
            forCrafter = true,
            offset = offset or 0,
            callback = cb,
        })
    end
    if canRequest then
        send()
    else
        PQ.pendingSend = send
        C_Timer.After(8, function()
            if PQ.pendingSend == send and token == requestToken then
                PQ.pendingSend = nil
                send()
            end
        end)
    end
end

-- The Blizzard window shares the request limit, so its requests count as well.
hooksecurefunc(C_CraftingOrders, "RequestCrafterOrders", function() canRequest = false end)

local function ExpansionsWithOrders()
    local list = {}
    local infos = C_TradeSkillUI.GetChildProfessionInfos and C_TradeSkillUI.GetChildProfessionInfos() or {}
    for _, info in ipairs(infos) do
        local hasOrders = not C_CraftingOrders.SkillLineHasOrders or C_CraftingOrders.SkillLineHasOrders(info.professionID)
        if hasOrders and ExpansionKey(info) then list[#list + 1] = info end
    end
    return list
end

-- PQ.view is the choice for the open profession window: all expansions or the key of one.
-- An expansion without orders for this profession falls back to all of them.
function PQ:ApplyView()
    if not self.view then
        local default = DB().defaultExpansion or LAST_USED
        if default == LAST_USED then default = DB().lastExpansion or ALL_EXPANSIONS end
        self.view = default
    end
    self.singleExpansion = nil
    for _, info in ipairs(ExpansionsWithOrders()) do
        if ExpansionKey(info) == self.view then self.singleExpansion = info end
    end
    self.expansionDropdown:GenerateMenu()
end

-- All expansions means requesting one after the other.
function PQ:LoadExpansions(token, content)
    local expansions = {}
    if self.singleExpansion then
        expansions[1] = self.singleExpansion.professionID
    else
        local home, hasHome = SkillLineID(), false
        for _, info in ipairs(ExpansionsWithOrders()) do
            if info.professionID == home then hasHome = true else expansions[#expansions + 1] = info.professionID end
        end
        -- The count on the Patron tab follows the last request, so the selected expansion comes last.
        if hasHome then expansions[#expansions + 1] = home end
    end
    self.expansionLoad = { token = token, content = content, profession = self.profession, expansions = expansions, index = 0, orders = {} }
    self:LoadNextExpansion()
end

function PQ:LoadNextExpansion()
    local load = self.expansionLoad
    if load.token ~= requestToken then return end
    if not ProfessionsFrame or not ProfessionsFrame:IsShown() or CurrentProfession() ~= load.profession then
        self:SetLoading(false)
        return
    end
    load.index = load.index + 1
    load.current = load.expansions[load.index]
    if load.current then
        self.requestRetries = 0
        SendOrderRequest(0, load.token)
        return
    end
    self.expansionLoad = nil
    self:SetLoading(false)
    if load.failed and #load.orders == 0 then return end
    self.fetched = load.orders
    self.fetchedContent = load.content
    Rebuild()
end

-- An empty list shows the spinner; a list that is only refreshed stays visible, with its totals dimmed.
function PQ:SetLoading(loading)
    self.loading = loading
    self.spinner:SetShown(loading and #orders == 0)
    self:UpdateTotals()
end

function PQ:Request()
    local prof = CurrentProfession()
    if not prof then
        Say(L["Open a profession's Crafting Orders to load patron orders."])
        return
    end
    RestoreSkillLine()
    -- A window that just opened has no profession selected yet; Professions.ProfessionSelected requests again.
    if (SkillLineID() or 0) == 0 then
        requestToken = requestToken + 1
        PQ.pendingSend = nil
        PQ.expansionLoad = nil
        PQ.awaitsProfession = true
        PQ:SetLoading(true)
        return
    end
    PQ.awaitsProfession = nil
    PQ:ApplyView()
    local all = ShowsAllExpansions()
    local content = tostring(prof) .. ":" .. (all and ALL_EXPANSIONS or PQ.view)
    -- While an order is claimed, other expansions are only requested when there is no list yet.
    local switches = all or PQ.singleExpansion.professionID ~= SkillLineID()
    if switches and GetClaimed() and PQ.fetchedContent == content then
        PQ:SetLoading(PQ.expansionLoad ~= nil)
        Rebuild()
        return
    end
    PQ.profession = prof
    requestToken = requestToken + 1
    PQ.requestRetries = 0
    PQ.pendingSend = nil
    if PQ.loadedContent ~= content then
        PQ.loadedContent = content
        PQ.fetched = {}
        PQ.fetchedContent = nil
        wipe(orders)
        PQ:Refresh()
    end
    PQ:SetLoading(true)
    PQ:LoadExpansions(requestToken, content)
end

-- ---------- craft ----------
local function OrderViewFrame()
    return ProfessionsFrame and ProfessionsFrame.OrdersPage and ProfessionsFrame.OrdersPage.OrderView
end

local function OrderViewShowsOrder(orderView, order)
    return orderView and orderView:IsShown() and orderView.order and order
        and SameID(orderView.order.orderID, order.orderID)
end

local function FindConfirmButton()
    for i = 1, (STATICPOPUP_NUMDIALOGS or 4) do
        local f = _G["StaticPopup" .. i]
        if f and f:IsShown() then
            local which = tostring(f.which or ""):upper()
            local txt = f.text and f.text.GetText and f.text:GetText() or ""
            local hit = which:find("CRAFT") or which:find("ORDER") or txt:find("Crafting Order")
                or (CRAFTING_ORDER_FULFILL_OWN_REAGENTS_CONFIRM and txt == CRAFTING_ORDER_FULFILL_OWN_REAGENTS_CONFIRM)
            if hit then
                local b = f.Button1 or f.button1 or _G["StaticPopup" .. i .. "Button1"]
                if b and b:IsShown() then return b end
            end
        end
    end
end

-- Lock: until the game answers the previous action (Claim / Create / Complete), further clicks are ignored
local actionLock
local function Lock(seconds)
    actionLock = GetTime() + seconds
    C_Timer.After(seconds, UpdateStates)
end
local function Unlock()
    actionLock = nil
    UpdateStates()
end
local function IsLocked()
    if actionLock and GetTime() < actionLock then return true end
    actionLock = nil
    return false
end

local claimToken = 0

-- emergency cleanup of all pending states
local function ResetBusy()
    pendingCraft, pendingComplete = nil, nil
    craftSent = nil
    claimToken = claimToken + 1
    actionLock = nil
end

local function ClaimOrComplete(e)
    local o = e.order
    local claimed = GetClaimed()
    local prof = PQ.profession or CurrentProfession()
    if not prof then
        Say(L["Open your profession window first."])
        return
    end
    if claimed and SameID(claimed.orderID, o.orderID) then
        pendingComplete = o.orderID
        Lock(6)
        C_CraftingOrders.FulfillOrder(o.orderID, "", prof)
        return
    end
    if claimed then
        Say(L["You already have an order claimed. Complete or release it first."])
        return
    end
    pendingCraft = e
    local db = DB()
    db.pinnedClaimedOrderID = tostring(o.orderID)
    for i, entry in ipairs(orders) do
        if SameID(entry.order.orderID, o.orderID) then
            db.pinnedClaimedOrderPosition = i
            break
        end
    end
    claimToken = claimToken + 1
    local token = claimToken
    local id = o.orderID
    Lock(6)
    C_CraftingOrders.ClaimOrder(id, prof)
    C_Timer.After(5, function()
        if token ~= claimToken then return end
        if not (pendingCraft and SameID(pendingCraft.order.orderID, id)) then return end
        local now = GetClaimed()
        pendingCraft = nil
        Unlock()
        if now and SameID(now.orderID, id) then
            if PQ:IsShown() then PQ:Refresh() end
            return
        end
        DB().pinnedClaimedOrderID = nil
        DB().pinnedClaimedOrderPosition = nil
        SortOrders()
        if PQ:IsShown() then PQ:Refresh() end
        Say(L["The game did not answer the claim. Reopen the profession window or /reload, then try again."])
    end)
end

local lastCraftClick = 0
local craftCastGUID
local function DirectCraft(e, claimed)
    if GetTime() - lastCraftClick < 1.0 then return end
    if not claimed or not SameID(claimed.orderID, e.order.orderID) then return end
    if e.learned == false then
        Say(L["You have not learned this recipe."])
        return
    end
    if e.qualityKnown == false or e.qualityOK == false then
        Say(L["You cannot reach the required quality (Q%s)."]:format(tostring(e.minQ)))
        return
    end
    local missing = {}
    for _, m in ipairs(e.mats or {}) do
        local have = ItemCount(m.itemID)
        if have < m.need then
            missing[#missing + 1] = (ItemName(m.itemID) or m.itemID) .. TierTag(m.itemID) .. " " .. have .. "/" .. m.need
        end
    end
    if #missing > 0 then
        Say(L["Missing materials: %s."]:format(table.concat(missing, ", ")))
        return
    end
    local o = claimed
    local orderID = o.orderID
    local conc = e.useConcentration and true or false
    if conc and ConcMode() == "off" then
        planCache[tostring(orderID)] = nil
        Rebuild()
        return
    end
    if e.minQ > 1 then
        local op = OperationInfo(o.spellID, e.operationInfos or e.craftInfos, orderID, conc, e.isRecraft)
        local quality = OperationQuality(op)
        local balance = conc and ConcentrationBalance(op and op.concentrationCurrencyID)
        if not quality or quality < e.minQ or (conc and
            (not op.concentrationCost or not balance or balance < op.concentrationCost
                or op.concentrationCost ~= e.concentrationCost)) then
            planCache[tostring(orderID)] = nil
            Say(L["Quality or concentration changed. Updating the order before crafting."])
            Rebuild()
            return
        end
    end
    lastCraftClick = GetTime()
    local isRecraft = o.isRecraft or e.isRecraft or o.outputItemGUID ~= nil
    if isRecraft then
        local guid = o.outputItemGUID
        if not guid and e.order then guid = e.order.outputItemGUID end
        if not guid then
            Say(L["This recraft order cannot be completed from the list. Use the Blizzard order view instead."])
            return
        end
        Lock(10)
        craftSent = tostring(orderID)
        C_TradeSkillUI.RecraftRecipeForOrder(orderID, guid, e.craftInfos, nil, conc)
        return
    end
    Lock(10)
    craftSent = tostring(orderID)
    C_TradeSkillUI.CraftRecipe(o.spellID, 1, e.craftInfos, nil, orderID, conc)
end

-- Craft from Blizzard's own window: mark the order being crafted (hooksecurefunc does not taint)
pcall(hooksecurefunc, C_TradeSkillUI, "CraftRecipe", function(spellID, numCasts, reagents, recipeLevel, orderID)
    if orderID then craftSent = tostring(orderID) end
end)
pcall(hooksecurefunc, C_TradeSkillUI, "RecraftRecipeForOrder", function(orderID)
    if orderID then craftSent = tostring(orderID) end
end)

-- Cancel Order: release the claimed order (same as "Cancel Order" in Blizzard's window) so you can return to the list
local function ReleaseClaimed(e)
    if not e or IsLocked() then return end
    local claimed = GetClaimed()
    if not (claimed and SameID(claimed.orderID, e.order.orderID)) then return end
    local prof = PQ.profession or CurrentProfession()
    if not prof then
        Say(L["Open your profession window first."])
        return
    end
    if not C_CraftingOrders.ReleaseOrder then
        Say(L["Releasing orders is not supported by this game version."])
        return
    end
    Lock(6)
    craftSent = nil
    crafted[tostring(claimed.orderID)] = nil
    C_CraftingOrders.ReleaseOrder(claimed.orderID, prof)
    -- safety net if the response event never arrives
    C_Timer.After(2, function()
        Unlock()
        wipe(planCache)
        if PQ:IsShown() then PQ:Request() end
    end)
end

-- Only these states are clickable; everything else (Working / Wait / Busy / Quality) is greyed out.
local ACTIONABLE = { Claim = true, Create = true, Confirm = true, Complete = true }
local START_ORDER_LABEL = PROFESSIONS_START_ORDER or "Start Order"
local CANCEL_ORDER_LABEL = PROFESSIONS_CRAFTER_RELEASE_ORDER or "Cancel Order"
local COMPLETE_ORDER_LABEL = PROFESSIONS_COMPLETE_ORDER or "Complete Order"

-- Same order as Blizzard's ProfessionsCrafterOrderViewMixin:UpdateCreateButton.
local function CraftLabel(e)
    local info = e and RecipeInfo(e.order.spellID)
    if info and info.abilityVerb then return info.abilityVerb end
    if info and info.alternateVerb then return info.alternateVerb end
    if e and e.isRecraft then return PROFESSIONS_CRAFTING_RECRAFT or "Recraft" end
    return CREATE_PROFESSION or "Create"
end

local function LabelOf(state, e)
    if state == "Claim" then return START_ORDER_LABEL end
    if state == "Create" then return CraftLabel(e) end
    if state == "Complete" then return COMPLETE_ORDER_LABEL end
    return L[state]
end

local function ApplyButtonState(btn, state, label)
    label = label or state
    if btn:GetText() ~= label then btn:SetText(label) end
    if not InCombatLockdown() then
        local want = ACTIONABLE[state] == true
        if btn:IsEnabled() ~= want then btn:SetEnabled(want) end
    end
end

local function StateOf(e, claimed)
    local workingID = craftSent or pendingComplete or (pendingCraft and pendingCraft.order and pendingCraft.order.orderID)
    if workingID and SameID(workingID, e.order.orderID) then return "Working..." end
    if IsLocked() then return "Wait" end
    local mine = claimed and SameID(claimed.orderID, e.order.orderID)
    if not mine then
        if claimed then return "Busy" end
        if e.learned == false then return "Unlearned" end
        return "Claim"
    end
    if FindConfirmButton() then return "Confirm" end
    local ov = OrderViewFrame()
    local completeShown = OrderViewShowsOrder(ov, e.order) and ov.CompleteOrderButton and ov.CompleteOrderButton:IsVisible()
    if claimed.isFulfillable or crafted[tostring(claimed.orderID)] or completeShown then return "Complete" end
    if e.qualityKnown == false then return "Q?" end
    if e.qualityOK == false then return "Quality" end
    return "Create"
end

local function HasMaterialsNow(e)
    for _, material in ipairs(e.mats or {}) do
        if ItemCount(material.itemID) < material.need then return false end
    end
    return true
end

local function IsCraftNextCandidate(e)
    return not e.excluded and e.learned ~= false and e.qualityOK ~= false
        and e.qualityKnown ~= false and HasMaterialsNow(e)
end

-- Compares the orders of all expansions with each other, not section by section.
local function NextCraftableEntry()
    local best, bestSupplied
    for _, candidate in ipairs(orders) do
        if IsCraftNextCandidate(candidate) then
            local supplied = #RegularMats(candidate.mats) == 0
            if not best or (supplied and not bestSupplied)
                or (supplied == bestSupplied and SortsBefore(candidate, best)) then
                best, bestSupplied = candidate, supplied
            end
        end
    end
    return best
end

local function TotalsText()
    local count, profit, concentration, approx, concentrationIcon = 0, 0, 0, false, nil
    for _, e in ipairs(orders) do
        if IsCraftNextCandidate(e) then
            count = count + 1
            profit = profit + (e.profit or 0)
            approx = approx or e.unk or e.priceApprox or false
            local concentrationCost = e.useConcentration and tonumber(e.concentrationCost) or 0
            if concentrationCost > 0 then
                concentration = concentration + concentrationCost
                local currencyID = ConcentrationCurrencyID(e.concentrationCurrencyID)
                local info = currencyID and C_CurrencyInfo.GetCurrencyInfo(currencyID)
                concentrationIcon = concentrationIcon or (info and info.iconFileID)
            end
        end
    end
    if count == 0 then return "" end
    local parts = { L["%d craftable"]:format(count), (approx and "~" or "") .. Money(profit) }
    -- With all expansions, each section header shows its own concentration.
    if concentration > 0 and not ShowsAllExpansions() then
        local icon = concentrationIcon and ("|T" .. concentrationIcon .. ":0|t ") or (L["Concentration"] .. " ")
        parts[#parts + 1] = icon .. concentration
    end
    return table.concat(parts, "  ·  ")
end

local function CanContinueClaimed(e, claimed)
    local state = StateOf(e, claimed)
    if state == "Complete" or state == "Confirm" then return true end
    return state == "Create" and HasMaterialsNow(e)
end

local function ViewOrderInBlizzardUI(e)
    local page = ProfessionsFrame and ProfessionsFrame.OrdersPage
    if not (e and page and page.ViewOrder) or InCombatLockdown() then return end
    page:ViewOrder(e.order)
end

local function FindEntryForClaimed(claimed)
    if not claimed then return nil end
    for _, e in ipairs(orders) do
        if SameID(e.order.orderID, claimed.orderID) then return e end
    end
end

local function PerformOrderAction(button, e, mouseButton)
    button:SetAttribute("clickbutton", nil)
    if not e or InCombatLockdown() then return end
    if IsLocked() then return end
    local claimed = GetClaimed()
    local state = StateOf(e, claimed)
    local mine = claimed and SameID(claimed.orderID, e.order.orderID)
    if state == "Claim" or state == "Complete" or (mine and mouseButton == "RightButton") then
        ClaimOrComplete(e)
    elseif state == "Create" then
        DirectCraft(e, claimed)
    elseif state == "Confirm" then
        button:SetAttribute("clickbutton", FindConfirmButton())
    elseif state == "Quality" or state == "Unlearned" then
        if e.learned == false then
            Say(L["You have not learned this recipe."])
        else
            Say(L["You cannot reach the required quality (Q%s)."]:format(tostring(e.minQ)))
        end
    elseif state == "Busy" then
        Say(L["Finish the order you have already claimed first."])
    end
end

-- ---------- UI ----------
PQ:SetSize(800, 562)
PQ:SetPoint("CENTER")
PQ:EnableMouse(false)
for _, region in ipairs(templateRegions) do region:Hide() end
for _, child in ipairs(templateChildren) do child:Hide() end

local function HideOwnedTooltip(owner)
    if GameTooltip:IsOwned(owner) then GameTooltip:Hide() end
end

local function SetQueueTooltip(widget, show)
    widget:SetScript("OnEnter", function(self)
        if DB().showTooltips == true then show(self) end
    end)
    widget:SetScript("OnLeave", HideOwnedTooltip)
end

local X = { name = 12, mat = 236, result = 380, profit = 474, btn = 590 }
local STATUS_WIDTH = 770 - X.btn - 4

local cols = {
    { "Name", "name", X.name, X.mat - X.name },
    { "Materials", "materials", X.mat, X.result - X.mat },
    { "Rewards", "rewards", X.result, X.profit - X.result },
    { "Profit", "profit", X.profit, X.btn - X.profit },
}
PQ.sortHeaderButtons = {}
local statusHeader = PQ:CreateFontString(nil, "OVERLAY", "GameFontNormal")
local statusColumn = CreateFrame("Button", nil, PQ, "ColumnDisplayButtonShortTemplate")
statusColumn:SetPoint("TOPLEFT", X.btn, -36)
statusColumn:SetSize(772 - X.btn, 22)
statusColumn:EnableMouse(false)
for _, region in ipairs({ statusColumn:GetRegions() }) do region:Hide() end
statusHeader:SetParent(statusColumn)
statusHeader:SetPoint("LEFT", statusColumn, "LEFT", 10, 0)
statusHeader:SetText(L["Status"])
statusHeader:SetTextColor(1, .82, 0)
local function UpdateSortHeaders()
    local db = DB()
    for _, c in ipairs(cols) do
        c.button.text:SetText(L[c[1]])
        local arrow = c.button.sortArrow
        if db.orderSortColumn == c[2] then
            -- Use the game's sort-arrow art instead of Unicode glyphs, which
            -- the WoW font renders as a square on some clients.
            arrow:ClearAllPoints()
            arrow:SetPoint("LEFT", c.button.text, "RIGHT", 3, -2)
            if db.orderSortDescending then
                arrow:SetTexCoord(0, 0.5625, 1, 0)
            else
                arrow:SetTexCoord(0, 0.5625, 0, 1)
            end
            arrow:Show()
        else
            arrow:Hide()
        end
    end
end
for _, c in ipairs(cols) do
    local sortKey = c[2]
    local button = CreateFrame("Button", nil, PQ, "ColumnDisplayButtonShortTemplate")
    button:SetPoint("TOPLEFT", c[3], -36)
    button:SetSize(c[4], 22)
    local highlight = button:GetHighlightTexture()
    for _, region in ipairs({ button:GetRegions() }) do
        if region ~= highlight then region:Hide() end
    end
    if highlight and highlight.SetTextureSliceMargins then highlight:SetTextureSliceMargins(15, 0, 15, 0) end
    local fs = button:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    fs:SetPoint("LEFT", 10, 0)
    fs:SetTextColor(1, .82, 0)
    button.text = fs
    local sortArrow = button:CreateTexture(nil, "OVERLAY")
    sortArrow:SetTexture("Interface\\Buttons\\UI-SortArrow")
    sortArrow:SetSize(9, 8)
    sortArrow:Hide()
    button.sortArrow = sortArrow
    button:SetScript("OnClick", function()
        local db = DB()
        if db.orderSortColumn == sortKey then
            db.orderSortDescending = not db.orderSortDescending
        else
            db.orderSortColumn = sortKey
            db.orderSortDescending = SORT_COLUMNS[sortKey].descending
        end
        SortOrders()
        UpdateSortHeaders()
        PQ:Refresh()
    end)
    c.button = button
    PQ.sortHeaderButtons[c[2]] = button
end
UpdateSortHeaders()

local scroll = CreateFrame("ScrollFrame", nil, PQ, "FauxScrollFrameTemplate")
scroll:SetPoint("TOPLEFT", 6, -64)
scroll:SetPoint("BOTTOMRIGHT", -28, 8)
scroll:SetScript("OnVerticalScroll", function(self, off)
    FauxScrollFrame_OnVerticalScroll(self, off, ROW_H, function() PQ:Refresh() end)
end)

PQ.spinner = CreateFrame("Frame", nil, PQ, "SpinnerTemplate")
PQ.spinner:SetSize(80, 80)
PQ.spinner:SetPoint("CENTER", scroll)
PQ.spinner:Hide()

local function HasName(link)
    return link ~= nil and not link:find("%[%]")
end

local function LinkItem(itemID, link, currencyID)
    if itemID and not HasName(link) then
        local cached = select(2, C_Item.GetItemInfo(itemID))
        if HasName(cached) then
            link = cached
        else
            if not IsModifiedClick("CHATLINK") then return end
            local item = Item:CreateFromItemID(itemID)
            item:ContinueOnItemLoad(function()
                local loaded = item:GetItemLink()
                if HasName(loaded) then ChatFrameUtil.InsertLink(loaded) end
            end)
            return
        end
    end
    if not link and currencyID and C_CurrencyInfo.GetCurrencyLink then link = C_CurrencyInfo.GetCurrencyLink(currencyID) end
    if link then HandleModifiedItemClick(link) end
end

local function OnIconClick(self)
    local d = self.data
    if d and IsModifiedClick() then LinkItem(d.itemID, d.link, d.currencyID) end
end

local function SetFinishingChoice(orderID, dataSlotIndex, choice)
    local key = tostring(orderID)
    finishingChoices[key] = finishingChoices[key] or {}
    finishingChoices[key][dataSlotIndex] = choice
    planCache[key] = nil
    Rebuild()
end

local function OpenFinishingMenu(owner, e, slotData)
    if not (MenuUtil and MenuUtil.CreateContextMenu) then return end
    local orderID, slotIndex = e.order.orderID, slotData.dataSlotIndex
    local function IsSelected(value)
        local current = FinishingChoice(orderID, slotIndex)
        if value == "auto" then return current == nil end
        if value == "none" then return current == false end
        return current == value
    end
    local function Select(value)
        if value == "auto" then
            SetFinishingChoice(orderID, slotIndex, nil)
        elseif value == "none" then
            SetFinishingChoice(orderID, slotIndex, false)
        else
            SetFinishingChoice(orderID, slotIndex, value)
        end
    end
    MenuUtil.CreateContextMenu(owner, function(_, root)
        root:CreateTitle(L["Finishing reagent"])
        root:CreateRadio(L["Automatic"], IsSelected, Select, "auto")
        for _, itemID in ipairs(slotData.candidates or {}) do
            local name = ItemName(itemID) or (L["Item %s"]:format(itemID))
            root:CreateRadio(name .. " (" .. ItemCount(itemID) .. ")", IsSelected, Select, itemID)
        end
        root:CreateRadio(L["None"], IsSelected, Select, "none")
    end)
end

for i = 1, VISIBLE do
    local r = CreateFrame("Frame", nil, PQ)
    r:SetSize(770, ROW_H)
    r:SetPoint("TOPLEFT", 8, -64 - (i - 1) * ROW_H)
    local function fs(x, w, just)
        local f = r:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        f:SetPoint("LEFT", x, 0); f:SetWidth(w); f:SetJustifyH(just or "LEFT"); f:SetWordWrap(false)
        return f
    end
    r.name = fs(X.name, 280)
    r.itemIcon = r:CreateTexture(nil, "ARTWORK")
    r.itemIcon:SetSize(22, 22)
    r.itemIcon:SetPoint("LEFT", X.name, 0)
    r.itemHit = CreateFrame("Frame", nil, r)
    r.itemHit:SetPoint("LEFT", X.name, 0)
    r.itemHit:SetSize(X.mat - X.name - 8, ROW_H)
    r.itemHit:EnableMouse(true)
    SetQueueTooltip(r.itemHit, function(self)
        local e = r.entry
        if not e then return end
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        if e.outputLink then
            GameTooltip:SetHyperlink(e.outputLink)
        elseif e.outputItemID then
            GameTooltip:SetItemByID(e.outputItemID)
        else
            GameTooltip:SetText(e.name)
        end
        GameTooltip:Show()
    end)
    local function NameBadge(atlas, onEnter)
        local badge = CreateFrame("Frame", nil, r)
        badge:SetFrameLevel(r.itemHit:GetFrameLevel() + 1)
        badge.tex = badge:CreateTexture(nil, "ARTWORK")
        badge.tex:SetPoint("LEFT")
        badge.SetIcon = function(self, newAtlas, text)
            self.tex:SetAtlas(newAtlas, true)
            local atlasWidth, atlasHeight = self.tex:GetSize()
            local iconWidth = atlasWidth * NAME_BADGE_HEIGHT / atlasHeight
            self.tex:SetSize(iconWidth, NAME_BADGE_HEIGHT)
            local width = iconWidth
            if self.text then
                self.text:SetText(text or "")
                if text then width = width + 1 + self.text:GetUnboundedStringWidth() end
            end
            self:SetSize(width, NAME_BADGE_HEIGHT)
        end
        badge:SetIcon(atlas)
        badge:EnableMouse(true)
        badge:SetScript("OnEnter", onEnter)
        badge:SetScript("OnLeave", HideOwnedTooltip)
        badge:Hide()
        return badge
    end
    r.firstCraftIcon = NameBadge(FIRST_CRAFT_ATLAS, function(self)
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip:SetText(PROFESSIONS_FIRST_CRAFT)
        GameTooltip:AddLine(PROFESSIONS_FIRST_CRAFT_DESCRIPTION, 1, 1, 1, true)
        GameTooltip:Show()
    end)
    r.expiryIcon = NameBadge(EXPIRY_ATLAS, function(self)
        local secondsLeft = r.entry and OrderSecondsLeft(r.entry.order)
        if not secondsLeft then return end
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip:SetText(L["Expires in %s"]:format(SecondsToTime(math.max(secondsLeft, 60))), 1, .25, .25)
        GameTooltip:Show()
    end)
    r.skillUpIcon = NameBadge(SKILL_UP_BADGES[Enum.TradeskillRelativeDifficulty.Optimal].atlas, function(self)
        local skillUp = r.entry and r.entry.skillUp
        if not (skillUp and skillUp.count > 0) then return end
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip_AddNormalLine(GameTooltip, skillUp.tooltip:format(skillUp.count))
        GameTooltip:Show()
    end)
    r.skillUpIcon.text = r.skillUpIcon:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    r.skillUpIcon.text:SetPoint("LEFT", r.skillUpIcon.tex, "RIGHT", 1, 0)
    r.profit, r.mat = fs(X.profit, 112), fs(X.mat, 82)
    r.matIcons = {}
    for k = 1, 5 do
        local ic = CreateFrame("Frame", nil, r)
        ic:SetSize(20, 20); ic:SetPoint("LEFT", X.mat + 4 + (k - 1) * 23, 0)
        ic.tex = ic:CreateTexture(nil, "ARTWORK"); ic.tex:SetAllPoints()
        ic.cnt = ic:CreateFontString(nil, "OVERLAY", "NumberFontNormalSmall")
        ic.cnt:SetPoint("BOTTOMRIGHT", 2, -1)
        ic:EnableMouse(true)
        SetQueueTooltip(ic, function(self)
            local m = self.data; if not m then return end
            GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
            GameTooltip:SetItemByID(m.itemID)
            local ok = m.have >= m.need
            GameTooltip:AddLine(L["Have %s / need %s"]:format(m.have, m.need), ok and .3 or 1, ok and 1 or .3, .3)
            GameTooltip:Show()
        end)
        ic:SetScript("OnMouseUp", OnIconClick)
        ic:Hide()
        r.matIcons[k] = ic
    end
    r.concIcon = CreateFrame("Frame", nil, r)
    r.concIcon:SetSize(20, 20)
    r.concIcon.tex = r.concIcon:CreateTexture(nil, "ARTWORK"); r.concIcon.tex:SetAllPoints()
    r.concIcon.cnt = r.concIcon:CreateFontString(nil, "OVERLAY", "NumberFontNormalSmall")
    r.concIcon.cnt:SetPoint("BOTTOMRIGHT", 2, -1)
    r.concIcon:EnableMouse(true)
    SetQueueTooltip(r.concIcon, function(self)
        local d = self.data; if not d then return end
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip:SetCurrencyByID(d.currencyID)
        local ok = d.have ~= nil and d.have >= d.need
        GameTooltip:AddLine(L["Have %s / need %s"]:format(tostring(d.have or "?"), d.need), ok and .3 or 1, ok and 1 or .3, .3)
        GameTooltip:Show()
    end)
    r.concIcon:SetScript("OnMouseUp", OnIconClick)
    r.concIcon:Hide()
    r.finIcons = {}
    for k = 1, 2 do
        local ic = CreateFrame("Frame", nil, r)
        ic:SetSize(20, 20)
        ic.tex = ic:CreateTexture(nil, "ARTWORK"); ic.tex:SetAllPoints()
        ic:EnableMouse(true)
        SetQueueTooltip(ic, function(self)
            local d = self.data; if not d then return end
            GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
            if d.itemID then
                GameTooltip:SetItemByID(d.itemID)
                GameTooltip:AddLine(L["Finishing reagent for this order."], .5, 1, .5, true)
            else
                GameTooltip:SetText(L["Finishing reagent"])
                if d.choice == false then
                    GameTooltip:AddLine(L["None chosen for this order."], .8, .8, .8, true)
                elseif d.skipped then
                    GameTooltip:AddLine(L["Left out: it would miss the required quality or concentration."], 1, .4, .4, true)
                else
                    GameTooltip:AddLine(L["No fitting reagent is used for this craft."], .8, .8, .8, true)
                end
            end
            GameTooltip:AddLine(L["Click to change it for this order."], .5, .8, 1, true)
            GameTooltip:Show()
        end)
        ic:SetScript("OnMouseUp", function(self)
            local d = self.data
            if not d or not r.entry then return end
            if IsModifiedClick() then
                if d.itemID then LinkItem(d.itemID) end
                return
            end
            OpenFinishingMenu(self, r.entry, d)
        end)
        ic:Hide()
        r.finIcons[k] = ic
    end
    r.icons = {}
    for k = 1, 4 do
        local ic = CreateFrame("Frame", nil, r)
        ic:SetSize(18, 18); ic:SetPoint("LEFT", X.result + (k - 1) * 21, 0)
        ic.tex = ic:CreateTexture(nil, "ARTWORK"); ic.tex:SetAllPoints()
        ic.cnt = ic:CreateFontString(nil, "OVERLAY", "NumberFontNormalSmall")
        ic.cnt:SetPoint("BOTTOMRIGHT", 1, 0)
        ic:EnableMouse(true)
        SetQueueTooltip(ic, function(self)
            local d = self.data; if not d then return end
            GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
            if d.link then GameTooltip:SetHyperlink(d.link)
            elseif d.itemID then GameTooltip:SetItemByID(d.itemID)
            elseif d.currencyID then GameTooltip:SetCurrencyByID(d.currencyID) end
            if d.firstCraft then GameTooltip:AddLine(L["First craft Moxie"], 0.6, 0.8, 1) end
            GameTooltip:Show()
        end)
        ic:SetScript("OnMouseUp", OnIconClick)
        ic:Hide()
        r.icons[k] = ic
    end
    r.btn = CreateFrame("Button", nil, r, "SecureActionButtonTemplate, UIPanelButtonTemplate")
    r.btn:SetSize(80, 20); r.btn:SetPoint("LEFT", X.btn, 0)
    r.btn:RegisterForClicks(GetCVarBool("ActionButtonUseKeyDown") and "AnyDown" or "AnyUp")
    r.btn:SetAttribute("type", "click")
    r.btn:SetScript("PreClick", function(self, mouseButton)
        PerformOrderAction(self, r.entry, mouseButton)
        UpdateStates()
    end)
    SetQueueTooltip(r.btn, function(self)
        local e = r.entry
        if not e then return end
        local claimed = GetClaimed()
        local state = StateOf(e, claimed)
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip:SetText(LabelOf(state, e))
        if state == "Claim" then
            GameTooltip:AddLine(L["Left-click to start this order. Then craft it and complete it."], .8, .8, .8, true)
        elseif state == "Create" then
            GameTooltip:AddLine(L["Left-click to craft this order."], .8, .8, .8, true)
            if e.useConcentration then
                GameTooltip:AddLine(L["Uses %s concentration."]:format(tostring(e.concentrationCost or "?")), 1, .85, .4, true)
            end
        elseif state == "Confirm" then
            GameTooltip:AddLine(L["Left-click to confirm the crafting prompt."], .8, .8, .8, true)
        elseif state == "Complete" then
            GameTooltip:AddLine(L["Left-click to complete and submit this order."], .8, .8, .8, true)
            GameTooltip:AddLine(L["Right-click also completes this order."], .8, .8, .8, true)
        elseif state == "Working..." then
            GameTooltip:AddLine(L["The game is processing this order."], .8, .8, .8, true)
        elseif state == "Wait" then
            GameTooltip:AddLine(L["Wait for the previous action to finish."], .8, .8, .8, true)
        elseif state == "Busy" then
            GameTooltip:AddLine(L["Another order is already claimed. Complete or release it first."], .8, .8, .8, true)
        elseif state == "Quality" then
            if ConcMode() == "off" and e.reachQc and e.reachQc >= e.minQ then
                GameTooltip:AddLine(L["Concentration is turned off in the settings. Turn it on to use it for this quality."], .8, .8, .8, true)
            elseif e.reachQc and e.reachQc >= e.minQ then
                local balance = ConcentrationBalance(e.concentrationCurrencyID)
                GameTooltip:AddLine(L["Required concentration: %s. Available for this recipe: %s."]:format(
                    tostring(e.concentrationCost), tostring(balance or "?")), .8, .8, .8, true)
            else
                GameTooltip:AddLine(L["The required quality cannot be reached with the current setup."], .8, .8, .8, true)
            end
            if e.concentrationReserved and e.concentrationOptionCost then
                GameTooltip:AddLine(L["It needs %s concentration, which went to orders with a higher return per point."]:format(e.concentrationOptionCost), 1, .7, .2, true)
            end
        elseif state == "Q?" then
            GameTooltip:AddLine(L["The required quality could not be verified, so crafting is disabled."], .8, .8, .8, true)
        elseif state == "Unlearned" then
            GameTooltip:AddLine(L["Learn this recipe before claiming the order."], .8, .8, .8, true)
        end
        GameTooltip:Show()
    end)
    r.back = CreateFrame("Button", nil, r, "UIPanelButtonTemplate")
    r.back:SetHeight(20)
    r.back:SetPoint("LEFT", r.btn, "RIGHT", 4, 0)
    r.back:SetText(CANCEL_ORDER_LABEL)
    r.back:SetScript("OnClick", function() ReleaseClaimed(r.entry) end)
    SetQueueTooltip(r.back, function(self)
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip:SetText(CANCEL_ORDER_LABEL)
        GameTooltip:AddLine(L["Release your claim and return this order to the available list."], .8, .8, .8, true)
        GameTooltip:Show()
    end)
    r.back:Hide()
    r:EnableMouse(true)
    local function OnRowClick(_, mouseButton)
        local e = r.entry
        if mouseButton ~= "LeftButton" or not e then return end
        if IsShiftKeyDown() then
            if e.learned == false then return end
            e.excluded = not e.excluded
            SetExcluded(e.order.orderID, e.excluded)
            Rebuild()
        elseif not IsModifierKeyDown() then
            ViewOrderInBlizzardUI(e)
        end
    end
    r:SetScript("OnMouseUp", OnRowClick)
    r.itemHit:SetScript("OnMouseUp", OnRowClick)
    r.firstCraftIcon:SetScript("OnMouseUp", OnRowClick)
    r.expiryIcon:SetScript("OnMouseUp", OnRowClick)
    r.skillUpIcon:SetScript("OnMouseUp", OnRowClick)
    SetQueueTooltip(r, function(self)
        local e = self.entry; if not e then return end
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        local profitPrefix = (e.unk or e.priceApprox) and "~" or ""
        local materialPrefix = (e.materialUnk or e.materialPriceApprox) and "~" or ""
        local rewardPrefix = (e.rewardUnk or e.rewardPriceApprox) and "~" or ""
        local concentrationPrefix = (e.unk or e.priceApprox or e.concentrationShadowApprox) and "~" or ""
        GameTooltip:AddLine(e.name)
        if e.isRecraft then GameTooltip:AddLine(L["Recraft"], 1, .8, .4) end
        GameTooltip:AddDoubleLine(L["Patron"], tostring(e.patron or "?"), 1, 1, 1, 1, 1, 1)
        GameTooltip:AddDoubleLine(L["Commission"], Money(e.commission), 1, 1, 1, 1, 1, 1)
        GameTooltip:AddDoubleLine(L["Rewards value"], rewardPrefix .. Money(e.reward), 1, 1, 1, 1, 1, 1)
        GameTooltip:AddDoubleLine(L["Materials market value"], materialPrefix .. Money(e.cost), 1, 1, 1, 1, 1, 1)
        GameTooltip:AddDoubleLine(L["Estimated AH spend"], materialPrefix .. Money(e.purchaseCost), 1, 1, 1, 1, 1, 1)
        GameTooltip:AddDoubleLine(L["Estimated profit"], profitPrefix .. Money(e.profit), 1, 1, 1, 1, 1, 1)
        if e.concentrationOpportunityCost > 0 then
            GameTooltip:AddDoubleLine(L["Concentration opportunity cost"], concentrationPrefix .. Money(e.concentrationOpportunityCost), 1, 1, 1, 1, 1, 1)
            if e.concentrationNetGain ~= nil then
                GameTooltip:AddDoubleLine(L["Net value of concentration"], concentrationPrefix .. Money(e.concentrationNetGain), 1, 1, 1, 1, 1, 1)
            end
        end
        if e.priceAge ~= nil then
            GameTooltip:AddLine(L["Oldest known Auctionator price: %s day(s)."]:format(e.priceAge), .8, .8, .8, true)
        end
        if e.stalePrice then
            GameTooltip:AddLine(L["At least one used price is %s or more days old; profit is approximate."]:format(PRICE_STALE_AFTER_DAYS), 1, .7, .2, true)
            GameTooltip:AddLine(L["Run an Auctionator scan to refresh these prices."], .8, .8, .8, true)
        end
        if e.priceAgeUnknown then
            GameTooltip:AddLine(L["Auctionator scan age is unavailable for at least one price."], 1, .7, .2, true)
        end
        GameTooltip:AddLine(" ")
        if e.minQ > 1 then
            GameTooltip:AddLine(L["Customer requires quality %s."]:format(e.minQ), 1, .6, .2, true)
        end
        if e.qualityKnown == false then
            GameTooltip:AddLine(L["The required quality could not be verified, so this order will not be crafted."], 1, .4, .4, true)
        elseif e.reachQ ~= nil then
            GameTooltip:AddLine(L["Estimated quality with your current profession setup: %s; with concentration: %s"]:format(tostring(e.reachQ), tostring(e.reachQc)), .8, .8, .8, true)
        end
        if e.useConcentration then
            GameTooltip:AddLine(L["The recommended quality setup uses %s concentration."]:format(tostring(e.concentrationCost or "?")), 1, .85, .4, true)
            if e.concentrationMandatory then
                GameTooltip:AddLine(L["Needed for the required quality; estimated order profit is %s."]:format(concentrationPrefix .. Money(e.concentrationBenefit or e.profit)), .8, .8, .8, true)
            elseif e.concentrationBenefit and e.concentrationBenefit > 0 then
                GameTooltip:AddLine(L["Estimated material-value savings versus no concentration: %s."]:format(Money(e.concentrationBenefit)), .8, .8, .8, true)
            end
            if e.concentrationShadowValue and e.concentrationShadowValue > 0 then
                GameTooltip:AddLine(L["Value of the next best unused order: %s per point."]:format(concentrationPrefix .. Money(e.concentrationShadowValue)), .8, .8, .8, true)
            end
        elseif e.concentrationOptionCost then
            if e.concentrationReserved then
                if e.concentrationMandatory then
                    GameTooltip:AddLine(L["Required quality needs %s concentration, but orders with a higher return per point were preferred."]:format(e.concentrationOptionCost), 1, .7, .2, true)
                elseif e.concentrationBenefit and e.concentrationBenefit > 0 then
                    GameTooltip:AddLine(L["It could save %s in material value, but concentration went to higher-return orders."]:format(Money(e.concentrationBenefit)), 1, .7, .2, true)
                end
            elseif e.unk then
                GameTooltip:AddLine(L["Some prices are missing, so this concentration use cannot be ranked reliably."], .8, .8, .8, true)
            elseif e.concentrationMandatory and e.concentrationBenefit and e.concentrationBenefit <= 0 then
                GameTooltip:AddLine(L["This order is still estimated to lose money even with the required concentration."], .8, .8, .8, true)
            elseif not e.concentrationMandatory and e.concentrationBenefit and e.concentrationBenefit <= 0 then
                GameTooltip:AddLine(L["Concentration would not lower estimated material value, so it is saved for other orders."], .8, .8, .8, true)
            elseif e.concentrationBenefit == nil then
                GameTooltip:AddLine(L["Material prices are incomplete, so the value of concentration could not be estimated."], .8, .8, .8, true)
            end
        end
        if not e.useConcentration and e.concentrationShadowValue and e.concentrationShadowValue > 0 then
            GameTooltip:AddLine(L["Value of the next best unused order: %s per point."]:format(concentrationPrefix .. Money(e.concentrationShadowValue)), .8, .8, .8, true)
        end
        if e.learned == false then GameTooltip:AddLine(L["Recipe not learned."], 1, .3, .3) end
        GameTooltip:AddLine(L["Materials (have / need):"], 1, .82, 0)
        GameTooltip:AddLine(L["Materials in your bags go to the most profitable orders first."], .7, .7, .7, true)
        local regularMats = RegularMats(e.mats)
        if #regularMats == 0 then GameTooltip:AddLine(L["All supplied by the patron"], .5, 1, .5) end
        for _, m in ipairs(e.mats) do
            local ok = m.have >= m.need
            local label = (ItemName(m.itemID) or m.itemID) .. TierTag(m.itemID)
            if m.finishing then label = label .. " " .. L["(finishing)"] end
            GameTooltip:AddDoubleLine(label, m.have .. " / " .. m.need,
                1, 1, 1, ok and 0.3 or 1, ok and 1 or 0.3, 0.3)
        end
        if e.materialUnk then
            GameTooltip:AddLine(L["Some material prices are missing; cost and profit use only prices currently available."], 1, .4, .4, true)
        end
        if e.rewardUnk then
            GameTooltip:AddLine(L["Some reward prices are missing; profit uses only rewards with known prices."], 1, .4, .4, true)
        end
        GameTooltip:AddLine(L["Click to open this order."], .5, .8, 1, true)
        GameTooltip:AddLine(e.excluded and L["Shift-click to include this order."] or L["Shift-click to exclude this order."], .5, .8, 1, true)
        GameTooltip:Show()
    end)
    r.highlight = r:CreateTexture(nil, "OVERLAY")
    r.highlight:SetAllPoints()
    r.highlight:SetBlendMode("ADD")
    if not r.highlight:SetAtlas("auctionhouse-ui-row-highlight") then
        r.highlight:SetTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight")
    end
    r.highlight:Hide()
    local function UpdateHighlight()
        r.highlight:SetShown(r.entry ~= nil and r:IsMouseOver())
    end
    for _, widget in ipairs({ r, r.itemHit, r.firstCraftIcon, r.skillUpIcon, r.expiryIcon, r.btn, r.back, r.concIcon, unpack(r.matIcons) }) do
        widget:HookScript("OnEnter", UpdateHighlight)
        widget:HookScript("OnLeave", UpdateHighlight)
    end
    for _, widget in ipairs(r.finIcons) do
        widget:HookScript("OnEnter", UpdateHighlight)
        widget:HookScript("OnLeave", UpdateHighlight)
    end
    for _, widget in ipairs(r.icons) do
        widget:HookScript("OnEnter", UpdateHighlight)
        widget:HookScript("OnLeave", UpdateHighlight)
    end
    rows[i] = r
end

local headers = {}
for i = 1, VISIBLE do
    local h = CreateFrame("Button", nil, PQ, "ListHeaderVisualTemplate")
    h:SetSize(758, ROW_H - 2)
    h:SetPoint("TOPLEFT", 8, -64 - (i - 1) * ROW_H)
    h.CollapseButton:EnableMouse(false)
    h.summary = h:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    h.summary:SetPoint("RIGHT", h.CollapseButton, "LEFT", -8, 0)
    h:SetScript("OnEnter", function(self) self.CollapseButton:LockHighlight() end)
    h:SetScript("OnLeave", function(self) self.CollapseButton:UnlockHighlight() end)
    h:SetScript("OnClick", function(self)
        local db = DB()
        db.foldedExpansions = db.foldedExpansions or {}
        db.foldedExpansions[self.section.id] = not db.foldedExpansions[self.section.id] or nil
        PQ:Refresh()
    end)
    h:Hide()
    headers[i] = h
end

local function UpdateHeader(h, section)
    h.section = section
    h:SetShown(section ~= nil)
    if not section then return end
    h:SetText(section.name)
    h.ButtonText:SetTextColor(1, .82, 0)
    h.CollapseButton:UpdateCollapsedState(section.folded)
    local summary = (section.count == 1 and L["%d order"] or L["%d orders"]):format(section.count)
    local currencyID = section.id ~= 0 and ConcentrationCurrencyID(nil, section.id)
    local info = currencyID and C_CurrencyInfo.GetCurrencyInfo(currencyID)
    if info and info.quantity then
        summary = summary .. "  ·  |T" .. info.iconFileID .. ":0|t " .. info.quantity
    end
    h.summary:SetText(summary)
end

function PQ:Refresh()
    if InCombatLockdown() then
        self.dirty = true
        return
    end
    wipe(displayedOrders)
    local hideUnlearned = DB().hideUnlearned == true
    local claimed = GetClaimed()
    local showsAll = ShowsAllExpansions()
    local folded = DB().foldedExpansions or {}
    local section
    for _, e in ipairs(orders) do
        if not (hideUnlearned and e.learned == false) then
            local id = e.expansionID or 0
            if showsAll and (not section or section.id ~= id) then
                section = { isHeader = true, id = id, name = e.expansionName or L["Other"], count = 0, folded = folded[id] == true }
                displayedOrders[#displayedOrders + 1] = section
            end
            if section then section.count = section.count + 1 end
            -- A claimed order stays visible in a folded section.
            if not (section and section.folded) or (claimed and SameID(claimed.orderID, e.order.orderID)) then
                displayedOrders[#displayedOrders + 1] = e
            end
        end
    end
    FauxScrollFrame_Update(scroll, #displayedOrders, VISIBLE, ROW_H)
    local off = FauxScrollFrame_GetOffset(scroll)
    for i, r in ipairs(rows) do
        local e = displayedOrders[i + off]
        local isHeader = e ~= nil and e.isHeader == true
        UpdateHeader(headers[i], isHeader and e or nil)
        if isHeader then e = nil end
        r.entry = e
        if e then
            r.name:SetText(e.name)
            local showIcon = DB().showItemIcons ~= false and e.outputIcon ~= nil
            r.itemIcon:SetShown(showIcon)
            if showIcon then r.itemIcon:SetTexture(e.outputIcon) end
            r.name:ClearAllPoints()
            r.name:SetPoint("LEFT", showIcon and X.name + 28 or X.name, 0)
            local nameWidth = X.mat - X.name - (showIcon and 36 or 8)
            local secondsLeft = OrderSecondsLeft(e.order)
            local badges = {}
            if e.firstCraft then badges[#badges + 1] = r.firstCraftIcon end
            if e.skillUp then
                local showCount = e.skillUp.count > 1 and e.skillUp.difficulty == Enum.TradeskillRelativeDifficulty.Optimal
                r.skillUpIcon:SetIcon(e.skillUp.atlas, showCount and tostring(e.skillUp.count) or nil)
                local color = DifficultyColors and DifficultyColors[e.skillUp.difficulty]
                if color then r.skillUpIcon.text:SetTextColor(color:GetRGB()) end
                badges[#badges + 1] = r.skillUpIcon
            end
            if secondsLeft and secondsLeft < EXPIRY_WARNING_SECONDS then badges[#badges + 1] = r.expiryIcon end
            r.firstCraftIcon:Hide()
            r.expiryIcon:Hide()
            r.skillUpIcon:Hide()
            local badgesWidth = 0
            for _, badge in ipairs(badges) do badgesWidth = badgesWidth + badge:GetWidth() + 4 end
            local textWidth = nameWidth
            if #badges > 0 then
                textWidth = math.min(r.name:GetUnboundedStringWidth(), nameWidth - badgesWidth)
            end
            r.name:SetWidth(textWidth)
            local previous
            for _, badge in ipairs(badges) do
                badge:ClearAllPoints()
                if previous then
                    badge:SetPoint("LEFT", previous, "RIGHT", 4, 0)
                else
                    badge:SetPoint("LEFT", r.name, "LEFT", textWidth + 4, 0)
                end
                badge:Show()
                previous = badge
            end
            local missing = 0
            for _, m in ipairs(e.mats or {}) do missing = missing + math.max(0, m.need - m.have) end
            local dim = (e.excluded or missing > 0) and 0.4 or 1
            r.itemIcon:SetAlpha(dim)
            r.firstCraftIcon:SetAlpha(dim)
            r.expiryIcon:SetAlpha(dim)
            r.skillUpIcon:SetAlpha(dim)
            r.itemIcon:SetDesaturated(missing > 0)
            for _, fsn in ipairs({ r.name, r.profit, r.mat }) do fsn:SetAlpha(dim) end
            for _, ic in ipairs(r.icons) do ic:SetAlpha(dim) end
            local estimatePrefix = (e.unk or e.priceApprox) and "~" or ""
            local roi = ""
            if DB().showRoi == true and e.cost > 0 and not e.unk then
                local pct = e.profit / e.cost * 100
                roi = string.format(" |cff%s(%d%%)|r", pct >= 0 and "80c080" or "c08080", pct)
            end
            r.profit:SetText(estimatePrefix .. Money(e.profit) .. roi)
            for k, ic in ipairs(r.icons) do
                local d = e.results and e.results[k]
                if d and d.icon then
                    ic.data = d; ic.tex:SetTexture(d.icon)
                    ic.cnt:SetText((d.count and d.count > 1) and d.count or "")
                    ic:Show()
                else
                    ic.data = nil; ic:Hide()
                end
            end
            local mats = RegularMats(e.mats)
            if #mats == 0 then
                r.mat:SetText("|cff40ff40" .. L["Supplied"] .. "|r")
            elseif missing == 0 then
                r.mat:SetText("|cff40ff40" .. L["Have all"] .. "|r")
            else
                r.mat:SetText("|cffff4040" .. L["Missing %d"]:format(missing) .. "|r")
            end
            local concentrationCost = e.useConcentration and tonumber(e.concentrationCost) or 0
            local concentrationCurrencyID = concentrationCost > 0 and ConcentrationCurrencyID(e.concentrationCurrencyID)
            local concentrationInfo = concentrationCurrencyID and C_CurrencyInfo.GetCurrencyInfo(concentrationCurrencyID)
            local finishingSlots = e.finishing or {}
            local shownMats = math.min(#mats, #r.matIcons)
            local shownFinishing = math.min(#finishingSlots, #r.finIcons)
            local iconCount = shownMats + (concentrationInfo and 1 or 0) + shownFinishing
            local spacing = 23
            if iconCount > 6 then spacing = math.floor((X.result - X.mat - 32) / (iconCount - 1)) end
            local position = 0
            local function Place(ic)
                ic:ClearAllPoints()
                ic:SetPoint("LEFT", X.mat + 4 + position * spacing, 0)
                ic:SetFrameLevel(r:GetFrameLevel() + 1 + position)
                position = position + 1
            end
            r.mat:SetShown(iconCount == 0)
            for k, ic in ipairs(r.matIcons) do
                local m = mats[k]
                if m and m.itemID then
                    local short = m.have < m.need
                    ic.data = m
                    ic.tex:SetTexture(C_Item.GetItemIconByID(m.itemID))
                    ic.tex:SetDesaturated(short)
                    ic.tex:SetVertexColor(1, short and .35 or 1, short and .35 or 1)
                    ic.cnt:SetText(m.need)
                    ic.cnt:SetTextColor(1, short and .25 or 1, short and .25 or 1)
                    ic:SetAlpha(dim)
                    Place(ic)
                    ic:Show()
                else
                    ic.data = nil
                    ic:Hide()
                end
            end
            if concentrationInfo then
                local have = concentrationInfo.quantity
                local short = have == nil or have < concentrationCost
                local ci = r.concIcon
                ci.data = { currencyID = concentrationCurrencyID, need = concentrationCost, have = have }
                Place(ci)
                ci.tex:SetTexture(concentrationInfo.iconFileID)
                ci.tex:SetDesaturated(short)
                ci.tex:SetVertexColor(1, short and .35 or 1, short and .35 or 1)
                ci.cnt:SetText(concentrationCost)
                ci.cnt:SetTextColor(1, short and .25 or 1, short and .25 or 1)
                ci:SetAlpha(dim)
                ci:Show()
            else
                r.concIcon.data = nil
                r.concIcon:Hide()
            end
            for k, ic in ipairs(r.finIcons) do
                local d = finishingSlots[k]
                if d then
                    ic.data = d
                    if d.itemID then
                        local have = ItemCount(d.itemID)
                        local short = have < 1
                        ic.tex:SetTexture(C_Item.GetItemIconByID(d.itemID))
                        ic.tex:SetDesaturated(short)
                        ic.tex:SetVertexColor(1, short and .35 or 1, short and .35 or 1)
                        ic:SetAlpha(dim)
                    else
                        ic.tex:SetTexture("Interface\\PaperDoll\\UI-Backpack-EmptySlot")
                        ic.tex:SetDesaturated(true)
                        ic.tex:SetVertexColor(1, 1, 1)
                        ic:SetAlpha(dim * .7)
                    end
                    Place(ic)
                    ic:Show()
                else
                    ic.data = nil
                    ic:Hide()
                end
            end
            local state = StateOf(e, claimed)
            ApplyButtonState(r.btn, state, LabelOf(state, e))
            local mine = claimed and SameID(claimed.orderID, e.order.orderID)
            local showBack = mine and state ~= "Complete" and state ~= "Wait" and state ~= "Working..." or false
            local btnWidth = math.min(STATUS_WIDTH, math.max(72, r.btn:GetFontString():GetStringWidth() + 20))
            r.btn:SetWidth(btnWidth)
            if showBack then
                local backWidth = r.back:GetFontString():GetStringWidth() + 20
                r.back:SetWidth(math.max(40, math.min(backWidth, STATUS_WIDTH - btnWidth - 4)))
            end
            r.back:SetShown(showBack)
            r:Show()
        else
            r:Hide()
        end
    end
    UpdateSortHeaders()
    if self.craftNextButton then
        claimed = GetClaimed()
        local label = L["Craft Next"]
        if claimed then
            local current = FindEntryForClaimed(claimed)
            if not current then
                label = L["Continue Order"]
            else
                local state = StateOf(current, claimed)
                if state == "Working..." then label = L["Working..."]
                elseif state == "Complete" then label = COMPLETE_ORDER_LABEL
                elseif state == "Create" then label = CraftLabel(current)
                elseif state == "Confirm" then label = L["Confirm Current"]
                elseif state == "Wait" then label = L["Working..."]
                else label = L["Continue Order"] end
            end
        elseif pendingCraft then
            label = L["Claiming..."]
        end
        self.craftNextButton:SetText(label)
        local enabled
        if claimed then
            local current = FindEntryForClaimed(claimed)
            enabled = current ~= nil and not IsLocked() and CanContinueClaimed(current, claimed)
        else
            enabled = not pendingCraft and not IsLocked() and NextCraftableEntry() ~= nil
        end
        if self.craftNextButton:IsEnabled() ~= enabled then self.craftNextButton:SetEnabled(enabled) end
    end
    self:UpdateTotals()
end

function PQ:UpdateTotals()
    self.totalsText:SetText(self.loading and #orders == 0 and L["Loading..."] or TotalsText())
    self.totalsText:SetAlpha(self.loading and 0.5 or 1)
end

local craftNextButton = CreateFrame("Button", nil, PQ, "SecureActionButtonTemplate, UIPanelButtonTemplate")
craftNextButton:SetSize(150, 22)
craftNextButton:SetPoint("TOPRIGHT", PQ, "TOPRIGHT", -12, -8)
craftNextButton:RegisterForClicks(GetCVarBool("ActionButtonUseKeyDown") and "AnyDown" or "AnyUp")
craftNextButton:SetAttribute("type", "click")
PQ.craftNextButton = craftNextButton
craftNextButton:SetText(L["Craft Next"])
craftNextButton:SetScript("PreClick", function(self, mouseButton)
    self:SetAttribute("clickbutton", nil)
    if InCombatLockdown() or IsLocked() then return end
    local claimed = GetClaimed()
    local entry = claimed and FindEntryForClaimed(claimed) or nil
    if claimed and not entry then
        self:SetAttribute("clickbutton", nil)
        Say(L["Your claimed order is not in the list yet. Click Refresh and try again."])
        return
    end
    if not claimed then entry = NextCraftableEntry() end
    if not entry then
        self:SetAttribute("clickbutton", nil)
        Say(L["No order is ready to craft. Check for missing materials, required quality and excluded orders."])
        return
    end
    PerformOrderAction(self, entry, mouseButton)
    UpdateStates()
end)
SetQueueTooltip(craftNextButton, function(self)
    GameTooltip:SetOwner(self, "ANCHOR_TOP")
    GameTooltip:SetText(L["Craft Next"])
    GameTooltip:AddLine(L["With no order claimed, claims the most profitable order you can craft right now."], .8, .8, .8, true)
    GameTooltip:AddLine(L["Click through %s, %s and %s. Orders planned with concentration craft with it."]:format(START_ORDER_LABEL, CraftLabel(), COMPLETE_ORDER_LABEL), .8, .8, .8, true)
    GameTooltip:Show()
end)

local b2 = CreateFrame("Button", nil, PQ, "UIPanelButtonTemplate")
b2:SetHeight(22); b2:SetPoint("TOPRIGHT", PQ, "TOPRIGHT", -174, -8); b2:SetText(L["Refresh"])
b2:SetWidth(math.max(80, b2:GetFontString():GetStringWidth() + 20))
b2:SetScript("OnClick", function() ResetBusy(); wipe(planCache); PQ:Request() end)
-- ---------- expansion switch ----------
local function IsSelectedExpansion(key)
    if key == ALL_EXPANSIONS then return ShowsAllExpansions() end
    return not ShowsAllExpansions() and PQ.view == key
end

local function SelectExpansion(key)
    if IsSelectedExpansion(key) then return end
    PQ.view = key
    DB().lastExpansion = key
    scroll:SetVerticalScroll(0)
    wipe(planCache)
    PQ:Request()
end

local expansionDropdown = CreateFrame("DropdownButton", nil, PQ, "WowStyle1DropdownTemplate")
PQ.expansionDropdown = expansionDropdown
expansionDropdown:SetPoint("TOPLEFT", PQ, "TOPLEFT", 12, -7)
expansionDropdown:SetWidth(180)
expansionDropdown:SetupMenu(function(_, rootDescription)
    rootDescription:CreateRadio(L["All expansions"], IsSelectedExpansion, SelectExpansion, ALL_EXPANSIONS)
    for _, info in ipairs(ExpansionsWithOrders()) do
        rootDescription:CreateRadio(info.expansionName, IsSelectedExpansion, SelectExpansion, ExpansionKey(info))
    end
end)

local totalsText = PQ:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
totalsText:SetPoint("LEFT", expansionDropdown, "RIGHT", 12, 0)
totalsText:SetPoint("RIGHT", b2, "LEFT", -8, 0)
totalsText:SetJustifyH("LEFT")
totalsText:SetWordWrap(false)
PQ.totalsText = totalsText

EventRegistry:RegisterCallback("Professions.ProfessionSelected", function()
    if PQ.awayLine then
        PQ.homeLine = SkillLineID()
        RestoreSkillLine()
    end
    requestToken = requestToken + 1
    PQ.pendingSend = nil
    PQ.expansionLoad = nil
    -- A single expansion follows the choice made in the Blizzard window.
    if PQ.view and PQ.singleExpansion and PQ.profession == CurrentProfession() then
        PQ.view = ExpansionKey(C_TradeSkillUI.GetChildProfessionInfo()) or ALL_EXPANSIONS
        DB().lastExpansion = PQ.view
    end
    if PQ:IsShown() and (PQ.awaitsProfession or not InCombatLockdown()) then
        wipe(planCache)
        -- The Blizzard window finishes its own update first.
        C_Timer.After(0, function() if PQ:IsShown() then PQ:Request() end end)
    end
end, expansionDropdown)


-- ---------- embedded in the Patron tab ----------
local body = CreateFrame("Frame", nil, PQ)
body:SetAllPoints()
body:EnableMouse(true)
local bodyBg = body:CreateTexture(nil, "BACKGROUND", nil, -8)
bodyBg:SetPoint("TOPLEFT", 3, -0.5)
bodyBg:SetPoint("BOTTOMRIGHT", -4, 0)
bodyBg:SetColorTexture(.06, .06, .06, .97)
bodyBg:SetAtlas("auctionhouse-background-index", false)
for _, child in ipairs({ PQ:GetChildren() }) do
    if child ~= body and child ~= craftNextButton and not tContains(templateChildren, child) then
        child:SetParent(body)
    end
end
for _, region in ipairs({ PQ:GetRegions() }) do
    if not tContains(templateRegions, region) then region:SetParent(body) end
end

-- ---------- ElvUI ----------
-- With ElvUI and its profession skin enabled, the buttons and the dropdown take the ElvUI style.
local elvSkinned = false
local function ApplyElvUISkin()
    if elvSkinned or InCombatLockdown() or type(ElvUI) ~= "table" then return end
    local E = unpack(ElvUI)
    local S = E and E.GetModule and E:GetModule("Skins", true)
    local blizzard = E and E.private and E.private.skins and E.private.skins.blizzard
    if not S or not blizzard then return end
    elvSkinned = true
    if not blizzard.enable or blizzard.tradeskill == false then
        Say(L["ElvUI profession skin is off, keeping the Blizzard style."])
        return
    end
    local ok, err = pcall(function()
        S:HandleButton(b2)
        S:HandleButton(craftNextButton)
        for _, r in ipairs(rows) do
            S:HandleButton(r.btn)
            S:HandleButton(r.back)
        end
        S:HandleDropDownBox(expansionDropdown, expansionDropdown:GetWidth())
    end)
    if ok then
        Say(L["ElvUI style applied."])
    else
        Say(L["ElvUI style could not be applied: %s"]:format(tostring(err)))
    end
end
PQ:HookScript("OnShow", ApplyElvUISkin)
EventUtil.RegisterOnceFrameEventAndCallback("PLAYER_ENTERING_WORLD", function()
    C_Timer.After(1, ApplyElvUISkin)
end)

-- ---------- settings panel ----------
EventUtil.ContinueOnAddOnLoaded(ADDON, function()
    local category, layout = Settings.RegisterVerticalLayoutCategory(TITLE)

    local function AddSection(name)
        if layout and CreateSettingsListSectionHeaderInitializer then
            layout:AddInitializer(CreateSettingsListSectionHeaderInitializer(name))
        end
    end

    local function AddCheckbox(variable, name, tooltip, defaultValue, getValue, setValue)
        local setting = Settings.RegisterProxySetting(category, variable, Settings.VarType.Boolean, name, defaultValue, getValue, setValue)
        Settings.CreateCheckbox(category, setting, tooltip)
    end

    AddSection(L["General"])
    local defaultExpansion = Settings.RegisterProxySetting(category, "PATRONWORKBENCH_DEFAULT_EXPANSION", Settings.VarType.String,
        L["Default expansion"], LAST_USED,
        function() return DB().defaultExpansion or LAST_USED end,
        function(value)
            DB().defaultExpansion = value
            PQ.view = nil
            if PQ:IsShown() then PQ:Request() end
        end)
    Settings.CreateDropdown(category, defaultExpansion, function()
        local container = Settings.CreateControlTextContainer()
        container:Add(LAST_USED, L["Last used"])
        container:Add(ALL_EXPANSIONS, L["All expansions"])
        for _, expansion in ipairs(EXPANSIONS) do container:Add(expansion.key, ExpansionLabel(expansion)) end
        return container:GetData()
    end, L["The orders shown when you open the profession window. An expansion without orders for the profession shows all expansions."])
    AddCheckbox("PATRONWORKBENCH_PROFIT_FILTER", L["Profit filter"],
        L["Negative-profit orders stay visible but are excluded from the plan."], true,
        function() return DB().hideNonProfitable ~= false end,
        function(value)
            DB().hideNonProfitable = value
            wipe(Ignored())
            if PQ:IsShown() then Rebuild() end
        end)
    AddCheckbox("PATRONWORKBENCH_HIDE_UNLEARNED", L["Hide unlearned recipes"],
        L["Hide orders for recipes this character has not learned."], false,
        function() return DB().hideUnlearned == true end,
        function(value)
            DB().hideUnlearned = value
            if value then scroll:SetVerticalScroll(0) end
            if PQ:IsShown() then PQ:Refresh() end
        end)
    AddCheckbox("PATRONWORKBENCH_ITEM_ICONS", L["Show item icons"],
        L["Show the crafted item's icon in front of its name."], true,
        function() return DB().showItemIcons ~= false end,
        function(value)
            DB().showItemIcons = value
            if PQ:IsShown() then PQ:Refresh() end
        end)
    AddCheckbox("PATRONWORKBENCH_ROI", L["Show profit percentage"],
        L["Show the profit as a percentage of the materials you supply, after the profit."], false,
        function() return DB().showRoi == true end,
        function(value)
            DB().showRoi = value
            if PQ:IsShown() then PQ:Refresh() end
        end)
    AddCheckbox("PATRONWORKBENCH_TOOLTIPS", L["Show tooltips"],
        L["Show tooltips for the crafted item, the rewards, the order details and the buttons."], false,
        function() return DB().showTooltips == true end,
        function(value) DB().showTooltips = value end)
    AddCheckbox("PATRONWORKBENCH_DEBUG", L["Debug messages"],
        L["Show Patron Order Workbench messages in the chat, such as why an order could not be loaded or crafted."], false,
        function() return DB().debugMessages == true end,
        function(value) DB().debugMessages = value end)

    AddSection(L["Additional Materials"])
    AddCheckbox("PATRONWORKBENCH_CONCENTRATION", L["Use concentration"],
        L["Use concentration for the required quality or when it saves material cost. Off saves it for personal orders."], true,
        function() return ConcMode() == "prefer" end,
        function(value)
            DB().concMode = value and "prefer" or "off"
            wipe(planCache)
            if PQ:IsShown() then Rebuild() end
        end)
    AddCheckbox("PATRONWORKBENCH_FINISHING", L["Add finishing reagents"],
        L["Fill free finishing slots with soulbound Resourcefulness and Ingenuity reagents from your bags and banks, best ones first for the orders you can craft with the most valuable materials. Ingenuity is used only with concentration, and a reagent that would miss the required quality is skipped. Click a reagent icon in the Materials column to change it for one order."], true,
        function() return FinishingEnabled() end,
        function(value)
            DB().finishingReagents = value and true or false
            wipe(planCache)
            if PQ:IsShown() then Rebuild() end
        end)

    Settings.RegisterAddOnCategory(category)
end)

local patronOrderType = Enum.CraftingOrderType and Enum.CraftingOrderType.Npc or 3
local selectedOrderType
local blizzardListHidden = false
local embedded = false

local function SetBlizzardListShown(browseFrame, shown)
    for _, key in ipairs({ "OrderList", "SearchButton", "FavoritesSearchButton" }) do
        local frame = browseFrame[key]
        if frame then frame:SetShown(shown) end
    end
end

local function UpdateEmbedding()
    local pf = ProfessionsFrame
    local page = pf and pf.OrdersPage
    local bf = page and page.BrowseFrame
    if not bf then return end
    local enabled = DB().embedDisabled ~= true
    local pageShown = pf:IsShown() and page:IsShown()
    local orderType = selectedOrderType or bf.orderType or page.orderType
    local browsing = enabled and pageShown and bf:IsShown() and orderType == patronOrderType or false
    if browsing ~= blizzardListHidden then
        SetBlizzardListShown(bf, not browsing)
        blizzardListHidden = browsing
    end
    if InCombatLockdown() then return end
    if not browsing then
        embedded = false
        if PQ:IsShown() then PQ:Hide() end
        return
    end
    if not embedded then
        embedded = true
        PQ:SetParent(bf)
        PQ:SetFrameStrata(bf:GetFrameStrata())
        PQ:SetFrameLevel(bf:GetFrameLevel() + 10)
        PQ:ClearAllPoints()
        PQ:SetPoint("BOTTOMRIGHT", bf, "BOTTOMRIGHT", -2, 3)
    end
    if not PQ:IsShown() then PQ:Show() end
end

local hooksInstalled = false
local function InstallHooks()
    local pf = ProfessionsFrame
    local page = pf and pf.OrdersPage
    if hooksInstalled or not (page and page.BrowseFrame) then return end
    hooksInstalled = true
    hooksecurefunc(page, "SetCraftingOrderType", function(_, orderType)
        selectedOrderType = orderType
        UpdateEmbedding()
    end)
    local ov = page.OrderView
    if ov then
        ov:HookScript("OnShow", UpdateEmbedding)
        ov:HookScript("OnHide", UpdateEmbedding)
    end
    page.BrowseFrame:HookScript("OnShow", UpdateEmbedding)
    page.BrowseFrame:HookScript("OnHide", UpdateEmbedding)
    page:HookScript("OnShow", UpdateEmbedding)
    page:HookScript("OnHide", UpdateEmbedding)
    pf:HookScript("OnShow", UpdateEmbedding)
    pf:HookScript("OnHide", UpdateEmbedding)
    pf:HookScript("OnHide", function() PQ.view = nil end)
    local complete = ov and ov.CompleteOrderButton
    if complete then
        complete:HookScript("OnShow", UpdateStates)
        complete:HookScript("OnHide", UpdateStates)
    end
    for i = 1, STATICPOPUP_NUMDIALOGS or 4 do
        local popup = _G["StaticPopup" .. i]
        if popup then
            popup:HookScript("OnShow", UpdateStates)
            popup:HookScript("OnHide", UpdateStates)
        end
    end
    UpdateEmbedding()
end

if EventUtil and EventUtil.ContinueOnAddOnLoaded then
    EventUtil.ContinueOnAddOnLoaded("Blizzard_Professions", InstallHooks)
end

InstallHooks()

-- ---------- events ----------
PQ:RegisterEvent("CRAFTINGORDERS_CLAIM_ORDER_RESPONSE")
PQ:RegisterEvent("CRAFTINGORDERS_FULFILL_ORDER_RESPONSE")
PQ:RegisterEvent("CRAFTINGORDERS_CAN_REQUEST")
PQ:RegisterEvent("BAG_UPDATE_DELAYED")
PQ:RegisterEvent("GET_ITEM_INFO_RECEIVED")
for _, ev in ipairs({
    "CRAFTINGORDERS_CLAIMED_ORDER_UPDATED",
    "CRAFTINGORDERS_CLAIMED_ORDER_ADDED",
    "CRAFTINGORDERS_CLAIMED_ORDER_REMOVED",
    "CRAFTINGORDERS_RELEASE_ORDER_RESPONSE",
    "CRAFTINGORDERS_CRAFT_ORDER_RESPONSE",
    "TRADE_SKILL_ITEM_CRAFTED_RESULT",
    "TRADE_SKILL_CRAFT_RESULT",
    "NEW_RECIPE_LEARNED",
    "CURRENCY_DISPLAY_UPDATE",
    "PLAYER_REGEN_ENABLED",
}) do
    pcall(PQ.RegisterEvent, PQ, ev)
end
for _, ev in ipairs({ "UNIT_SPELLCAST_START", "UNIT_SPELLCAST_INTERRUPTED", "UNIT_SPELLCAST_FAILED" }) do
    PQ:RegisterUnitEvent(ev, "player")
end

local lastMaterialCounts = {}
local function MaterialCountsChanged()
    local changed = false
    for _, e in ipairs(orders) do
        for _, m in ipairs(e.mats or {}) do
            local count = C_Item.GetItemCount(m.itemID, true, false, true, true) or 0
            if lastMaterialCounts[m.itemID] ~= count then
                lastMaterialCounts[m.itemID] = count
                changed = true
            end
        end
    end
    return changed
end

local function IsOrderConcentration(currencyID)
    if currencyID == nil then return false end
    for _, e in ipairs(orders) do
        if e.concentrationCurrencyID == currencyID then return true end
    end
    return currencyID == ConcentrationCurrencyID()
end

local rebuildScheduleToken = 0
local function ScheduleRebuild(delay)
    rebuildScheduleToken = rebuildScheduleToken + 1
    local token = rebuildScheduleToken
    C_Timer.After(delay or 0.2, function()
        if token ~= rebuildScheduleToken then return end
        if PQ:IsShown() then Rebuild() end
    end)
end

local function NoteClaimed(result)
    local e = pendingCraft
    if not e then return end
    local now = GetClaimed()
    local okResult = (not Enum.CraftingOrderResult) or result == nil or result == Enum.CraftingOrderResult.Ok
    if now and SameID(now.orderID, e.order.orderID) and okResult then
        pendingCraft = nil
        claimToken = claimToken + 1
        if PQ:IsShown() then PQ:Refresh() end
        return true
    end
    return false
end

PQ:SetScript("OnEvent", function(self, ev, a1, a2)
    if ev == "PLAYER_REGEN_ENABLED" then
        UpdateEmbedding()
        if self:IsShown() and self.dirty then
            self.dirty = nil
            ScheduleRebuild(0.1)
        end
        return
    end
    if ev == "UNIT_SPELLCAST_START" then
        local isTradeSkill = select(6, UnitCastingInfo("player"))
        if craftSent and isTradeSkill then craftCastGUID = a2 end
        return
    end
    if ev == "UNIT_SPELLCAST_INTERRUPTED" or ev == "UNIT_SPELLCAST_FAILED" then
        if craftSent and craftCastGUID and a2 == craftCastGUID then
            craftSent = nil
            craftCastGUID = nil
            Unlock()
            if self:IsShown() then self:Refresh() end
        end
        return
    end
    if ev == "CRAFTINGORDERS_CAN_REQUEST" then
        canRequest = true
        if self.pendingSend then
            local fn = self.pendingSend
            self.pendingSend = nil
            fn()
        end
        return
    end
    if ev == "CRAFTINGORDERS_CLAIM_ORDER_RESPONSE" then
        local result = a1
        if type(a2) == "number" and Enum.CraftingOrderResult then
            local function isResult(v)
                if type(v) ~= "number" then return false end
                for _, val in pairs(Enum.CraftingOrderResult) do
                    if val == v then return true end
                end
            end
            if not isResult(a1) and isResult(a2) then result = a2 end
        end
        local okResult = (not Enum.CraftingOrderResult) or result == nil or result == Enum.CraftingOrderResult.Ok
        if pendingCraft and okResult and not GetClaimed() then
            -- Claimed on the server, but GetClaimedOrder only returns it with CLAIMED_ORDER_ADDED.
            return
        end
        Unlock()
        if not NoteClaimed(result) then
            if pendingCraft and result ~= nil and result ~= (Enum.CraftingOrderResult and Enum.CraftingOrderResult.Ok) then
                Say(L["Could not claim the order (%s)."]:format(ResultName(result)))
            end
            pendingCraft = nil
            claimToken = claimToken + 1
            if not GetClaimed() then
                DB().pinnedClaimedOrderID = nil
                DB().pinnedClaimedOrderPosition = nil
                SortOrders()
            end
        end
        if self:IsShown() then self:Refresh() end
    elseif ev == "CRAFTINGORDERS_RELEASE_ORDER_RESPONSE" then
        Unlock()
        craftSent = nil
        wipe(planCache)
        Rebuild()
        C_Timer.After(0.5, function() if PQ:IsShown() then PQ:Request() end end)
    elseif ev == "CRAFTINGORDERS_FULFILL_ORDER_RESPONSE" and a1 == Enum.CraftingOrderResult.Ok then
        Unlock()
        local id = (type(a2) == "number" and a2) or pendingComplete
        if id then done[tostring(id)] = true end
        pendingComplete = nil
        crafted[tostring(id)] = nil
        craftSent = nil
        planCache[tostring(id)] = nil
        local removed = false
        if id then
            for i = #orders, 1, -1 do
                if SameID(orders[i].order.orderID, id) then
                    table.remove(orders, i)
                    removed = true
                    break
                end
            end
        end
        if removed then PQ:Refresh() else Rebuild() end
        C_Timer.After(0.6, function() PQ:Request() end)
    elseif ev == "CRAFTINGORDERS_FULFILL_ORDER_RESPONSE" then
        Unlock()
        Say(L["Could not complete the order (%s). Craft it first."]:format(ResultName(a1)))
        pendingComplete = nil
        C_Timer.After(0.2, function() if PQ:IsShown() then PQ:Refresh() end end)
    elseif ev == "CRAFTINGORDERS_CLAIMED_ORDER_ADDED" then
        if pendingCraft and NoteClaimed() then Unlock() end
    elseif ev == "CRAFTINGORDERS_CLAIMED_ORDER_REMOVED" then
        C_Timer.After(0.2, function() if PQ:IsShown() then PQ:Refresh() end end)
    elseif ev == "CRAFTINGORDERS_CRAFT_ORDER_RESPONSE" and craftSent and SameID(a2, craftSent)
        and a1 ~= Enum.CraftingOrderResult.Ok then
        Unlock()
        craftSent = nil
        wipe(planCache)
        Say(L["Could not craft the order (%s)."]:format(ResultName(a1)))
        if self:IsShown() then Rebuild() end
    elseif self:IsShown() and (ev == "CRAFTINGORDERS_CLAIMED_ORDER_UPDATED" or ev == "TRADE_SKILL_ITEM_CRAFTED_RESULT" or ev == "TRADE_SKILL_CRAFT_RESULT") then
        if ev == "CRAFTINGORDERS_CLAIMED_ORDER_UPDATED" then
            if pendingCraft and NoteClaimed() then Unlock() end
        else
            Unlock()
            local c = GetClaimed()
            if c and craftSent and tostring(c.orderID) == craftSent then
                crafted[tostring(c.orderID)] = true
                craftSent = nil
            end
        end
        C_Timer.After(0.3, function() if PQ:IsShown() then PQ:Refresh() end end)
    elseif ev == "NEW_RECIPE_LEARNED" and self:IsShown() then
        ScheduleRebuild(0.2)
    elseif self:IsShown() and ((ev == "BAG_UPDATE_DELAYED" and MaterialCountsChanged())
        or (ev == "CURRENCY_DISPLAY_UPDATE" and IsOrderConcentration(a1))) then
        local claimed = GetClaimed()
        local claimedID = claimed and tostring(claimed.orderID)
        -- The completed-order response refreshes the queue once. Avoid rebuilding
        -- the entire expensive plan while reagents/concentration update mid-craft.
        if claimedID and (craftSent == claimedID or crafted[claimedID]) then return end
        ScheduleRebuild(0.2)
    end
    UpdateStates()
end)
PQ:SetScript("OnShow", function() PQ:Request() end)

local function PrintHelp()
    Reply(L["Commands:"])
    print(L["  /pwb - switch between Patron Order Workbench and the Blizzard patron list"])
    print(L["  /pwb reset - clear a stuck order state (Refresh does the same)"])
end

SLASH_PATRONWORKBENCH1, SLASH_PATRONWORKBENCH2 = "/pwb", "/patronworkbench"
SlashCmdList.PATRONWORKBENCH = function(msg)
    msg = (msg or ""):gsub("^%s+", ""):gsub("%s+$", "")
    local cmd = msg:match("^(%S+)")
    cmd = cmd and cmd:lower() or ""
    if cmd == "help" then PrintHelp(); return end
    if cmd == "reset" then
        ResetBusy()
        wipe(planCache)
        Reply(L["Stuck states cleared."])
        if PQ:IsShown() then Rebuild() end
        return
    end
    if cmd ~= "" then PrintHelp(); return end
    if InCombatLockdown() then
        Reply(L["You can switch the patron list after combat."])
        return
    end
    DB().embedDisabled = DB().embedDisabled ~= true
    Reply(DB().embedDisabled and L["Showing the Blizzard patron list. Type /pwb to switch back."] or L["Showing Patron Order Workbench in the Patron tab."])
    UpdateEmbedding()
end
