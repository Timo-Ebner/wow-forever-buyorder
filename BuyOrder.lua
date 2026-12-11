-- BuyOrder: buy orders for the auction house (WoW: Forever / modern C_AuctionHouse API)
--
-- Flow:
--   1. Create orders: item + max price per unit + budget (gold).
--   2. "Scan" searches the AH for all active orders and builds a purchase queue
--      from every listing <= max price, as long as the remaining budget allows.
--   3. "Buy" (button or key binding) works through the queue.
--      Blizzard requires a real click/key press for every purchase – an addon
--      may not buy on its own. Commodities (stackable goods) are bought in
--      bulk: 1st press = request a price quote, 2nd press = confirm.
--      When the queue is empty, the next press starts a new scan.
--   4. Auto-watch: while the window is open, the addon rescans every
--      AUTO_INTERVAL seconds (as far as the server throttle allows). When it
--      finds a listing within an order, a popup asks for approval. Each
--      purchase still needs its own click in that popup.

local ADDON_NAME = ...

BINDING_HEADER_BUYORDER = "Buy Order"
BINDING_NAME_BUYORDER_BUYNEXT = "Buy next / Scan"

local COPPER_PER_GOLD = 10000
local NUM_ROWS = 8
local SEARCH_TIMEOUT = 8
local PENDING_TIMEOUT = 10
local AUTO_INTERVAL = 0.5          -- auto-watch rescan interval (seconds)
local COMMODITY_SKIP_TIME = 60     -- a skipped commodity is ignored this long
local POPUP_BUY_X, POPUP_BUY_Y = 14, 14 -- Buy button offset inside the popup
local POPUP_ARM_DELAY = 0.4        -- popup Buy button ignores clicks this long after appearing

local db
local ahOpen = false
local ui = {}
local rows = {}
local scrollOffset = 0

local state = {
	scanning = false,
	scanList = nil,
	scanIndex = 0,
	current = nil,   -- { order, token }
	queue = {},      -- purchase actions
	reserved = 0,    -- gold reserved by the queue
	pending = nil,   -- action waiting for a server response
	quote = nil,     -- { action, total } confirmed commodity price quote
	auto = false,    -- current scan was started by auto-watch
	skipped = {},    -- [auctionID] = true / ["c"..itemID] = GetTime() expiry
}

local SORTS = { { sortOrder = Enum.AuctionHouseSortOrder.Price, reverseSort = false } }

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------

local function Print(msg)
	DEFAULT_CHAT_FRAME:AddMessage("|cff33ff99BuyOrder:|r " .. tostring(msg))
end

local function Money(copper)
	copper = math.floor(copper or 0)
	if GetMoneyString then
		return GetMoneyString(copper, true)
	end
	return string.format("%dg %ds %dc", math.floor(copper / 10000), math.floor(copper / 100) % 100, copper % 100)
end

local function CopperToGoldText(copper)
	local s = string.format("%.4f", (copper or 0) / COPPER_PER_GOLD)
	s = s:gsub("0+$", ""):gsub("%.$", "")
	return s
end

-- Accepts "12", "12.5", "12,5", "12g 50s", "1g20s5c" (k = copper also works)
local function ParseMoney(text)
	if not text then return nil end
	text = strtrim(text):lower():gsub(",", ".")
	if text == "" then return nil end
	local n = tonumber(text)
	if n then
		return n >= 0 and math.floor(n * COPPER_PER_GOLD + 0.5) or nil
	end
	local total, found = 0, false
	for num, unit in text:gmatch("([%d%.]+)%s*([gsck])") do
		num = tonumber(num)
		if not num then return nil end
		found = true
		local mult = (unit == "g" and 10000) or (unit == "s" and 100) or 1
		total = total + num * mult
	end
	return found and math.floor(total + 0.5) or nil
end

local GetInstant = (C_Item and C_Item.GetItemInfoInstant) or GetItemInfoInstant

local function ParseItemID(text)
	text = strtrim(text or "")
	local id = text:match("item:(%d+)") or text:match("^(%d+)$")
	if id then return tonumber(id) end
	if text ~= "" and GetInstant then
		local iid = GetInstant(text)
		return iid
	end
end

local function ItemName(id)
	local name
	if C_Item and C_Item.GetItemNameByID then
		name = C_Item.GetItemNameByID(id)
	elseif GetItemInfo then
		name = GetItemInfo(id)
	end
	if not name and C_Item and C_Item.RequestLoadItemDataByID then
		C_Item.RequestLoadItemDataByID(id)
	end
	return name or ("Item " .. id)
end

local function ItemIcon(id)
	local icon
	if C_Item and C_Item.GetItemIconByID then
		icon = C_Item.GetItemIconByID(id)
	elseif GetItemIcon then
		icon = GetItemIcon(id)
	end
	return icon or 134400
end

local function Remaining(order)
	return math.max(0, (order.budget or 0) - (order.spent or 0))
end

local function FindOrder(itemID)
	for i, o in ipairs(db.orders) do
		if o.itemID == itemID then return o, i end
	end
end

local function RemoveAction(action)
	for i, a in ipairs(state.queue) do
		if a == action then
			tremove(state.queue, i)
			state.reserved = math.max(0, state.reserved - (a.total or 0))
			return
		end
	end
end

local Refresh -- forward

local function Status(msg)
	if ui.status then ui.status:SetText(msg or "") end
end

---------------------------------------------------------------------------
-- Scan
---------------------------------------------------------------------------

local ScanStep

local function FinishScan()
	state.scanning = false
	state.current = nil
	local n = #state.queue
	if n == 0 and state.auto then
		Status("Auto-watch: nothing at or below max price (checked " .. date("%H:%M:%S") .. ").")
	elseif n == 0 then
		Status("Scan done: nothing at or below max price.")
	else
		Status(string.format("Scan done: %d purchase step(s), total %s.", n, Money(state.reserved)))
	end
	Refresh()
end

local function Advance()
	state.current = nil
	state.scanIndex = state.scanIndex + 1
	ScanStep()
end

ScanStep = function()
	if not ahOpen then
		state.scanning = false
		return
	end
	local order = state.scanList[state.scanIndex]
	if not order then
		FinishScan()
		return
	end
	if not C_AuctionHouse.IsThrottledMessageSystemReady() then
		-- server throttle: wait briefly and retry
		C_Timer.After(0.3, function()
			if state.scanning and state.scanList and state.scanList[state.scanIndex] == order then
				ScanStep()
			end
		end)
		return
	end

	local token = {}
	state.current = { order = order, token = token }
	if not state.auto then
		Status(string.format("Scanning %d/%d: %s", state.scanIndex, #state.scanList, ItemName(order.itemID)))
	end
	Refresh()

	C_AuctionHouse.SendSearchQuery(C_AuctionHouse.MakeItemKey(order.itemID), SORTS, true)

	C_Timer.After(SEARCH_TIMEOUT, function()
		if state.current and state.current.token == token then
			Print("No search results for " .. ItemName(order.itemID) .. " (timeout).")
			Advance()
		end
	end)
end

-- observeAll: also query disabled / exhausted orders (price recording only)
-- auto: started by auto-watch (keeps the status line quiet)
local function StartScan(observeAll, auto)
	if not ahOpen then
		Print("The auction house is not open.")
		return
	end
	if state.scanning or state.pending then return end
	if state.quote then
		C_AuctionHouse.CancelCommoditiesPurchase()
	end
	wipe(state.queue)
	state.reserved = 0
	state.quote = nil
	state.scanList = {}
	for _, o in ipairs(db.orders) do
		if observeAll or (o.enabled and Remaining(o) > 0) then
			tinsert(state.scanList, o)
		end
	end
	if #state.scanList == 0 then
		Status("No active orders with budget left.")
		Refresh()
		return
	end
	state.scanning = true
	state.auto = auto and true or false
	state.scanIndex = 1
	ScanStep()
end

-- budget that may still be reserved for an order in this scan
local function Spendable(order)
	local money = GetMoney() - state.reserved
	return math.max(0, math.min(Remaining(order), money))
end

local function OnCommodityResults(itemID)
	local cur = state.current
	if not cur or cur.order.itemID ~= itemID then return end
	local order = cur.order
	if not (order.enabled and Remaining(order) > 0) then Advance() return end -- price recorded only
	local skipUntil = state.skipped["c" .. itemID]
	if skipUntil and skipUntil > GetTime() then Advance() return end -- skipped in the popup
	local limit = Spendable(order)
	local qty, total = 0, 0

	local n = C_AuctionHouse.GetNumCommoditySearchResults(itemID) or 0
	for i = 1, n do
		local r = C_AuctionHouse.GetCommoditySearchResultInfo(itemID, i)
		if not r or r.unitPrice > order.maxUnit then break end
		local avail = (r.quantity or 0) - (r.numOwnerItems or 0)
		if avail > 0 then
			local afford = math.floor((limit - total) / r.unitPrice)
			local take = math.min(avail, afford)
			if take > 0 then
				qty = qty + take
				total = total + take * r.unitPrice
			end
			if take < avail then break end
		end
	end

	if qty > 0 then
		tinsert(state.queue, { kind = "commodity", order = order, itemID = itemID, qty = qty, total = total })
		state.reserved = state.reserved + total
	end
	Advance()
end

local function OnItemResults(itemKey)
	local cur = state.current
	if not cur or not itemKey or cur.order.itemID ~= itemKey.itemID then return end
	local order = cur.order
	if not (order.enabled and Remaining(order) > 0) then Advance() return end -- price recorded only
	local candidates = {}

	local n = C_AuctionHouse.GetNumItemSearchResults(itemKey) or 0
	for i = 1, n do
		local r = C_AuctionHouse.GetItemSearchResultInfo(itemKey, i)
		if r and r.buyoutAmount and r.buyoutAmount > 0 and not r.containsOwnerItem and not r.containsAccountItem
			and not state.skipped[r.auctionID] then
			local q = math.max(1, r.quantity or 1)
			local unit = r.buyoutAmount / q
			if unit <= order.maxUnit then
				tinsert(candidates, { auctionID = r.auctionID, buyout = r.buyoutAmount, qty = q, unit = unit, link = r.itemLink })
			end
		end
	end
	table.sort(candidates, function(a, b) return a.unit < b.unit end)

	local limit = Spendable(order)
	local total = 0
	for _, c in ipairs(candidates) do
		if total + c.buyout <= limit then
			tinsert(state.queue, {
				kind = "item", order = order, itemID = order.itemID,
				auctionID = c.auctionID, total = c.buyout, qty = c.qty, link = c.link,
			})
			total = total + c.buyout
		end
	end
	state.reserved = state.reserved + total
	Advance()
end

---------------------------------------------------------------------------
-- Buying (must be triggered by a click / key press)
---------------------------------------------------------------------------

local function SetPending(action)
	state.pending = action
	C_Timer.After(PENDING_TIMEOUT, function()
		if state.pending == action then
			state.pending = nil
			action.awaitQuote = nil
			RemoveAction(action)
			if state.quote and state.quote.action == action then state.quote = nil end
			Status("No response from server – purchase skipped.")
			Refresh()
		end
	end)
end

local function BuyNext()
	if not ahOpen then
		Print("The auction house is not open.")
		return
	end
	if state.scanning then
		Status("Scan still running …")
		return
	end
	if state.pending then
		Status("Waiting for server response …")
		return
	end

	local a = state.queue[1]
	if not a then
		StartScan()
		return
	end

	if GetMoney() < a.total then
		RemoveAction(a)
		Status("Not enough gold – purchase skipped.")
		Refresh()
		return
	end

	if a.kind == "item" then
		SetPending(a)
		C_AuctionHouse.PlaceBid(a.auctionID, a.total)
		Status("Buying " .. (a.link or ItemName(a.itemID)) .. " …")
	elseif state.quote and state.quote.action == a then
		SetPending(a)
		C_AuctionHouse.ConfirmCommoditiesPurchase(a.itemID, a.qty)
		Status(string.format("Buying %dx %s …", a.qty, ItemName(a.itemID)))
	else
		a.awaitQuote = true
		SetPending(a)
		C_AuctionHouse.StartCommoditiesPurchase(a.itemID, a.qty)
		Status(string.format("Requesting price for %dx %s …", a.qty, ItemName(a.itemID)))
	end
	Refresh()
end

function BuyOrder_BuyNext()
	BuyNext()
end

-- drop the next queued purchase and ignore that listing in later scans
local function SkipNext()
	local a = state.queue[1]
	if not a or state.pending == a then return end
	if state.quote and state.quote.action == a then
		C_AuctionHouse.CancelCommoditiesPurchase()
		state.quote = nil
	end
	if a.kind == "item" then
		state.skipped[a.auctionID] = true
	else
		state.skipped["c" .. a.itemID] = GetTime() + COMMODITY_SKIP_TIME
	end
	RemoveAction(a)
	Status("Skipped.")
	Refresh()
end

local function CompletePurchase(action, cost)
	local o = action.order
	o.spent = (o.spent or 0) + cost
	o.bought = (o.bought or 0) + (action.qty or 1)
	RemoveAction(action)
	Print(string.format("Bought: %dx %s for %s (budget left: %s)",
		action.qty or 1, action.link or ItemName(action.itemID), Money(cost), Money(Remaining(o))))
end

local function OnPriceUpdated(unitPrice, totalPrice)
	local a = state.pending
	if not a or not a.awaitQuote then return end
	a.awaitQuote = nil
	state.pending = nil
	-- only buy if the server's quote is not above the planned price
	if totalPrice <= a.total and totalPrice <= Remaining(a.order) and unitPrice <= a.order.maxUnit then
		state.quote = { action = a, total = totalPrice }
		Status(string.format("Price OK: %dx %s for %s – press again to confirm.",
			a.qty, ItemName(a.itemID), Money(totalPrice)))
	else
		C_AuctionHouse.CancelCommoditiesPurchase()
		RemoveAction(a)
		Status(string.format("Price went up (%s instead of %s) – skipped. Scan again.",
			Money(totalPrice), Money(a.total)))
	end
	Refresh()
end

local function OnPriceUnavailable()
	local a = state.pending
	if not a or not a.awaitQuote then return end
	state.pending = nil
	RemoveAction(a)
	Status("No longer available – skipped.")
	Refresh()
end

local function OnCommoditySucceeded()
	local q = state.quote
	if not q then return end
	state.quote = nil
	if state.pending == q.action then state.pending = nil end
	CompletePurchase(q.action, q.total)
	Status("Purchase successful.")
	Refresh()
end

local function OnCommodityFailed()
	local q = state.quote
	if not q then return end
	state.quote = nil
	if state.pending == q.action then state.pending = nil end
	RemoveAction(q.action)
	Status("Commodity purchase failed – skipped.")
	Refresh()
end

local function OnPurchaseCompleted(auctionID)
	local a = state.pending
	if not a or a.kind ~= "item" or a.auctionID ~= auctionID then return end
	state.pending = nil
	CompletePurchase(a, a.total)
	Status("Purchase successful.")
	Refresh()
end

local function OnAHError()
	local a = state.pending
	if not a then return end
	state.pending = nil
	a.awaitQuote = nil
	if state.quote and state.quote.action == a then state.quote = nil end
	RemoveAction(a)
	Status("Purchase failed (probably already sold) – skipped.")
	Refresh()
end

---------------------------------------------------------------------------
-- UI
---------------------------------------------------------------------------

local ROW_WIDTH = 356
local NUM_RESULTS = 10
local ShowInfo, RefreshInfo, CalcItem -- info panel (defined further down)
local UpdatePopup, SetAutoWatch -- auto-watch (defined further down)
local BROWSE_SORTS = { { sortOrder = Enum.AuctionHouseSortOrder.Name, reverseSort = false } }

local function ActionLabel(a)
	if not a then
		return "Scan"
	end
	if a.kind == "item" then
		return string.format("Buy: %s for %s", ItemName(a.itemID), Money(a.total))
	end
	if state.quote and state.quote.action == a then
		return string.format("CONFIRM: %dx %s for %s", a.qty, ItemName(a.itemID), Money(state.quote.total))
	end
	return string.format("Request price: %dx %s (~%s)", a.qty, ItemName(a.itemID), Money(a.total))
end

Refresh = function()
	if not ui.frame then return end

	local total = #db.orders
	scrollOffset = math.max(0, math.min(scrollOffset, total - NUM_ROWS))
	for i = 1, NUM_ROWS do
		local row = rows[i]
		local o = db.orders[i + scrollOffset]
		if o then
			row.order = o
			row.check:SetChecked(o.enabled)
			row.icon:SetTexture(ItemIcon(o.itemID))
			row.name:SetText(ItemName(o.itemID))
			row.price:SetText(Money(o.maxUnit))
			row.budget:SetText(Money(o.spent or 0) .. " / " .. Money(o.budget))
			row:SetAlpha(o.enabled and 1 or 0.5)
			row:Show()
		else
			row.order = nil
			row:Hide()
		end
	end

	local label
	if state.scanning then
		label = string.format("Scanning … (%d/%d)", state.scanIndex, state.scanList and #state.scanList or 0)
	elseif state.pending then
		label = "Waiting for server …"
	else
		label = ActionLabel(state.queue[1])
	end
	ui.buyButton:SetText(label)

	if #state.queue > 0 then
		ui.queueText:SetText(string.format("Queue: %d step(s), total %s", #state.queue, Money(state.reserved)))
	else
		ui.queueText:SetText("Queue empty")
	end
	if ui.autoCheck then ui.autoCheck:SetChecked(db.autoWatch) end
	UpdatePopup()
end

-- Gold / silver / copper input ---------------------------------------------

local function GetMoneyInput(boxes)
	local g = tonumber(boxes.g:GetText()) or 0
	local s = tonumber(boxes.s:GetText()) or 0
	local c = tonumber(boxes.c:GetText()) or 0
	return g * 10000 + s * 100 + c
end

local function SetMoneyInput(boxes, copper)
	copper = math.floor(copper or 0)
	boxes.g:SetText(tostring(math.floor(copper / 10000)))
	boxes.s:SetText(tostring(math.floor(copper / 100) % 100))
	boxes.c:SetText(tostring(copper % 100))
end

local function ClearMoneyInput(boxes)
	for _, k in ipairs({ "g", "s", "c" }) do
		boxes[k]:SetText("")
		boxes[k]:ClearFocus()
	end
end

-- Item selection -----------------------------------------------------------

local function UpdateSelectionText()
	local id = ui.selectedItemID
	if id then
		ui.selIcon:SetTexture(ItemIcon(id))
		ui.selIcon:Show()
		ui.selText:SetText("|cff00ff00Selected:|r " .. ItemName(id) .. "  |cff888888(ID " .. id .. ")|r")
	else
		ui.selIcon:Hide()
		ui.selText:SetText("|cffff8800No item selected|r – type a name, then Enter / Search")
	end
end

local function SelectItem(itemID)
	ui.selectedItemID = itemID
	ui.ignoreTextChange = true
	ui.itemBox:SetText(ItemName(itemID))
	ui.ignoreTextChange = false
	ui.itemBox:ClearFocus()
	ui.resultsFrame:Hide()
	local o = FindOrder(itemID)
	if o then
		SetMoneyInput(ui.priceBoxes, o.maxUnit)
		SetMoneyInput(ui.budgetBoxes, o.budget)
	end
	UpdateSelectionText()
	Status("Item selected. Enter max price and budget, then save.")
	if ShowInfo then ShowInfo(itemID) end
end

local function ResultName(entry)
	if C_AuctionHouse.GetItemKeyInfo then
		local info = C_AuctionHouse.GetItemKeyInfo(entry.itemKey)
		if info and info.itemName then return info.itemName end
	end
	return ItemName(entry.itemID)
end

local function ShowResults()
	local list = ui.resultList or {}
	for i = 1, NUM_RESULTS do
		local b = ui.resultButtons[i]
		local e = list[i]
		if e then
			b.itemID = e.itemID
			b.icon:SetTexture(ItemIcon(e.itemID))
			b.name:SetText(ResultName(e))
			b.price:SetText(e.minPrice and e.minPrice > 0 and ("from " .. Money(e.minPrice)) or "")
			b:Show()
		else
			b.itemID = nil
			b:Hide()
		end
	end
	local n = math.min(#list, NUM_RESULTS)
	if n > 0 then
		ui.resultsFrame:SetHeight(n * 20 + 12)
		ui.resultsFrame:Show()
	else
		ui.resultsFrame:Hide()
	end
end

local function SearchItem()
	local text = strtrim(ui.itemBox:GetText() or "")
	if text == "" then
		Status("Please enter an item name.")
		return
	end
	-- take an item link or item ID directly
	if text:match("item:%d+") or text:match("^%d+$") then
		SelectItem(ParseItemID(text))
		return
	end
	if not ahOpen then
		local id = ParseItemID(text) -- only works for items already in the client cache
		if id then SelectItem(id) else Status("Name search only works while the auction house is open.") end
		return
	end
	if not C_AuctionHouse.IsThrottledMessageSystemReady() then
		Status("The auction house is busy – search again in a moment.")
		return
	end
	ui.pendingBrowse = text
	C_AuctionHouse.SendBrowseQuery({
		searchString = text,
		sorts = BROWSE_SORTS,
		filters = {},
		itemClassFilters = {},
	})
	Status("Searching for \"" .. text .. "\" …")
end

local function OnBrowseResults()
	local text = ui.pendingBrowse
	if not text then return end
	ui.pendingBrowse = nil

	local results = C_AuctionHouse.GetBrowseResults() or {}
	local list, seen = {}, {}
	local lower = text:lower()
	for _, r in ipairs(results) do
		local id = r.itemKey and r.itemKey.itemID
		if id and not seen[id] then
			seen[id] = true
			local e = { itemID = id, itemKey = r.itemKey, minPrice = r.minPrice }
			-- exact name matches first
			if ResultName(e):lower() == lower then
				tinsert(list, 1, e)
			else
				tinsert(list, e)
			end
		end
	end

	if #list == 1 then
		SelectItem(list[1].itemID)
		return
	end
	if #list == 0 then
		local id = ParseItemID(text)
		if id then
			SelectItem(id)
		else
			Status("Nothing found. Not listed right now? Shift-click the item instead (e.g. in chat or in your bags).")
		end
		ui.resultsFrame:Hide()
		return
	end
	ui.resultList = list
	ShowResults()
	Status(string.format("%d matches – click an item.", #list))
end

-- Saving orders -------------------------------------------------------------

local function ClearInputs()
	ui.selectedItemID = nil
	ui.ignoreTextChange = true
	ui.itemBox:SetText("")
	ui.ignoreTextChange = false
	ui.itemBox:ClearFocus()
	ClearMoneyInput(ui.priceBoxes)
	ClearMoneyInput(ui.budgetBoxes)
	UpdateSelectionText()
end

local function SaveOrder()
	local itemID = ui.selectedItemID
	if not itemID then
		local text = ui.itemBox:GetText() or ""
		if text:match("item:%d+") or text:match("^%s*%d+%s*$") then
			itemID = ParseItemID(text)
		end
	end
	if not itemID then
		SearchItem()
		Status("Please pick an item from the result list first.")
		return
	end
	local maxUnit = GetMoneyInput(ui.priceBoxes)
	local budget = GetMoneyInput(ui.budgetBoxes)
	if maxUnit <= 0 then Status("Please enter a max price per unit (gold/silver/copper).") return end
	if budget <= 0 then Status("Please enter a budget (gold/silver/copper).") return end
	if budget < maxUnit then Status("Note: the budget is lower than the max price per unit.") end

	local o = FindOrder(itemID)
	if o then
		o.maxUnit, o.budget = maxUnit, budget
		Status("Order updated: " .. ItemName(itemID))
	else
		tinsert(db.orders, { itemID = itemID, maxUnit = maxUnit, budget = budget, spent = 0, bought = 0, enabled = true })
		Status("Order created: " .. ItemName(itemID))
	end
	ClearInputs()
	Refresh()
	if ShowInfo then ShowInfo(itemID) end
end

-- Widgets -------------------------------------------------------------------

local function CreateMoneyInput(parent, label, x, y)
	local fs = parent:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
	fs:SetPoint("TOPLEFT", x, y)
	fs:SetText(label)

	local boxes = {}
	local specs = {
		{ key = "g", width = 60, letters = 7, icon = "Interface\\MoneyFrame\\UI-GoldIcon" },
		{ key = "s", width = 26, letters = 2, icon = "Interface\\MoneyFrame\\UI-SilverIcon" },
		{ key = "c", width = 26, letters = 2, icon = "Interface\\MoneyFrame\\UI-CopperIcon" },
	}
	local prev
	for _, s in ipairs(specs) do
		local eb = CreateFrame("EditBox", nil, parent, "InputBoxTemplate")
		eb:SetSize(s.width, 20)
		eb:SetAutoFocus(false)
		eb:SetNumeric(true)
		eb:SetMaxLetters(s.letters)
		if prev then
			eb:SetPoint("LEFT", prev.coin, "RIGHT", 10, 0)
		else
			eb:SetPoint("TOPLEFT", fs, "BOTTOMLEFT", 6, -2)
		end
		local coin = parent:CreateTexture(nil, "ARTWORK")
		coin:SetSize(13, 13)
		coin:SetTexture(s.icon)
		coin:SetPoint("LEFT", eb, "RIGHT", 2, 0)
		eb.coin = coin
		eb:SetScript("OnEscapePressed", eb.ClearFocus)
		eb:SetScript("OnEnterPressed", SaveOrder)
		eb:SetScript("OnTextChanged", function() if RefreshInfo then RefreshInfo() end end)
		boxes[s.key] = eb
		prev = eb
	end
	-- Tab moves gold -> silver -> copper
	boxes.g:SetScript("OnTabPressed", function() boxes.s:SetFocus() end)
	boxes.s:SetScript("OnTabPressed", function() boxes.c:SetFocus() end)
	return boxes
end

local function CreateRow(parent, i)
	local row = CreateFrame("Button", nil, parent)
	row:SetSize(ROW_WIDTH, 22)
	row:SetPoint("TOPLEFT", 12, -186 - (i - 1) * 23)
	row:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight", "ADD")

	row.check = CreateFrame("CheckButton", nil, row, "UICheckButtonTemplate")
	row.check:SetSize(22, 22)
	row.check:SetPoint("LEFT", 0, 0)
	row.check:SetScript("OnClick", function(self)
		if row.order then row.order.enabled = self:GetChecked() and true or false end
		Refresh()
	end)

	row.icon = row:CreateTexture(nil, "ARTWORK")
	row.icon:SetSize(18, 18)
	row.icon:SetPoint("LEFT", row.check, "RIGHT", 2, 0)

	row.name = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
	row.name:SetPoint("LEFT", row.icon, "RIGHT", 4, 0)
	row.name:SetWidth(100)
	row.name:SetJustifyH("LEFT")
	row.name:SetWordWrap(false)

	row.price = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
	row.price:SetPoint("LEFT", row.name, "RIGHT", 2, 0)
	row.price:SetWidth(80)
	row.price:SetJustifyH("RIGHT")

	row.budget = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
	row.budget:SetPoint("LEFT", row.price, "RIGHT", 2, 0)
	row.budget:SetWidth(100)
	row.budget:SetJustifyH("RIGHT")

	row.del = CreateFrame("Button", nil, row, "UIPanelButtonTemplate")
	row.del:SetSize(20, 18)
	row.del:SetPoint("RIGHT", 0, 0)
	row.del:SetText("x")
	row.del:SetScript("OnClick", function()
		if not row.order then return end
		local _, idx = FindOrder(row.order.itemID)
		if idx then tremove(db.orders, idx) end
		for j = #state.queue, 1, -1 do
			if state.queue[j].order == row.order and state.queue[j] ~= state.pending then
				RemoveAction(state.queue[j])
			end
		end
		Refresh()
	end)

	-- click on a row: load the order for editing
	row:SetScript("OnClick", function()
		if row.order then SelectItem(row.order.itemID) end
	end)

	row:SetScript("OnEnter", function(self)
		if not self.order then return end
		GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
		GameTooltip:SetItemByID(self.order.itemID)
		GameTooltip:AddLine(" ")
		GameTooltip:AddDoubleLine("Max price/unit", Money(self.order.maxUnit), 1, 1, 1, 1, 1, 1)
		GameTooltip:AddDoubleLine("Budget", Money(self.order.budget), 1, 1, 1, 1, 1, 1)
		GameTooltip:AddDoubleLine("Spent", Money(self.order.spent or 0), 1, 1, 1, 1, 1, 1)
		GameTooltip:AddDoubleLine("Bought (units)", tostring(self.order.bought or 0), 1, 1, 1, 1, 1, 1)
		local c = CalcItem and CalcItem(self.order.itemID)
		if c and c.profit then
			local r, g = (c.profit >= 0) and 0.3 or 1, (c.profit >= 0) and 1 or 0.3
			GameTooltip:AddLine(" ")
			GameTooltip:AddDoubleLine("Target sale (" .. c.targetSource .. ")", Money(c.target), 1, 1, 1, 1, 1, 1)
			GameTooltip:AddDoubleLine("Profit/unit after 5 % AH cut",
				(c.profit < 0 and "-" or "") .. Money(math.abs(c.profit)) .. string.format(" (%+.0f %%)", c.margin * 100),
				1, 1, 1, r, g, 0.3)
		end
		GameTooltip:AddLine("Click: edit + info panel with charts", 0.6, 0.6, 0.6)
		GameTooltip:Show()
	end)
	row:SetScript("OnLeave", function() GameTooltip:Hide() end)

	return row
end

local function CreateResultsFrame(parent)
	local rf = CreateFrame("Frame", nil, parent, "BackdropTemplate")
	rf:SetWidth(ROW_WIDTH)
	rf:SetPoint("TOPLEFT", ui.itemBox, "BOTTOMLEFT", -6, -2)
	rf:SetFrameStrata("DIALOG")
	rf:SetBackdrop({
		bgFile = "Interface\\Tooltips\\UI-Tooltip-Background",
		edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
		tile = true, tileSize = 16, edgeSize = 16,
		insets = { left = 4, right = 4, top = 4, bottom = 4 },
	})
	rf:SetBackdropColor(0, 0, 0, 0.95)
	rf:EnableMouse(true)
	rf:Hide()

	ui.resultButtons = {}
	for i = 1, NUM_RESULTS do
		local b = CreateFrame("Button", nil, rf)
		b:SetSize(ROW_WIDTH - 12, 20)
		b:SetPoint("TOPLEFT", 6, -6 - (i - 1) * 20)
		b:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight", "ADD")
		b.icon = b:CreateTexture(nil, "ARTWORK")
		b.icon:SetSize(16, 16)
		b.icon:SetPoint("LEFT", 2, 0)
		b.name = b:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
		b.name:SetPoint("LEFT", b.icon, "RIGHT", 4, 0)
		b.name:SetWidth(190)
		b.name:SetJustifyH("LEFT")
		b.name:SetWordWrap(false)
		b.price = b:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
		b.price:SetPoint("RIGHT", -4, 0)
		b.price:SetJustifyH("RIGHT")
		b:SetScript("OnClick", function(self)
			if self.itemID then SelectItem(self.itemID) end
		end)
		ui.resultButtons[i] = b
	end
	return rf
end

-- Calculator --------------------------------------------------------------
-- Numbers without a unit are gold. Money also works as "1g 50s 25c".
-- Example: "200 * 1g50s" = budget for 200 units at 1g 50s each.

local UNIT_TO_GOLD = { g = 1, s = 0.01, c = 0.0001, k = 0.0001 }

local function CalcTokenize(expr)
	expr = expr:lower():gsub(",", "."):gsub("×", "*"):gsub("÷", "/"):gsub("x", "*")
	local tokens, i, n = {}, 1, #expr
	while i <= n do
		local ch = expr:sub(i, i)
		if ch:match("%s") then
			i = i + 1
		elseif ch:match("[%d%.]") then
			local value, hadUnit = 0, false
			while true do
				local numStr = expr:match("^[%d%.]+", i)
				local num = tonumber(numStr)
				if not num then return nil, "Invalid number: " .. numStr end
				local j = i + #numStr
				local ws = expr:match("^%s*", j)
				local unit = expr:match("^[gsck]", j + #ws)
				if unit then
					value = value + num * UNIT_TO_GOLD[unit]
					hadUnit = true
					i = j + #ws + 1
				else
					value = num
					i = j
					break
				end
				-- is another money part directly following (e.g. "1g 50s")?
				local ws2 = expr:match("^%s*", i)
				if not expr:sub(i + #ws2):match("^[%d%.]+%s*[gsck]") then break end
				i = i + #ws2
			end
			tokens[#tokens + 1] = { t = "num", v = value, money = hadUnit }
		elseif ch:match("[%+%-%*/%(%)]") then
			tokens[#tokens + 1] = { t = ch }
			i = i + 1
		else
			return nil, "Unknown character: " .. ch
		end
	end
	return tokens
end

local function CalcEvaluate(expr)
	local tokens, err = CalcTokenize(expr or "")
	if not tokens then return nil, err end
	if #tokens == 0 then return nil, "" end
	local pos = 1
	local parseExpr

	local function peek() return tokens[pos] and tokens[pos].t end

	local function parseFactor()
		local tk = tokens[pos]
		if not tk then error("Incomplete expression", 0) end
		if tk.t == "-" then pos = pos + 1; return -parseFactor() end
		if tk.t == "+" then pos = pos + 1; return parseFactor() end
		if tk.t == "num" then pos = pos + 1; return tk.v end
		if tk.t == "(" then
			pos = pos + 1
			local v = parseExpr()
			if peek() ~= ")" then error("Missing closing bracket", 0) end
			pos = pos + 1
			return v
		end
		error("Unexpected token: " .. tk.t, 0)
	end

	local function parseTerm()
		local v = parseFactor()
		while peek() == "*" or peek() == "/" do
			local op = peek()
			pos = pos + 1
			local r = parseFactor()
			if op == "*" then
				v = v * r
			else
				if r == 0 then error("Division by 0", 0) end
				v = v / r
			end
		end
		return v
	end

	parseExpr = function()
		local v = parseTerm()
		while peek() == "+" or peek() == "-" do
			local op = peek()
			pos = pos + 1
			local r = parseTerm()
			v = (op == "+") and (v + r) or (v - r)
		end
		return v
	end

	local ok, res = pcall(function()
		local v = parseExpr()
		if pos <= #tokens then error("Missing operator", 0) end
		return v
	end)
	if not ok then return nil, res end
	return res
end

-- copper -> "12g 34s 56c"
local function MoneyExpr(copper)
	local neg = copper < 0
	copper = math.abs(copper)
	local g, s, c = math.floor(copper / 10000), math.floor(copper / 100) % 100, copper % 100
	local parts = {}
	if g > 0 then parts[#parts + 1] = g .. "g" end
	if s > 0 then parts[#parts + 1] = s .. "s" end
	if c > 0 then parts[#parts + 1] = c .. "c" end
	local str = #parts > 0 and table.concat(parts, " ") or "0"
	return neg and ("-(" .. str .. ")") or str
end

local function CalcUpdate(commit)
	local calc = ui.calc
	local gold, err = CalcEvaluate(calc.box:GetText())
	if gold then
		local copper = math.floor(gold * COPPER_PER_GOLD + 0.5)
		calc.result = copper
		if copper < 0 then
			calc.resultText:SetText("= -" .. Money(-copper))
		else
			calc.resultText:SetText("= " .. Money(copper))
		end
		if commit then
			calc.box:SetText(MoneyExpr(copper))
			calc.box:SetCursorPosition(#calc.box:GetText())
		end
	else
		calc.result = nil
		if commit and err and err ~= "" then
			calc.resultText:SetText("|cffff4040" .. err .. "|r")
		else
			calc.resultText:SetText("|cff888888= …|r")
		end
	end
end

local function CalcTransfer(boxes, what)
	CalcUpdate()
	local copper = ui.calc.result
	if not copper or copper <= 0 then
		Status("Calculator: no valid (positive) result.")
		return
	end
	SetMoneyInput(boxes, copper)
	Status(what .. " set to " .. Money(copper) .. ".")
end

local function CreateCalculator()
	local cf = CreateFrame("Frame", nil, ui.frame, "BackdropTemplate")
	cf:SetSize(222, 350)
	cf:SetPoint("TOPLEFT", ui.frame, "TOPRIGHT", 2, 0)
	cf:SetClampedToScreen(true)
	cf:SetFrameStrata("DIALOG")
	cf:SetBackdrop({
		bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
		edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border",
		tile = true, tileSize = 32, edgeSize = 24,
		insets = { left = 6, right = 6, top = 6, bottom = 6 },
	})
	cf:EnableMouse(true)
	cf:Hide()
	ui.calc = cf

	local title = cf:CreateFontString(nil, "OVERLAY", "GameFontNormal")
	title:SetPoint("TOP", 0, -12)
	title:SetText("Calculator")

	local close = CreateFrame("Button", nil, cf, "UIPanelCloseButton")
	close:SetPoint("TOPRIGHT", -2, -2)

	local box = CreateFrame("EditBox", nil, cf, "InputBoxTemplate")
	box:SetSize(186, 22)
	box:SetPoint("TOPLEFT", 20, -36)
	box:SetAutoFocus(false)
	box:SetScript("OnEscapePressed", box.ClearFocus)
	box:SetScript("OnEnterPressed", function() CalcUpdate(true) end)
	box:SetScript("OnTextChanged", function() CalcUpdate() end)
	cf.box = box

	cf.resultText = cf:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
	cf.resultText:SetPoint("TOPLEFT", 16, -64)
	cf.resultText:SetWidth(190)
	cf.resultText:SetJustifyH("RIGHT")

	local function Insert(text)
		box:SetFocus()
		box:Insert(text)
	end

	local keys = {
		{ { "C" }, { "←" }, { "(" }, { ")" } },
		{ { "7" }, { "8" }, { "9" }, { "÷", "/" } },
		{ { "4" }, { "5" }, { "6" }, { "×", "*" } },
		{ { "1" }, { "2" }, { "3" }, { "-" } },
		{ { "0" }, { "." }, { "=" }, { "+" } },
		{ { "|cffffd700g|r", "g" }, { "|cffc7c7cfs|r", "s" }, { "|cffeda55fc|r", "c" }, { "Price" } },
	}
	for r, rowKeys in ipairs(keys) do
		for c, key in ipairs(rowKeys) do
			local label, insert = key[1], key[2] or key[1]
			local b = CreateFrame("Button", nil, cf, "UIPanelButtonTemplate")
			b:SetSize(44, 26)
			b:SetPoint("TOPLEFT", 16 + (c - 1) * 48, -88 - (r - 1) * 30)
			b:SetText(label)
			b:SetScript("OnClick", function()
				if label == "C" then
					box:SetText("")
				elseif label == "←" then
					local t = box:GetText()
					box:SetText(t:sub(1, -2))
				elseif label == "=" then
					CalcUpdate(true)
				elseif label == "Price" then
					-- insert the current max price from the main window
					Insert(MoneyExpr(GetMoneyInput(ui.priceBoxes)))
				else
					Insert(insert)
				end
			end)
		end
	end

	local toPrice = CreateFrame("Button", nil, cf, "UIPanelButtonTemplate")
	toPrice:SetSize(92, 24)
	toPrice:SetPoint("TOPLEFT", 16, -272)
	toPrice:SetText("→ Price")
	toPrice:SetScript("OnClick", function() CalcTransfer(ui.priceBoxes, "Max price") end)

	local toBudget = CreateFrame("Button", nil, cf, "UIPanelButtonTemplate")
	toBudget:SetSize(92, 24)
	toBudget:SetPoint("TOPLEFT", 114, -272)
	toBudget:SetText("→ Budget")
	toBudget:SetScript("OnClick", function() CalcTransfer(ui.budgetBoxes, "Budget") end)

	local hint = cf:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
	hint:SetPoint("TOPLEFT", 16, -302)
	hint:SetWidth(192)
	hint:SetJustifyH("LEFT")
	hint:SetText("Numbers without a unit = gold.\nExample: 200 × 1g 50s → Budget")

	CalcUpdate()
	return cf
end

---------------------------------------------------------------------------
-- Price history (own recording: timestamp + lowest unit price)
---------------------------------------------------------------------------

local HISTORY_MIN_GAP = 10 * 60        -- at most one entry per 10 minutes
local HISTORY_MAX_AGE = 60 * 86400     -- keep 60 days
local HISTORY_MAX = 3000
local AH_CUT = 0.05
local WEEKDAYS = { "Mo", "Tu", "We", "Th", "Fr", "Sa", "Su" }

local function Weekday(t)
	local d = date("*t", t)
	return (d.wday + 5) % 7 + 1, d.hour -- Mon = 1 … Sun = 7
end

local function IsWatched(itemID)
	return FindOrder(itemID) or (db.history and db.history[itemID]) or itemID == ui.selectedItemID
end

local function RecordPrice(itemID, minPrice, qty)
	if not db or not itemID or not minPrice or minPrice <= 0 then return end
	db.history = db.history or {}
	local h = db.history[itemID]
	if not h then
		h = {}
		db.history[itemID] = h
	end
	local now = time()
	local last = h[#h]
	if last and now - last.t < HISTORY_MIN_GAP then
		last.p = math.min(last.p, minPrice)
		last.q = qty or last.q
	else
		h[#h + 1] = { t = now, p = minPrice, q = qty }
		local cutoff = now - HISTORY_MAX_AGE
		while #h > 0 and (h[1].t < cutoff or #h > HISTORY_MAX) do
			tremove(h, 1)
		end
	end
	if RefreshInfo then RefreshInfo(itemID) end
end

local function RecordCommodityResults(itemID)
	local n = C_AuctionHouse.GetNumCommoditySearchResults(itemID) or 0
	local minP, qty = nil, 0
	for i = 1, n do
		local r = C_AuctionHouse.GetCommoditySearchResultInfo(itemID, i)
		if r then
			if not minP or r.unitPrice < minP then minP = r.unitPrice end
			qty = qty + (r.quantity or 0)
		end
	end
	RecordPrice(itemID, minP, qty)
end

local function RecordItemResults(itemKey)
	if not itemKey then return end
	local n = C_AuctionHouse.GetNumItemSearchResults(itemKey) or 0
	local minP, qty = nil, 0
	for i = 1, n do
		local r = C_AuctionHouse.GetItemSearchResultInfo(itemKey, i)
		if r and r.buyoutAmount and r.buyoutAmount > 0 then
			local q = math.max(1, r.quantity or 1)
			local unit = math.floor(r.buyoutAmount / q)
			if not minP or unit < minP then minP = unit end
			qty = qty + q
		end
	end
	RecordPrice(itemKey.itemID, minP, qty)
end

local function RecordBrowseResults()
	if not db then return end
	for _, r in ipairs(C_AuctionHouse.GetBrowseResults() or {}) do
		local id = r.itemKey and r.itemKey.itemID
		if id and r.minPrice and IsWatched(id) then
			RecordPrice(id, r.minPrice, r.totalQuantity)
		end
	end
end

-- Umbral Market data (UmbralData.lua, generated by tools/umbral_sync.py) ---

local function ParseSeries(s)
	local t = {}
	if type(s) ~= "string" then return t end
	for ts, a, b, c, d in s:gmatch("(%d+),(%d*),(%d*),(%d*),(%d*);") do
		t[#t + 1] = { t = tonumber(ts), p = tonumber(a), m = tonumber(b), md = tonumber(c), q = tonumber(d) }
	end
	return t
end

local function UmbralItem(itemID)
	local data = BuyOrderUmbralData
	local u = data and data.items and data.items[itemID]
	if not u then return nil end
	if not u.parsed then
		u.hourlyPts = ParseSeries(u.hourly)
		u.dailyPts = ParseSeries(u.daily)
		u.parsed = true
	end
	return u
end

-- Analysis: heatmap cells (price relative to the average of the surrounding days),
-- daily lows and the cheapest / most expensive 3-hour windows.
-- Sources: hourly Umbral values + own scans.
local function HistoryStats(itemID)
	local own = db.history and db.history[itemID] or {}
	local u = UmbralItem(itemID)
	local entries = {}
	local nUmbral = 0
	if u then
		for _, pt in ipairs(u.hourlyPts) do
			if pt.p and pt.p > 0 then
				entries[#entries + 1] = { t = pt.t, p = pt.p }
				nUmbral = nUmbral + 1
			end
		end
	end
	for _, e in ipairs(own) do entries[#entries + 1] = e end
	if #entries == 0 then return nil end

	local daySum, dayN, dayMin = {}, {}, {}
	for _, e in ipairs(entries) do
		local dk = math.floor(e.t / 86400)
		daySum[dk] = (daySum[dk] or 0) + e.p
		dayN[dk] = (dayN[dk] or 0) + 1
		if not dayMin[dk] or e.p < dayMin[dk] then dayMin[dk] = e.p end
	end
	if u then
		for _, d in ipairs(u.dailyPts) do
			local dk = math.floor(d.t / 86400)
			if d.p and (not dayMin[dk] or d.p < dayMin[dk]) then dayMin[dk] = d.p end
		end
	end

	local cells = {}
	for wd = 1, 7 do cells[wd] = {} end
	for _, e in ipairs(entries) do
		local dk = math.floor(e.t / 86400)
		local s, n = 0, 0
		for k = dk - 3, dk + 3 do
			if daySum[k] then s, n = s + daySum[k], n + dayN[k] end
		end
		local ratio = e.p / (s / n) -- remove the price trend
		local wd, hr = Weekday(e.t)
		local c = cells[wd][hr]
		if not c then
			c = { sum = 0, n = 0 }
			cells[wd][hr] = c
		end
		c.sum, c.n = c.sum + ratio, c.n + 1
	end

	local best, worst
	for wd = 1, 7 do
		for hr = 0, 21 do
			local s, n = 0, 0
			for k = hr, hr + 2 do
				local c = cells[wd][k]
				if c then s, n = s + c.sum, n + c.n end
			end
			if n >= 2 then
				local avg = s / n
				if not best or avg < best.avg then best = { wd = wd, hr = hr, avg = avg } end
				if not worst or avg > worst.avg then worst = { wd = wd, hr = hr, avg = avg } end
			end
		end
	end

	return {
		cells = cells, dayMin = dayMin, count = #entries, nUmbral = nUmbral, nOwn = #own,
		best = best, worst = worst, last = own[#own],
	}
end

---------------------------------------------------------------------------
-- Calculation (Umbral Market data + own scans)
---------------------------------------------------------------------------

CalcItem = function(itemID)
	local c = { itemID = itemID }
	local u = UmbralItem(itemID)
	c.hasUmbral = u ~= nil
	if u then
		local cur = u.cur
		if cur then
			c.minBuyout, c.market, c.median, c.listedQty, c.curTs = cur.minp, cur.mkt, cur.med, cur.qty, cur.ts
		end
		c.regionSale, c.saleRate, c.soldPerDay = u.avgSale, u.saleRate, u.soldPerDay
		local s, n, cutoff = 0, 0, time() - 30 * 86400
		for _, d in ipairs(u.dailyPts) do
			if d.m and d.t >= cutoff then s, n = s + d.m, n + 1 end
		end
		c.avg30 = n > 0 and math.floor(s / n) or nil
	end

	c.stats = db and HistoryStats(itemID)
	-- most recent "lowest listing": own scan if newer than Umbral
	local last = c.stats and c.stats.last
	if last and (not c.curTs or last.t > c.curTs) then
		c.lowest, c.lowestQty, c.lowestAge = last.p, last.q, time() - last.t
	elseif c.minBuyout then
		c.lowest, c.lowestQty = c.minBuyout, c.listedQty
		c.lowestAge = c.curTs and (time() - c.curTs)
	end

	-- order values, otherwise the main window's input fields
	local o = FindOrder(itemID)
	if o then
		c.maxUnit, c.budget = o.maxUnit, o.budget
		c.remaining = Remaining(o)
	elseif ui.priceBoxes and ui.selectedItemID == itemID then
		local p, b = GetMoneyInput(ui.priceBoxes), GetMoneyInput(ui.budgetBoxes)
		c.maxUnit = p > 0 and p or nil
		c.budget = b > 0 and b or nil
		c.remaining = c.budget
	end

	-- target sale price: actual average sale price, otherwise market value
	if c.regionSale then
		c.target, c.targetSource = c.regionSale, "Avg sale price"
	elseif c.market then
		c.target, c.targetSource = c.market, "Market"
	elseif c.avg30 then
		c.target, c.targetSource = c.avg30, "Avg market 30d"
	end

	if c.target then
		c.net = math.floor(c.target * (1 - AH_CUT))
		c.recMax = math.floor(c.net * 0.85) -- 15 % margin for slow sell-through
	end
	if c.maxUnit and c.net then
		c.profit = c.net - c.maxUnit
		c.margin = c.profit / c.maxUnit
	end
	if c.maxUnit and c.remaining then
		c.qty = math.floor(c.remaining / c.maxUnit)
		if c.profit then c.totalProfit = c.qty * c.profit end
	end
	return c
end

---------------------------------------------------------------------------
-- Info panel
---------------------------------------------------------------------------

local info = {}
local INFO_W, INFO_H = 430, 616
local DASH = "|cff666666–|r"

local function MoneyOrDash(v)
	if not v then return DASH end
	if v < 0 then return "|cffff5050-" .. Money(-v) .. "|r" end
	return Money(v)
end

local function Num(n)
	n = math.floor(n + 0.5)
	return BreakUpLargeNumbers and BreakUpLargeNumbers(n) or tostring(n)
end

local function HeatColor(t)
	t = math.max(0, math.min(1, t))
	if t < 0.5 then
		local k = t / 0.5
		return 0.2 + 0.75 * k, 0.75 + 0.1 * k, 0.25 - 0.05 * k -- green -> yellow
	end
	local k = (t - 0.5) / 0.5
	return 0.95 - 0.05 * k, 0.85 - 0.6 * k, 0.2 -- yellow -> red
end

-- price deviation -20 % … +20 % mapped to 0 … 1
local function RatioToHeat(r) return (r - 0.8) / 0.4 end

local function FS(parent, font, x, y, w, justify)
	local fs = parent:CreateFontString(nil, "OVERLAY", font or "GameFontHighlightSmall")
	fs:SetPoint("TOPLEFT", x, y)
	if w then fs:SetWidth(w) end
	fs:SetJustifyH(justify or "LEFT")
	return fs
end

local function Section(parent, text, y)
	local fs = FS(parent, "GameFontNormal", 12, y)
	fs:SetText(text)
	local line = parent:CreateTexture(nil, "ARTWORK")
	line:SetColorTexture(1, 0.82, 0, 0.25)
	line:SetHeight(1)
	line:SetPoint("TOPLEFT", 12, y - 15)
	line:SetPoint("TOPRIGHT", -12, y - 15)
	local right = FS(parent, "GameFontDisableSmall", 200, y - 2, 218, "RIGHT")
	return right
end

local function Grid(parent, y, numRows)
	local cells = {}
	for i = 1, numRows * 2 do
		local col, r = (i - 1) % 2, math.floor((i - 1) / 2)
		local x = 12 + col * 208
		local l = FS(parent, nil, x, y - r * 15, 104)
		l:SetTextColor(0.75, 0.75, 0.75)
		l:SetWordWrap(false)
		local v = FS(parent, nil, x + 102, y - r * 15, 96, "RIGHT")
		cells[i] = { label = l, value = v }
	end
	return cells
end

local function SetGrid(cells, entries)
	for i, cell in ipairs(cells) do
		local e = entries[i]
		cell.label:SetText(e and e[1] or "")
		cell.value:SetText(e and e[2] or "")
	end
end

local function HoverFrame(parent, x, y, w, h, onEnter)
	local f = CreateFrame("Frame", nil, parent)
	f:SetPoint("TOPLEFT", x, y)
	f:SetSize(w, h)
	f:EnableMouse(true)
	f:SetScript("OnEnter", function(self)
		GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
		if onEnter(self) then GameTooltip:Show() else GameTooltip:Hide() end
	end)
	f:SetScript("OnLeave", function() GameTooltip:Hide() end)
	return f
end

local function CreateInfoPanel()
	local f = CreateFrame("Frame", "BuyOrderInfoFrame", ui.frame, "BackdropTemplate")
	f:SetSize(INFO_W, INFO_H)
	f:SetPoint("TOPRIGHT", ui.frame, "TOPLEFT", -2, 0)
	f:SetFrameStrata("DIALOG")
	f:SetClampedToScreen(true)
	f:SetBackdrop({
		bgFile = "Interface\\Tooltips\\UI-Tooltip-Background",
		edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
		tile = true, tileSize = 16, edgeSize = 16,
		insets = { left = 4, right = 4, top = 4, bottom = 4 },
	})
	f:SetBackdropColor(0.05, 0.05, 0.08, 0.96)
	f:SetBackdropBorderColor(1, 0.82, 0, 0.8)
	f:EnableMouse(true)
	f:SetMovable(true)
	f:RegisterForDrag("LeftButton")
	f:SetScript("OnDragStart", f.StartMoving)
	f:SetScript("OnDragStop", f.StopMovingOrSizing)
	f:Hide()
	info.frame = f

	local close = CreateFrame("Button", nil, f, "UIPanelCloseButton")
	close:SetPoint("TOPRIGHT", 0, 0)

	-- Header
	info.icon = f:CreateTexture(nil, "ARTWORK")
	info.icon:SetSize(32, 32)
	info.icon:SetPoint("TOPLEFT", 12, -12)
	info.name = FS(f, "GameFontNormalLarge", 52, -14, 340)
	info.sub = FS(f, "GameFontDisableSmall", 52, -34, 360)

	-- Market prices
	info.marketNote = Section(f, "Market prices", -54)
	info.marketGrid = Grid(f, -74, 4)

	-- Calculation
	info.calcNote = Section(f, "Calculation", -140)
	info.calcGrid = Grid(f, -160, 4)

	-- Price ladder (bar chart)
	Section(f, "Price comparison per unit", -226)
	info.bars = {}
	for i = 1, 5 do
		local y = -246 - (i - 1) * 15
		local b = {}
		b.label = FS(f, nil, 12, y, 124)
		b.bg = f:CreateTexture(nil, "BACKGROUND")
		b.bg:SetColorTexture(1, 1, 1, 0.06)
		b.bg:SetPoint("TOPLEFT", 138, y)
		b.bg:SetSize(200, 11)
		b.bar = f:CreateTexture(nil, "ARTWORK")
		b.bar:SetPoint("TOPLEFT", 138, y)
		b.bar:SetHeight(11)
		b.value = FS(f, nil, 340, y, 78, "RIGHT")
		info.bars[i] = b
	end

	-- Trend (daily low, 14 days)
	info.trendNote = Section(f, "Trend (daily low, 14 days)", -326)
	info.trend = {}
	local colW = math.floor((INFO_W - 24) / 14)
	for i = 1, 14 do
		local x = 12 + (i - 1) * colW
		local t = {}
		t.bg = f:CreateTexture(nil, "BACKGROUND")
		t.bg:SetColorTexture(1, 1, 1, 0.04)
		t.bg:SetPoint("BOTTOMLEFT", f, "TOPLEFT", x + 3, -398)
		t.bg:SetSize(colW - 6, 50)
		t.bar = f:CreateTexture(nil, "ARTWORK")
		t.bar:SetPoint("BOTTOMLEFT", f, "TOPLEFT", x + 3, -398)
		t.bar:SetWidth(colW - 6)
		t.label = FS(f, "GameFontDisableSmall", x, -401, colW, "CENTER")
		t.hover = HoverFrame(f, x, -346, colW, 66, function()
			if not t.dk then return false end
			GameTooltip:AddLine(WEEKDAYS[(Weekday(t.dk * 86400 + 43200))] .. date(", %Y-%m-%d", t.dk * 86400 + 43200))
			if t.value then
				GameTooltip:AddDoubleLine("Lowest listing", Money(t.value), 1, 1, 1, 1, 1, 1)
			else
				GameTooltip:AddLine("no data", 0.6, 0.6, 0.6)
			end
			return true
		end)
		info.trend[i] = t
	end

	-- Heatmap weekday x hour
	info.heatNote = Section(f, "Heatmap weekday × hour", -420)
	info.heat = {}
	local cellW, cellH, x0, y0 = 16, 11, 34, -442
	for wd = 1, 7 do
		local lbl = FS(f, "GameFontDisableSmall", 12, y0 - (wd - 1) * cellH, 20)
		lbl:SetText(WEEKDAYS[wd])
		info.heat[wd] = {}
		for hr = 0, 23 do
			local x, y = x0 + hr * cellW, y0 - (wd - 1) * cellH
			local cell = HoverFrame(f, x, y, cellW - 1, cellH - 1, function(self)
				GameTooltip:AddLine(string.format("%s, %02d:00 – %02d:00", WEEKDAYS[wd], hr, (hr + 1) % 24))
				local c = self.data
				if c then
					local pct = (c.sum / c.n - 1) * 100
					GameTooltip:AddDoubleLine("Price vs. average", string.format("%+.0f %%", pct), 1, 1, 1,
						HeatColor(RatioToHeat(c.sum / c.n)))
					GameTooltip:AddDoubleLine("Data points", tostring(c.n), 1, 1, 1, 1, 1, 1)
					GameTooltip:AddLine(pct < 0 and "→ cheap: good time to buy" or "→ expensive: good time to sell", 0.7, 0.7, 0.7)
				else
					GameTooltip:AddLine("no data", 0.6, 0.6, 0.6)
				end
				return true
			end)
			cell.tex = cell:CreateTexture(nil, "ARTWORK")
			cell.tex:SetAllPoints()
			info.heat[wd][hr] = cell
		end
	end
	for hr = 0, 21, 3 do
		local l = FS(f, "GameFontDisableSmall", x0 + hr * cellW - 4, y0 - 7 * cellH - 2, 30)
		l:SetText(string.format("%02d", hr))
	end
	-- Legend
	local ly = y0 - 7 * cellH - 16
	local lmin = FS(f, "GameFontDisableSmall", 34, ly, 70)
	lmin:SetText("cheap −20 %")
	for i = 0, 19 do
		local t = f:CreateTexture(nil, "ARTWORK")
		t:SetColorTexture(HeatColor(i / 19))
		t:SetPoint("TOPLEFT", 110 + i * 9, ly - 2)
		t:SetSize(9, 7)
	end
	local lmax = FS(f, "GameFontDisableSmall", 294, ly, 90)
	lmax:SetText("+20 % expensive")

	info.reco = FS(f, nil, 12, ly - 16, INFO_W - 24)
	info.reco:SetSpacing(2)

	-- Attribution (required by the Umbral Market terms)
	local credit = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
	credit:SetPoint("BOTTOM", 0, 8)
	credit:SetText("Data by Umbral Market  ·  umbralmarket.com/forever  ·  hourly sync, /reload to refresh")
end

local function FormatAge(sec)
	if sec < 90 then return "just now" end
	if sec < 3600 then return string.format("%d min ago", math.floor(sec / 60)) end
	return string.format("%d h ago", math.floor(sec / 3600))
end

local function WindowText(w)
	return string.format("%s %02d:00–%02d:00", WEEKDAYS[w.wd], w.hr, w.hr + 3)
end

RefreshInfo = function(onlyItemID)
	if not info.frame or not info.frame:IsShown() or not info.itemID then return end
	if onlyItemID and onlyItemID ~= info.itemID then return end
	local id = info.itemID
	local c = CalcItem(id)
	local stats = c.stats

	info.icon:SetTexture(ItemIcon(id))
	info.name:SetText(ItemName(id))
	local updated = BuyOrderUmbralData and BuyOrderUmbralData.updated
	info.sub:SetText(string.format("Item ID %d  ·  Umbral: %s", id,
		not c.hasUmbral and "|cffff5050no data yet (arrives with the next sync)|r"
			or ("|cff40ff40updated " .. FormatAge(time() - (updated or 0)) .. "|r")))

	-- Market prices
	local lowestLabel = c.lowestAge and ("Lowest (" .. FormatAge(c.lowestAge) .. ")") or "Lowest"
	SetGrid(info.marketGrid, {
		{ lowestLabel, MoneyOrDash(c.lowest) },
		{ "Listed qty", c.lowestQty and Num(c.lowestQty) or DASH },
		{ "Market value", MoneyOrDash(c.market) },
		{ "Median", MoneyOrDash(c.median) },
		{ "Avg market 30d", MoneyOrDash(c.avg30) },
		{ "Avg sale price", MoneyOrDash(c.regionSale) },
		{ "Sale rate", c.saleRate and string.format("%.1f %%", c.saleRate * 100) or DASH },
		{ "Sold/day (region)", c.soldPerDay and Num(c.soldPerDay) or DASH },
	})
	info.marketNote:SetText("Data by Umbral Market + own scans")

	-- Calculation
	local profitText = DASH
	if c.profit then
		profitText = MoneyOrDash(c.profit) .. string.format(c.profit >= 0 and " |cff40ff40%+.0f%%|r" or " |cffff5050%+.0f%%|r", c.margin * 100)
	end
	local maxText = MoneyOrDash(c.maxUnit)
	if c.maxUnit and c.recMax and c.maxUnit > c.recMax then
		maxText = "|cffff9933!|r " .. maxText
	end
	SetGrid(info.calcGrid, {
		{ "Your max price", maxText },
		{ "Target sale", MoneyOrDash(c.target) },
		{ "Net (−5 % AH cut)", MoneyOrDash(c.net) },
		{ "Profit/unit", profitText },
		{ "Units in budget", c.qty and Num(c.qty) or DASH },
		{ "Total profit", MoneyOrDash(c.totalProfit) },
		{ "Break-even buy", MoneyOrDash(c.net) },
		{ "Suggested max", c.recMax and ("|cff40ff40" .. Money(c.recMax) .. "|r") or DASH },
	})
	if not c.maxUnit then
		info.calcNote:SetText("Enter a max price to calculate")
	elseif c.targetSource then
		info.calcNote:SetText("Target = " .. c.targetSource)
	else
		info.calcNote:SetText("no sales data")
	end

	-- Price ladder
	local ladder = {
		{ "Your max price", c.maxUnit, 0.3, 0.6, 1 },
		{ "Lowest listing", c.lowest, 0.3, 0.85, 0.3 },
		{ "Market value", c.market, 0.7, 0.7, 0.7 },
		{ "Avg sale price", c.regionSale, 1, 0.82, 0 },
		{ "Net after 5 % AH cut", c.net, 1, 0.55, 0.15 },
	}
	local maxV = 0
	for _, e in ipairs(ladder) do if e[2] and e[2] > maxV then maxV = e[2] end end
	for i, b in ipairs(info.bars) do
		local e = ladder[i]
		b.label:SetText(e[1])
		b.value:SetText(MoneyOrDash(e[2]))
		if e[2] and maxV > 0 then
			b.bar:SetColorTexture(e[3], e[4], e[5], 0.85)
			b.bar:SetWidth(math.max(1, 200 * e[2] / maxV))
			b.bar:Show()
		else
			b.bar:Hide()
		end
	end

	-- Trend, 14 days
	local today = math.floor(time() / 86400)
	local lo, hi, sum, n = nil, nil, 0, 0
	for i = 1, 14 do
		local v = stats and stats.dayMin[today - 14 + i]
		if v then
			lo, hi = math.min(lo or v, v), math.max(hi or v, v)
			sum, n = sum + v, n + 1
		end
	end
	local avg = n > 0 and sum / n or nil
	for i, t in ipairs(info.trend) do
		local dk = today - 14 + i
		local v = stats and stats.dayMin[dk]
		t.dk, t.value = dk, v
		t.label:SetText(WEEKDAYS[(Weekday(dk * 86400 + 43200))])
		if v then
			local range = (hi - lo) > 0 and (hi - lo) or 1
			local h = (hi > lo) and (6 + 44 * (v - lo) / range) or 30
			t.bar:SetHeight(h)
			t.bar:SetColorTexture(HeatColor(RatioToHeat(v / avg)))
			t.bar:Show()
		else
			t.bar:Hide()
		end
	end
	info.trendNote:SetText(n > 0 and ("min " .. Money(lo) .. "  ·  max " .. Money(hi)) or "no data yet")

	-- Heatmap
	for wd = 1, 7 do
		for hr = 0, 23 do
			local cell = info.heat[wd][hr]
			local d = stats and stats.cells[wd][hr]
			cell.data = d
			if d then
				cell.tex:SetColorTexture(HeatColor(RatioToHeat(d.sum / d.n)))
			else
				cell.tex:SetColorTexture(0.15, 0.15, 0.15, 0.8)
			end
		end
	end
	info.heatNote:SetText(stats and string.format("%d h Umbral + %d own", stats.nUmbral, stats.nOwn) or "no data yet")

	-- Recommendation
	if stats and stats.count >= 10 and stats.best and stats.worst then
		info.reco:SetText(string.format(
			"|cff40ff40Buy:|r %s  (%+.0f %% vs. average)\n|cffff7040Sell:|r %s  (%+.0f %% vs. average)",
			WindowText(stats.best), (stats.best.avg - 1) * 100,
			WindowText(stats.worst), (stats.worst.avg - 1) * 100))
	else
		info.reco:SetText(string.format(
			"|cffaaaaaaNot enough data yet (%d/10). Rule of thumb:|r\n"
				.. "|cff40ff40Buy:|r Tue/Wed 06:00–09:00   |cffff7040Sell:|r Fri–Sun 19:00–22:00",
			stats and stats.count or 0))
	end
end

ShowInfo = function(itemID)
	if not ui.frame then return end
	if not info.frame then CreateInfoPanel() end
	info.itemID = itemID
	info.frame:Show()
	RefreshInfo()
end

local function CreateUI()
	if ui.frame then return end

	local ok, f = pcall(CreateFrame, "Frame", "BuyOrderFrame", UIParent, "BasicFrameTemplateWithInset")
	if not ok then
		f = CreateFrame("Frame", "BuyOrderFrame", UIParent, "BackdropTemplate")
		f:SetBackdrop({
			bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
			edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border",
			tile = true, tileSize = 32, edgeSize = 32,
			insets = { left = 8, right = 8, top = 8, bottom = 8 },
		})
	end
	ui.frame = f
	f:HookScript("OnHide", function() UpdatePopup() end) -- closing the window also closes the popup
	f:SetSize(380, 490)
	f:SetFrameStrata("HIGH")
	f:SetClampedToScreen(true)
	f:Hide()

	local title = f:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
	title:SetPoint("TOP", 0, -5)
	title:SetText("Buy Orders")

	-- Item search
	local itemLabel = f:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
	itemLabel:SetPoint("TOPLEFT", 12, -30)
	itemLabel:SetText("Search item (type a name, press Enter)")

	local itemBox = CreateFrame("EditBox", nil, f, "InputBoxTemplate")
	itemBox:SetSize(260, 20)
	itemBox:SetPoint("TOPLEFT", itemLabel, "BOTTOMLEFT", 6, -2)
	itemBox:SetAutoFocus(false)
	itemBox:SetScript("OnEscapePressed", function(self)
		self:ClearFocus()
		ui.resultsFrame:Hide()
	end)
	itemBox:SetScript("OnEnterPressed", SearchItem)
	itemBox:SetScript("OnTextChanged", function(_, userInput)
		if userInput and not ui.ignoreTextChange then
			ui.selectedItemID = nil
			UpdateSelectionText()
		end
	end)
	ui.itemBox = itemBox

	local function AcceptCursorItem()
		local kind, id = GetCursorInfo()
		if kind == "item" and id then
			ClearCursor()
			SelectItem(id)
		end
	end
	itemBox:SetScript("OnReceiveDrag", AcceptCursorItem)
	itemBox:HookScript("OnMouseDown", AcceptCursorItem)

	local searchBtn = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
	searchBtn:SetSize(80, 22)
	searchBtn:SetPoint("LEFT", itemBox, "RIGHT", 6, 0)
	searchBtn:SetText("Search")
	searchBtn:SetScript("OnClick", SearchItem)

	ui.selIcon = f:CreateTexture(nil, "ARTWORK")
	ui.selIcon:SetSize(16, 16)
	ui.selIcon:SetPoint("TOPLEFT", 14, -72)
	ui.selText = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
	ui.selText:SetPoint("TOPLEFT", 34, -74)
	ui.selText:SetWidth(330)
	ui.selText:SetJustifyH("LEFT")

	-- Price / budget in gold, silver, copper
	ui.priceBoxes = CreateMoneyInput(f, "Max price per unit", 12, -96)
	ui.budgetBoxes = CreateMoneyInput(f, "Total budget", 200, -96)

	local save = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
	save:SetSize(ROW_WIDTH - 96, 22)
	save:SetPoint("TOPLEFT", 12, -138)
	save:SetText("Save order")
	save:SetScript("OnClick", SaveOrder)

	local calcBtn = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
	calcBtn:SetSize(90, 22)
	calcBtn:SetPoint("LEFT", save, "RIGHT", 6, 0)
	calcBtn:SetText("Calculator")
	calcBtn:SetScript("OnClick", function()
		local cf = ui.calc or CreateCalculator()
		cf:SetShown(not cf:IsShown())
	end)

	local header = f:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
	header:SetPoint("TOPLEFT", 14, -170)
	header:SetText("On      Item                                    max/unit          spent / budget")

	for i = 1, NUM_ROWS do
		rows[i] = CreateRow(f, i)
	end
	f:EnableMouseWheel(true)
	f:SetScript("OnMouseWheel", function(_, delta)
		scrollOffset = scrollOffset - delta
		Refresh()
	end)

	ui.resultsFrame = CreateResultsFrame(f)

	ui.status = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
	ui.status:SetPoint("BOTTOMLEFT", 14, 96)
	ui.status:SetWidth(350)
	ui.status:SetJustifyH("LEFT")

	ui.queueText = f:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
	ui.queueText:SetPoint("BOTTOMLEFT", 14, 78)
	ui.queueText:SetWidth(240)
	ui.queueText:SetJustifyH("LEFT")

	local auto = CreateFrame("CheckButton", nil, f, "UICheckButtonTemplate")
	auto:SetSize(22, 22)
	auto:SetPoint("BOTTOMRIGHT", -92, 73)
	auto:SetScript("OnClick", function(self)
		SetAutoWatch(self:GetChecked())
	end)
	auto:SetScript("OnEnter", function(self)
		GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
		GameTooltip:SetText("Auto-watch")
		GameTooltip:AddLine("While this window is open, rescan all active orders about twice per second. "
			.. "When a listing within an order shows up, a popup asks you to approve the purchase.", 1, 1, 1, true)
		GameTooltip:Show()
	end)
	auto:SetScript("OnLeave", function() GameTooltip:Hide() end)
	local autoLabel = f:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
	autoLabel:SetPoint("LEFT", auto, "RIGHT", 2, 0)
	autoLabel:SetText("Auto-watch")
	ui.autoCheck = auto

	local scan = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
	scan:SetSize(175, 22)
	scan:SetPoint("BOTTOMLEFT", 12, 50)
	scan:SetText("Rescan")
	scan:SetScript("OnClick", function() StartScan() end)

	local reset = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
	reset:SetSize(175, 22)
	reset:SetPoint("BOTTOMRIGHT", -12, 50)
	reset:SetText("Reset spending")
	reset:SetScript("OnClick", function()
		for _, o in ipairs(db.orders) do o.spent, o.bought = 0, 0 end
		Status("Budgets reset.")
		Refresh()
	end)

	local buy = CreateFrame("Button", "BuyOrderBuyButton", f, "UIPanelButtonTemplate")
	buy:SetSize(ROW_WIDTH, 34)
	buy:SetPoint("BOTTOM", 0, 12)
	buy:SetScript("OnClick", BuyNext)
	ui.buyButton = buy

	-- shift-clicking an item (bags, chat, AH) selects it while the search field has focus
	local function InsertLinkHook(link)
		if link and ui.itemBox:HasFocus() then
			local id = ParseItemID(link)
			if id then SelectItem(id) end
		end
	end
	if ChatEdit_InsertLink then hooksecurefunc("ChatEdit_InsertLink", InsertLinkHook) end
	if ChatFrameUtil and ChatFrameUtil.InsertLink then hooksecurefunc(ChatFrameUtil, "InsertLink", InsertLinkHook) end

	UpdateSelectionText()
end

---------------------------------------------------------------------------
-- Auto-watch: periodic rescans + approval popup
---------------------------------------------------------------------------

local function HasActiveOrder()
	for _, o in ipairs(db.orders) do
		if o.enabled and Remaining(o) > 0 then return true end
	end
	return false
end

local function AutoTick()
	if not (ahOpen and db.autoWatch and ui.frame and ui.frame:IsShown()) then return end
	if state.scanning or state.pending or state.quote or #state.queue > 0 then return end
	if not HasActiveOrder() then return end
	StartScan(false, true)
end

SetAutoWatch = function(on)
	db.autoWatch = on and true or false
	if db.autoWatch then
		Status("Auto-watch on: scanning about twice per second.")
		AutoTick()
	else
		Status("Auto-watch off.")
	end
	Refresh()
end

local function CreatePopup()
	local ok, p = pcall(CreateFrame, "Frame", "BuyOrderPopup", UIParent, "BasicFrameTemplateWithInset")
	if not ok then
		p = CreateFrame("Frame", "BuyOrderPopup", UIParent, "BackdropTemplate")
		p:SetBackdrop({
			bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background",
			edgeFile = "Interface\\DialogFrame\\UI-DialogBox-Border",
			tile = true, tileSize = 32, edgeSize = 32,
			insets = { left = 8, right = 8, top = 8, bottom = 8 },
		})
	end
	p:SetSize(320, 150)
	p:SetFrameStrata("DIALOG")
	p:SetClampedToScreen(true)
	p:SetMovable(true)
	p:EnableMouse(true)
	p:RegisterForDrag("LeftButton")
	p:SetScript("OnDragStart", p.StartMoving)
	p:SetScript("OnDragStop", p.StopMovingOrSizing)
	p:Hide()
	-- the template's close button turns auto-watch off
	if p.CloseButton then
		p.CloseButton:SetScript("OnClick", function() SetAutoWatch(false) end)
	end

	local title = p:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
	title:SetPoint("TOP", 0, -5)
	title:SetText("Buy Order: listing found")

	p.icon = p:CreateTexture(nil, "ARTWORK")
	p.icon:SetSize(36, 36)
	p.icon:SetPoint("TOPLEFT", 16, -34)

	p.name = p:CreateFontString(nil, "OVERLAY", "GameFontNormal")
	p.name:SetPoint("TOPLEFT", p.icon, "TOPRIGHT", 8, 0)
	p.name:SetWidth(250)
	p.name:SetJustifyH("LEFT")
	p.name:SetWordWrap(false)

	p.detail = p:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
	p.detail:SetPoint("TOPLEFT", p.name, "BOTTOMLEFT", 0, -4)
	p.detail:SetWidth(250)
	p.detail:SetJustifyH("LEFT")

	p.buy = CreateFrame("Button", "BuyOrderPopupBuyButton", p, "UIPanelButtonTemplate")
	p.buy:SetSize(186, 26)
	p.buy:SetPoint("BOTTOMLEFT", POPUP_BUY_X, POPUP_BUY_Y)
	p.buy:SetScript("OnClick", function()
		-- the popup opens under the cursor: ignore a click that was meant for something else
		if GetTime() < (p.armedAt or 0) then return end
		BuyNext()
	end)

	p.skip = CreateFrame("Button", nil, p, "UIPanelButtonTemplate")
	p.skip:SetSize(100, 26)
	p.skip:SetPoint("BOTTOMRIGHT", -14, 14)
	p.skip:SetText("Skip")
	p.skip:SetScript("OnClick", SkipNext)

	ui.popup = p
	return p
end

UpdatePopup = function()
	local a = state.queue[1]
	local show = ahOpen and db.autoWatch and ui.frame and ui.frame:IsShown() and not state.scanning and a
	if not show then
		if ui.popup then ui.popup:Hide() end
		return
	end
	local p = ui.popup or CreatePopup()
	local qty = a.qty or 1
	local total = (state.quote and state.quote.action == a) and state.quote.total or a.total
	p.icon:SetTexture(ItemIcon(a.itemID))
	p.name:SetText(string.format("%dx %s", qty, a.link or ItemName(a.itemID)))
	local more = #state.queue - 1
	p.detail:SetText(string.format("%s per unit, %s total\nBudget left: %s%s",
		Money(total / qty), Money(total), Money(Remaining(a.order)),
		more > 0 and string.format("\n%d more listing(s) queued", more) or ""))

	if state.pending then
		p.buy:SetText("Waiting for server …")
		p.buy:Disable()
		p.skip:Disable()
	else
		if a.kind == "commodity" and state.quote and state.quote.action == a then
			p.buy:SetText("Confirm " .. Money(total))
		elseif a.kind == "commodity" then
			p.buy:SetText("Buy (get price)")
		else
			p.buy:SetText("Buy " .. Money(total))
		end
		p.buy:Enable()
		p.skip:Enable()
	end
	if not p:IsShown() then
		-- open with the Buy button centred under the mouse cursor
		local scale = p:GetEffectiveScale()
		local x, y = GetCursorPosition()
		p:ClearAllPoints()
		p:SetPoint("BOTTOMLEFT", UIParent, "BOTTOMLEFT",
			x / scale - POPUP_BUY_X - p.buy:GetWidth() / 2, y / scale - POPUP_BUY_Y - p.buy:GetHeight() / 2)
		p.armedAt = GetTime() + POPUP_ARM_DELAY
	end
	p:Show()
end

local function ShowUI()
	CreateUI()
	local f = ui.frame
	f:ClearAllPoints()
	if AuctionHouseFrame and AuctionHouseFrame:IsShown() then
		f:SetPoint("TOPLEFT", AuctionHouseFrame, "TOPRIGHT", 4, 0)
	else
		f:SetPoint("CENTER")
	end
	f:Show()
	Refresh()
end

---------------------------------------------------------------------------
-- Events
---------------------------------------------------------------------------

local function ResetState()
	if state.quote then C_AuctionHouse.CancelCommoditiesPurchase() end
	state.scanning = false
	state.scanList = nil
	state.current = nil
	state.pending = nil
	state.quote = nil
	state.reserved = 0
	state.auto = false
	wipe(state.queue)
	wipe(state.skipped)
	ui.pendingBrowse = nil
end

local handlers = {}

function handlers.ADDON_LOADED(name)
	if name ~= ADDON_NAME then return end
	BuyOrderDB = BuyOrderDB or {}
	db = BuyOrderDB
	db.orders = db.orders or {}
	db.history = db.history or {}
	if db.autoWatch == nil then db.autoWatch = true end
end

local function AutoObserve()
	-- record prices of all orders (for heatmap / trend), buys nothing
	if ahOpen and not state.scanning and not state.pending and #state.queue == 0 and #db.orders > 0 then
		StartScan(true)
	end
end

function handlers.AUCTION_HOUSE_SHOW()
	ahOpen = true
	ShowUI()
	Status("Ready. Click the big button to start a scan.")
	C_Timer.After(3, AutoObserve)
	if not ui.observeTicker then
		ui.observeTicker = C_Timer.NewTicker(15 * 60, AutoObserve)
	end
	if not ui.autoTicker then
		ui.autoTicker = C_Timer.NewTicker(AUTO_INTERVAL, AutoTick)
	end
end

function handlers.AUCTION_HOUSE_CLOSED()
	ahOpen = false
	ResetState()
	if ui.autoTicker then
		ui.autoTicker:Cancel()
		ui.autoTicker = nil
	end
	if ui.popup then ui.popup:Hide() end
	if ui.frame then
		ui.resultsFrame:Hide()
		ui.frame:Hide()
	end
end

function handlers.AUCTION_HOUSE_BROWSE_RESULTS_UPDATED() RecordBrowseResults() OnBrowseResults() end
function handlers.COMMODITY_SEARCH_RESULTS_UPDATED(itemID) RecordCommodityResults(itemID) OnCommodityResults(itemID) end
function handlers.ITEM_SEARCH_RESULTS_UPDATED(itemKey) RecordItemResults(itemKey) OnItemResults(itemKey) end
function handlers.COMMODITY_PRICE_UPDATED(unit, total) OnPriceUpdated(unit, total) end
function handlers.COMMODITY_PRICE_UNAVAILABLE() OnPriceUnavailable() end
function handlers.COMMODITY_PURCHASE_SUCCEEDED() OnCommoditySucceeded() end
function handlers.COMMODITY_PURCHASE_FAILED() OnCommodityFailed() end
function handlers.AUCTION_HOUSE_PURCHASE_COMPLETED(auctionID) OnPurchaseCompleted(auctionID) end
function handlers.AUCTION_HOUSE_SHOW_ERROR() OnAHError() end

local function OnItemDataLoaded()
	if not ui.frame or not ui.frame:IsShown() then return end
	Refresh()
	UpdateSelectionText()
	if ui.resultsFrame:IsShown() then ShowResults() end
end
handlers.GET_ITEM_INFO_RECEIVED = OnItemDataLoaded
handlers.ITEM_KEY_ITEM_INFO_RECEIVED = OnItemDataLoaded

local events = CreateFrame("Frame")
for event in pairs(handlers) do
	pcall(events.RegisterEvent, events, event)
end
events:SetScript("OnEvent", function(_, event, ...)
	handlers[event](...)
end)

---------------------------------------------------------------------------
-- Slash commands
---------------------------------------------------------------------------

SLASH_BUYORDER1 = "/buyorder"
SLASH_BUYORDER2 = "/bo"
SlashCmdList.BUYORDER = function(msg)
	msg = strtrim(msg or ""):lower()
	if msg == "buy" then
		BuyNext()
	elseif msg == "scan" then
		StartScan()
	elseif msg == "auto" then
		SetAutoWatch(not db.autoWatch)
	elseif ui.frame and ui.frame:IsShown() then
		ui.frame:Hide()
	else
		ShowUI()
		if not ahOpen then
			Status("Auction house not open – you can still edit your orders.")
		end
	end
end
