-- TwitchEmotes+ : UI/Picker.lua
-- Three separate dropdowns at the top: "Twitch Emote", "Kaomoji" and "Yahoo".
-- Each opens a scrolling menu of containers (emote packs / categories). The
-- chosen container fills a virtualized grid below (only ~80 buttons exist
-- however many emotes there are). Search, recent items, ASCII-only kaomoji.
--
-- Twitch priority: a Yahoo code is checked against every Twitch emote code
-- (exact match, then ignoring case). On a match the Yahoo icon is deleted from
-- the Yahoo dropdown (the emote lives under Twitch Emote) and the footer says
-- how many were removed.
--
-- NewPicker(deps) takes everything it needs by injection and touches no
-- upstream global; deps = { catalog, kaomoji, yahoo, resolver, inserter,
-- clipboard, editBox, db, print }.
--
-- Script handlers read both positional args and the this/arg1 globals, so they
-- work whether or not ClassicAPI's modern script args are switched on.

local TEP = TwitchEmotesPlus

local POOL = 80
local GRID_W, GRID_H = 360, 288
local MENU_ROWS, MENU_ROW_H, MENU_W = 12, 18, 196
local LAYOUTS = {
	emote = { cols = 10, cw = 36,  ch = 36 },
	kao   = { cols = 3,  cw = 120, ch = 24 },
	yahoo = { cols = 5,  cw = 72,  ch = 40 },
}
for _, L in pairs(LAYOUTS) do L.rows = math.floor(GRID_H / L.ch) end

local GROUPS = { "emote", "kao", "yahoo" }
local GROUP_LABEL = { emote = "Twitch Emote", kao = "Kaomoji", yahoo = "Yahoo" }
local GROUP_NOUN  = { emote = "emotes", kao = "kaomoji", yahoo = "Yahoo codes" }
local RECENT_KEY  = { emote = "recentEmotes", kao = "recentKao", yahoo = "recentYahoo" }
local FAV_KEY     = { emote = "favEmotes", kao = "favKao", yahoo = "favYahoo" }
local RECENT_MAX = 30

local PANEL_BACKDROP = {
	bgFile = "Interface\\Buttons\\WHITE8X8",
	edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
	tile = true, tileSize = 8, edgeSize = 12,
	insets = { left = 3, right = 3, top = 3, bottom = 3 },
}

local PFUI_BACKDROP = {
	bgFile = "Interface\\Buttons\\WHITE8X8",
	edgeFile = "Interface\\Buttons\\WHITE8X8",
	tile = true, tileSize = 8, edgeSize = 1,
	insets = { left = 0, right = 0, top = 0, bottom = 0 },
}

local STAR_ICON = "Interface\\TargetingFrame\\UI-RaidTargetingIcon_1"

-- ── sprite-sheet animation (same frame layout the upstream animator uses) ────
local function frameNumber(a, t)
	if a.pingpong and a.nFrames > 1 then
		local span = a.nFrames - 1
		local v = math.floor((t * a.framerate) % (span * 2))
		if v >= a.nFrames then v = (span * 2) - v end
		return v
	end
	return math.floor((t * a.framerate) % a.nFrames)
end

local function cropToFrame(tex, a, t)
	local cols = math.floor(a.imageWidth / a.frameWidth)
	if cols < 1 then cols = 1 end
	local n = frameNumber(a, t)
	local left = (n % cols) * a.frameWidth
	local top = math.floor(n / cols) * a.frameHeight
	tex:SetTexCoord(left / a.imageWidth, (left + a.frameWidth) / a.imageWidth,
	                top / a.imageHeight, (top + a.frameHeight) / a.imageHeight)
end

-- ── a vertical scroller: slider + mouse wheel, offset counted in rows ────────
local function NewScroll(parent, width, height, onChange)
	local s = { offset = 0, max = 0 }
	local f = CreateFrame("Frame", nil, parent)
	f:SetWidth(width)
	f:SetHeight(height)
	f:EnableMouseWheel(true)
	s.frame = f

	local sl = CreateFrame("Slider", nil, f)
	sl:SetWidth(14)
	sl:SetPoint("TOPRIGHT", f, "TOPRIGHT", 0, 0)
	sl:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", 0, 0)
	sl:SetOrientation("VERTICAL")
	sl:SetMinMaxValues(0, 0)
	sl:SetValueStep(1)
	sl:SetValue(0)
	sl:SetBackdrop({ bgFile = "Interface\\Buttons\\WHITE8X8", tile = true, tileSize = 8 })
	sl:SetBackdropColor(0.15, 0.15, 0.18, 0.8)
	sl:SetThumbTexture("Interface\\Buttons\\UI-ScrollBar-Knob")
	local thumb = sl:GetThumbTexture()
	if thumb then thumb:SetWidth(14); thumb:SetHeight(24) end
	sl:Hide()
	s.slider = sl

	local function clamp(v)
		v = math.floor(v + 0.5)
		if v < 0 then v = 0 elseif v > s.max then v = s.max end
		return v
	end

	function s:SetOffset(v, silent)
		v = clamp(v)
		local changed = (v ~= self.offset)
		self.offset = v
		self.syncing = true
		sl:SetValue(v)
		self.syncing = nil
		if changed and not silent and onChange then onChange(v) end
	end

	-- m = how many rows can be scrolled past the visible window (0 = no scrolling)
	function s:SetMax(m)
		self.max = m
		sl:SetMinMaxValues(0, m)
		if m > 0 then sl:Show() else sl:Hide() end
		if self.offset > m then self:SetOffset(m, true) end
	end

	sl:SetScript("OnValueChanged", function(a, b)
		if s.syncing then return end
		local v = b or arg1
		if v then s:SetOffset(v) end
	end)
	f:SetScript("OnMouseWheel", function(a, b)
		local d = b or arg1
		if d then s:SetOffset(s.offset - d) end
	end)
	return s
end

-- ── picker ───────────────────────────────────────────────────────────────────
function TEP.NewPicker(deps)
	local P = {}
	local db = deps.db

	local cat            -- emote catalog
	local lcMap = {}     -- lower-case Twitch code -> catalog item (for Yahoo priority)
	local views = {}     -- every selectable container, all groups
	local yahooHidden = {}   -- Yahoo codes removed because a Twitch emote has the same code
	local byText = { kao = {}, yahoo = {} }
	local allOf  = { kao = {}, yahoo = {} }
	local favSet = { emote = {}, kao = {}, yahoo = {} }
	local cur            -- selected container
	local query = ""
	local shown = {}     -- items currently in the grid (after search)
	local layoutKind
	local stash          -- chat text saved so a closed edit box can be restored
	local suppress

	-- frame ------------------------------------------------------------------
	local frame = CreateFrame("Frame", "TwitchEmotesPlusPicker", UIParent)
	frame:SetWidth(404)
	frame:SetHeight(436)
	frame:SetFrameStrata("DIALOG")
	frame:SetClampedToScreen(true)
	frame:SetMovable(true)
	frame:EnableMouse(true)
	frame:RegisterForDrag("LeftButton")
	frame:SetBackdrop(PANEL_BACKDROP)
	frame:SetBackdropColor(0.06, 0.06, 0.08, 0.96)
	frame:SetBackdropBorderColor(1, 1, 1, 1)
	frame:SetScript("OnDragStart", function() frame:StartMoving() end)
	frame:SetScript("OnDragStop", function()
		frame:StopMovingOrSizing()
		P.moved = true
		local point, _, relPoint, x, y = frame:GetPoint(1)
		if point and relPoint and x and y then
			db.pos = { point, relPoint, math.floor(x + 0.5), math.floor(y + 0.5) }
		end
	end)
	frame:Hide()
	if UISpecialFrames then table.insert(UISpecialFrames, "TwitchEmotesPlusPicker") end
	P.frame = frame

	local title = frame:CreateFontString(nil, "OVERLAY", "GameFontNormal")
	title:SetPoint("TOPLEFT", frame, "TOPLEFT", 14, -12)
	title:SetText("Emote picker")

	local close = CreateFrame("Button", nil, frame, "UIPanelCloseButton")
	close:SetPoint("TOPRIGHT", frame, "TOPRIGHT", -2, -2)

	-- grid pool + scroller are declared first so menus and views can use them ---
	local cells = {}
	local gridScroll
	local RefreshGrid
	local Recompute
	local hasAnim = false
	local clock, acc = 0, 0

	-- dropdown buttons ---------------------------------------------------------
	local function NewDropButton(x)
		local b = CreateFrame("Button", nil, frame)
		b:SetWidth(126)
		b:SetHeight(22)
		b:SetPoint("TOPLEFT", frame, "TOPLEFT", x, -34)
		b:SetBackdrop(PANEL_BACKDROP)
		b:SetHighlightTexture("Interface\\Buttons\\ButtonHilight-Square", "ADD")
		local t = b:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
		t:SetPoint("LEFT", b, "LEFT", 8, 0)
		t:SetPoint("RIGHT", b, "RIGHT", -22, 0)
		t:SetJustifyH("LEFT")
		local arrow = b:CreateTexture(nil, "OVERLAY")
		arrow:SetWidth(18)
		arrow:SetHeight(18)
		arrow:SetPoint("RIGHT", b, "RIGHT", -2, 0)
		arrow:SetTexture("Interface\\Buttons\\UI-ScrollBar-ScrollDownButton-Up")
		b.text = t
		b:RegisterForClicks("LeftButtonUp")
		return b
	end
	local dropBtn = {
		emote = NewDropButton(14),
		kao   = NewDropButton(144),
		yahoo = NewDropButton(274),
	}

	-- the active group's button turns gold; the container name is in the footer
	local function updateButtons()
		for _, kind in ipairs(GROUPS) do
			local b = dropBtn[kind]
			b.text:SetText(GROUP_LABEL[kind])
			if cur and cur.kind == kind then
				b.text:SetTextColor(1, 0.82, 0)
				b:SetBackdropColor(0.22, 0.18, 0.05, 0.95)
				b:SetBackdropBorderColor(1, 0.82, 0, 1)
			else
				b.text:SetTextColor(0.85, 0.85, 0.85)
				b:SetBackdropColor(0.12, 0.12, 0.15, 0.95)
				b:SetBackdropBorderColor(0.6, 0.6, 0.6, 1)
			end
		end
	end

	-- search + footer + ascii --------------------------------------------------
	local searchLabel = frame:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
	searchLabel:SetPoint("TOPLEFT", frame, "TOPLEFT", 14, -65)
	searchLabel:SetText("Search")

	local search = CreateFrame("EditBox", "TwitchEmotesPlusSearch", frame, "InputBoxTemplate")
	search:SetPoint("TOPLEFT", frame, "TOPLEFT", 66, -59)
	search:SetWidth(282)
	search:SetHeight(20)
	search:SetAutoFocus(false)
	search:SetMaxLetters(40)

	local clearBtn = CreateFrame("Button", nil, frame)
	clearBtn:SetWidth(18)
	clearBtn:SetHeight(18)
	clearBtn:SetPoint("LEFT", search, "RIGHT", 4, 0)
	clearBtn:SetHighlightTexture("Interface\\Buttons\\ButtonHilight-Square", "ADD")
	local clearLbl = clearBtn:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
	clearLbl:SetAllPoints(clearBtn)
	clearLbl:SetText("x")
	clearBtn:Hide()

	local footer = frame:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
	footer:SetPoint("BOTTOMLEFT", frame, "BOTTOMLEFT", 14, 32)
	footer:SetWidth(376)
	footer:SetJustifyH("LEFT")
	footer:SetTextColor(0.7, 0.7, 0.7)

	local ascii = CreateFrame("CheckButton", "TwitchEmotesPlusASCII", frame, "UICheckButtonTemplate")
	ascii:SetPoint("BOTTOMLEFT", frame, "BOTTOMLEFT", 8, 4)
	ascii:SetWidth(24)
	ascii:SetHeight(24)
	local asciiText = _G["TwitchEmotesPlusASCIIText"]
	if asciiText then asciiText:SetText("ASCII-only kaomoji") end

	-- grid cells ---------------------------------------------------------------
	-- a lone pipe in displayed text would be read as an escape; "||" shows one
	local function disp(text) return (string.gsub(text, "|", "||")) end

	local function emoteOf(b)
		if b.kind == "emote" then return b.item end
		return nil
	end

	local function textOf(b)
		if not b.item then return nil end
		local em = emoteOf(b)
		if em then return em.code end
		return b.item.text
	end

	local function remember(kind, text)
		local key = RECENT_KEY[kind]
		local list = db[key]
		if not list then list = {}; db[key] = list end
		for i = #list, 1, -1 do
			if list[i] == text then table.remove(list, i) end
		end
		table.insert(list, 1, text)
		while #list > RECENT_MAX do table.remove(list) end
	end

	local function rebuildFavSets()
		for _, kind in ipairs(GROUPS) do
			local set = {}
			local list = db[FAV_KEY[kind]]
			if type(list) == "table" then
				for i = 1, #list do set[list[i]] = true end
			end
			favSet[kind] = set
		end
	end

	local function isFav(kind, key)
		return key and favSet[kind] and favSet[kind][key] and true or false
	end

	local function toggleFav(kind, key)
		local fkey = FAV_KEY[kind]
		local list = db[fkey]
		if not list then list = {}; db[fkey] = list end
		if favSet[kind][key] then
			favSet[kind][key] = nil
			for i = #list, 1, -1 do
				if list[i] == key then table.remove(list, i) end
			end
			return false
		else
			favSet[kind][key] = true
			table.insert(list, 1, key)
			return true
		end
	end

	local function onCellClick(b, button)
		local text = textOf(b)
		if not text then return end
		local btn = button or arg1
		if btn == "RightButton" then
			local favKey = (b.kind == "emote") and text or b.item.text
			local added = toggleFav(b.kind, favKey)
			if b.fav then
				if added then b.fav:Show() else b.fav:Hide() end
			end
			if cur and cur.fav then Recompute() end
			if GameTooltip:IsOwned(b) then
				GameTooltip:Hide()
				b:GetScript("OnEnter")()
			end
			return
		end
		if IsShiftKeyDown() then
			if deps.clipboard.Available() then
				deps.clipboard.Copy(text)
				deps.print("copied " .. disp(text) .. " to the clipboard")
			else
				deps.print("clipboard unavailable (needs ClassicAPI)")
			end
			return
		end
		-- a literal pipe travels as "||" in WoW chat, so insert that form (copying keeps one)
		local wireText = (string.gsub(text, "|", "||"))
		deps.inserter.Insert(wireText .. " ", stash)
		stash = nil
		-- recents of the text groups are keyed by the original code, not the emote that replaced it
		remember(b.kind, (b.kind == "emote") and text or b.item.text)
		if cur and cur.recent then Recompute() end
	end

	local function onCellEnter(b)
		if not b.item then return end
		local favKey = (b.kind == "emote") and b.item.code or b.item.text
		GameTooltip:SetOwner(b, "ANCHOR_RIGHT")
		if b.kind == "emote" then
			GameTooltip:SetText(b.item.code, 1, 0.82, 0)
			if b.item.pack then GameTooltip:AddLine("Pack: " .. b.item.pack, 0.6, 0.8, 1) end
		else
			GameTooltip:SetText(b.item.label or GROUP_LABEL[b.kind], 1, 0.82, 0)
			GameTooltip:AddLine(disp(b.item.text), 1, 1, 1)
		end
		GameTooltip:AddLine("Click: insert. Shift-click: copy.", 0.7, 0.7, 0.7)
		GameTooltip:AddLine(isFav(b.kind, favKey) and "Right-click: remove favorite." or "Right-click: favorite.", 0.7, 0.7, 0.7)
		GameTooltip:Show()
	end

	local function showImage(b, tx, w, h)
		b.ico:SetWidth(w)
		b.ico:SetHeight(h)
		b.ico:SetTexture(tx.path)
		b.ico:SetTexCoord(tx.l, tx.r, tx.t, tx.b)
		b.anim = tx.anim
		if b.anim then cropToFrame(b.ico, b.anim, clock) end
		b.ico:Show()
	end

	local function bindCell(b, item, kind)
		b.item, b.kind = item, kind
		local em = emoteOf(b)
		if em then
			b.lbl:Hide()
			local tx = deps.resolver.Resolve(em.key)
			if tx then
				showImage(b, tx, 28, 28)
			else
				b.anim = nil
				b.ico:Hide()
			end
		elseif kind == "yahoo" and item.img then
			-- Yahoo's own art: up to 2x its native size, smaller for wide or tall images
			b.lbl:Hide()
			local im = item.img
			local f = math.min(2, 66 / im.fw, 36 / im.fh)
			showImage(b, im, math.floor(im.fw * f + 0.5), math.floor(im.fh * f + 0.5))
		else
			b.anim = nil
			b.ico:Hide()
			b.lbl:SetText(disp(item.text))
			b.lbl:Show()
		end
		local favKey = (kind == "emote") and item.code or item.text
		if b.fav then
			if isFav(kind, favKey) then b.fav:Show() else b.fav:Hide() end
		end
	end

	RefreshGrid = function()
		local L = LAYOUTS[layoutKind or "emote"]
		local first = gridScroll.offset * L.cols
		local visible = L.cols * L.rows
		hasAnim = false
		for i = 1, POOL do
			local b = cells[i]
			local item = (i <= visible) and shown[first + i] or nil
			if item then
				bindCell(b, item, cur.kind)
				if b.anim then hasAnim = true end
				b:Show()
			else
				b.item, b.anim = nil, nil
				b:Hide()
			end
		end
	end

	gridScroll = NewScroll(frame, GRID_W + 18, GRID_H, function() RefreshGrid() end)
	gridScroll.frame:SetPoint("TOPLEFT", frame, "TOPLEFT", 10, -88)

	for i = 1, POOL do
		local b = CreateFrame("Button", nil, gridScroll.frame)
		cells[i] = b
		b:Hide()
		b:SetHighlightTexture("Interface\\Buttons\\ButtonHilight-Square")
		local ico = b:CreateTexture(nil, "ARTWORK")
		ico:SetWidth(28)
		ico:SetHeight(28)
		ico:SetPoint("CENTER", b, "CENTER", 0, 0)
		local lbl = b:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
		lbl:SetPoint("LEFT", b, "LEFT", 4, 0)
		lbl:SetPoint("RIGHT", b, "RIGHT", -2, 0)
		lbl:SetJustifyH("LEFT")
		local fav = b:CreateTexture(nil, "OVERLAY")
		fav:SetWidth(10)
		fav:SetHeight(10)
		fav:SetPoint("TOPRIGHT", b, "TOPRIGHT", -1, -1)
		fav:SetTexture(STAR_ICON)
		fav:Hide()
		b.ico, b.lbl, b.fav = ico, lbl, fav
		b:RegisterForClicks("LeftButtonUp", "RightButtonUp")
		b:SetScript("OnClick", function(self, button) onCellClick(b, button) end)
		b:SetScript("OnEnter", function() onCellEnter(b) end)
		b:SetScript("OnLeave", function() GameTooltip:Hide() end)
	end

	local function applyLayout(kind)
		if layoutKind == kind then return end
		layoutKind = kind
		local L = LAYOUTS[kind]
		for i = 1, POOL do
			local b = cells[i]
			local idx = i - 1
			b:ClearAllPoints()
			b:SetPoint("TOPLEFT", gridScroll.frame, "TOPLEFT",
			           (idx % L.cols) * L.cw, -math.floor(idx / L.cols) * L.ch)
			b:SetWidth(L.cw)
			b:SetHeight(L.ch)
		end
	end

	-- animate the visible sprite-sheet icons (~30 fps; only runs while shown)
	frame:SetScript("OnUpdate", function(a, b)
		if not hasAnim then return end
		local el = b or arg1 or 0
		clock = clock + el
		acc = acc + el
		if acc < 0.033 then return end
		acc = 0
		for i = 1, POOL do
			local c = cells[i]
			if c.anim and c:IsShown() then cropToFrame(c.ico, c.anim, clock) end
		end
	end)

	-- dropdown menu (a scrolling list of containers) ---------------------------
	local menu = CreateFrame("Frame", "TwitchEmotesPlusMenu", UIParent)
	menu:SetFrameStrata("FULLSCREEN_DIALOG")
	menu:SetWidth(MENU_W + 26)
	menu:SetHeight(MENU_ROWS * MENU_ROW_H + 12)
	menu:SetBackdrop(PANEL_BACKDROP)
	menu:SetBackdropColor(0.05, 0.05, 0.07, 0.98)
	menu:SetBackdropBorderColor(1, 0.82, 0, 1)
	menu:EnableMouse(true)
	menu:Hide()

	-- full-screen click catcher that sits between the picker and the menu
	local catcher = CreateFrame("Button", nil, UIParent)
	catcher:SetFrameStrata("FULLSCREEN")
	catcher:SetAllPoints(UIParent)
	catcher:EnableMouse(true)
	catcher:Hide()

	local menuItems, menuGroup = {}, nil
	local menuRows = {}
	local menuScroll
	local SelectView

	local function RefreshMenu()
		local off = menuScroll.offset
		for i = 1, MENU_ROWS do
			local row = menuRows[i]
			local v = menuItems[off + i]
			if v then
				row.view = v
				row.text:SetText(v.header or v.label or v.name)
				if v.header then
					row.text:SetTextColor(0.7, 0.7, 0.7)
					row.sel:Hide()
				elseif v == cur then
					row.text:SetTextColor(1, 1, 1)
					row.sel:Show()
				else
					row.text:SetTextColor(0.85, 0.85, 0.85)
					row.sel:Hide()
				end
				row:Show()
			else
				row.view = nil
				row:Hide()
			end
		end
	end

	menuScroll = NewScroll(menu, MENU_W + 18, MENU_ROWS * MENU_ROW_H, function() RefreshMenu() end)
	menuScroll.frame:SetPoint("TOPLEFT", menu, "TOPLEFT", 6, -6)

	local function CloseMenu()
		menu:Hide()
		catcher:Hide()
		menuGroup = nil
	end

	for i = 1, MENU_ROWS do
		local row = CreateFrame("Button", nil, menuScroll.frame)
		row:SetWidth(MENU_W)
		row:SetHeight(MENU_ROW_H)
		row:SetPoint("TOPLEFT", menuScroll.frame, "TOPLEFT", 0, -(i - 1) * MENU_ROW_H)
		row:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight", "ADD")
		local sel = row:CreateTexture(nil, "BACKGROUND")
		sel:SetAllPoints(row)
		sel:SetTexture("Interface\\Buttons\\WHITE8X8")
		sel:SetVertexColor(0.3, 0.3, 0.5, 0.6)
		sel:Hide()
		local text = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
		text:SetPoint("LEFT", row, "LEFT", 6, 0)
		text:SetPoint("RIGHT", row, "RIGHT", -2, 0)
		text:SetJustifyH("LEFT")
		row.sel, row.text = sel, text
		row:SetScript("OnClick", function()
			if row.view and not row.view.header then
				SelectView(row.view)
				CloseMenu()
			end
		end)
		menuRows[i] = row
	end

	catcher:SetScript("OnClick", CloseMenu)
	frame:SetScript("OnHide", CloseMenu)

	local function OpenMenu(group)
		if menuGroup == group then
			CloseMenu()
			return
		end
		menuItems = {}
		for _, v in ipairs(views) do
			if v.kind == group then menuItems[#menuItems + 1] = v end
		end
		if #menuItems == 0 then
			menuItems[1] = { header = (group == "emote") and "(TwitchEmotes data not found)" or "(nothing to show)" }
		end
		menuGroup = group
		menuScroll:SetMax(math.max(0, #menuItems - MENU_ROWS))
		menuScroll:SetOffset(0, true)
		for i, v in ipairs(menuItems) do
			if v == cur then menuScroll:SetOffset(i - 1, true); break end
		end
		menu:ClearAllPoints()
		menu:SetPoint("TOPLEFT", dropBtn[group], "BOTTOMLEFT", 0, -2)
		catcher:Show()
		menu:Show()
		RefreshMenu()
	end

	for _, kind in ipairs(GROUPS) do
		dropBtn[kind]:SetScript("OnClick", function() OpenMenu(kind) end)
	end

	-- data -------------------------------------------------------------------
	-- Twitch priority: exact code first, then ignoring case.
	local function findTwitch(code)
		if not cat or not cat.available then return nil end
		return cat.byCode[code] or lcMap[string.lower(code)]
	end

	local function itemsOf(view)
		local listKey = view.recent or view.fav
		if listKey then
			local out = {}
			local list = db[listKey] or {}
			for i = 1, #list do
				local it
				if view.kind == "emote" then
					it = cat.byCode[list[i]]
				else
					it = byText[view.kind][list[i]]
					if it and view.kind == "kao" and db.asciiOnly and not it.ascii then it = nil end
					if it and view.kind == "yahoo" and findTwitch(it.text) then it = nil end
				end
				if it then out[#out + 1] = it end
			end
			return out
		end
		return view.items
	end

	-- adds the containers of one text group (kaomoji or Yahoo) to `views`
	local function addTextGroup(kind, cats, applyAscii)
		local own = {}
		local seen = {}      -- a code can live in several containers; list it once in "All"
		local hiddenSeen = {}
		byText[kind] = {}
		allOf[kind] = {}
		for _, c in ipairs(cats or {}) do
			local items = {}
			for _, it in ipairs(c.items) do
				byText[kind][it.text] = it
				local owned = (kind == "yahoo") and findTwitch(it.text)
				if owned then
					if not hiddenSeen[it.text] then
						hiddenSeen[it.text] = true
						yahooHidden[#yahooHidden + 1] = it.text
					end
				elseif not (applyAscii and db.asciiOnly) or it.ascii then
					items[#items + 1] = it
					if not seen[it.text] then
						seen[it.text] = true
						allOf[kind][#allOf[kind] + 1] = it
					end
				end
			end
			if #items > 0 then
				own[#own + 1] = { id = kind .. "/cat/" .. c.name, kind = kind, name = c.name,
				                  label = c.name .. " (" .. #items .. ")", items = items }
			end
		end
		local all = allOf[kind]
		views[#views + 1] = { id = kind .. "/fav", kind = kind, name = "Favorites", fav = FAV_KEY[kind] }
		views[#views + 1] = { id = kind .. "/recent", kind = kind, name = "Recent", recent = RECENT_KEY[kind] }
		if #all > 0 then
			views[#views + 1] = { id = kind .. "/all", kind = kind, name = "All " .. GROUP_NOUN[kind],
			                      label = "All " .. GROUP_NOUN[kind] .. " (" .. #all .. ")", items = all }
		end
		for _, v in ipairs(own) do views[#views + 1] = v end
	end

	local function buildViews()
		cat = deps.catalog.Get()
		views = {}
		yahooHidden = {}
		rebuildFavSets()

		lcMap = {}
		for _, it in ipairs(cat.all) do
			if not lcMap[it.lc] then lcMap[it.lc] = it end
		end

		if cat.available then
			views[#views + 1] = { id = "emote/fav", kind = "emote", name = "Favorites", fav = "favEmotes" }
			views[#views + 1] = { id = "emote/recent", kind = "emote", name = "Recent", recent = "recentEmotes" }
			views[#views + 1] = { id = "emote/all", kind = "emote", name = "All emotes",
			                      label = "All emotes (" .. cat.total .. ")", items = cat.all }
			for _, p in ipairs(cat.packs) do
				views[#views + 1] = { id = "emote/pack/" .. p.name, kind = "emote", name = p.name,
				                      label = p.name .. " (" .. #p.items .. ")", items = p.items }
			end
		end

		addTextGroup("kao", deps.kaomoji and deps.kaomoji.Get(), true)
		addTextGroup("yahoo", deps.yahoo and deps.yahoo.Get(), false)
	end

	local function findView(id)
		for _, v in ipairs(views) do
			if v.id == id then return v end
		end
	end

	local function firstView()
		return findView("emote/all") or findView("kao/all") or findView("yahoo/all") or findView("kao/recent")
	end

	local function filter(items, q)
		if q == "" then return items, false end
		local out = {}
		for i = 1, #items do
			local it = items[i]
			if string.find(it.lc or it.hay or "", q, 1, true) then out[#out + 1] = it end
		end
		if #out > 0 then return out, false end

		-- Typo-tolerant fallback via ClassicAPI's native CalculateStringEditDistance
		local editDist = _G["CalculateStringEditDistance"]
		local qlen = string.len(q)
		if type(editDist) == "function" and qlen >= 3 then
			local maxDist = (qlen >= 5) and 2 or 1
			local scored = {}
			for i = 1, #items do
				local it = items[i]
				local cand = it.lc or (it.label and string.lower(it.label))
				if cand then
					local best
					if math.abs(string.len(cand) - qlen) <= maxDist then
						local d = editDist(q, cand)
						if d and d <= maxDist then best = d end
					end
					if not best and it.hay then
						for word in string.gmatch(it.hay, "%S+") do
							if math.abs(string.len(word) - qlen) <= maxDist then
								local d = editDist(q, word)
								if d and d <= maxDist and (not best or d < best) then best = d end
							end
						end
					end
					if best then scored[#scored + 1] = { item = it, dist = best, key = cand } end
				end
			end
			if #scored > 0 then
				table.sort(scored, function(a, b)
					if a.dist ~= b.dist then return a.dist < b.dist end
					return a.key < b.key
				end)
				for i = 1, #scored do out[i] = scored[i].item end
				return out, true
			end
		end
		return out, false
	end

	Recompute = function()
		local L = LAYOUTS[cur.kind]
		applyLayout(cur.kind)
		local base
		if query ~= "" then
			base = (cur.kind == "emote") and cat.all or allOf[cur.kind]
		else
			base = itemsOf(cur)
		end
		local isFuzzy
		shown, isFuzzy = filter(base, query)
		local totalRows = math.ceil(#shown / L.cols)
		gridScroll:SetMax(math.max(0, totalRows - L.rows))
		gridScroll:SetOffset(0, true)
		RefreshGrid()
		updateButtons()
		local note = ""
		if cur.kind == "yahoo" and #yahooHidden > 0 then
			note = " " .. #yahooHidden .. " removed: Twitch emotes have the same code."
		end
		if query ~= "" then
			footer:SetText("Search in all " .. GROUP_NOUN[cur.kind] .. ": " .. #shown .. (isFuzzy and " similar found." or " found.") .. note)
		else
			footer:SetText(GROUP_LABEL[cur.kind] .. " / " .. cur.name .. ": " .. #shown .. ". Click inserts, shift-click copies." .. note)
		end
	end

	-- Prefer ClassicAPI C_Timer.NewTimer for search debounce; fall back to a
	-- lightweight OnUpdate frame on older builds that lack C_Timer.NewTimer.
	local hasNewTimer = type(_G["C_Timer"]) == "table" and type(_G["C_Timer"].NewTimer) == "function"
	local searchTimer, searchDebounce
	local searchWait = 0
	if not hasNewTimer then
		searchDebounce = CreateFrame("Frame")
		searchDebounce:Hide()
		searchDebounce:SetScript("OnUpdate", function(a, b)
			searchWait = searchWait + (b or arg1 or 0)
			if searchWait < 0.08 then return end
			searchWait = 0
			searchDebounce:Hide()
			if cur then Recompute() end
		end)
	end

	local function cancelSearchDebounce()
		if searchTimer then
			searchTimer:Cancel()
			searchTimer = nil
		end
		if searchDebounce then searchDebounce:Hide() end
	end

	local function scheduleSearchDebounce()
		if hasNewTimer then
			if searchTimer then searchTimer:Cancel() end
			searchTimer = _G["C_Timer"].NewTimer(0.08, function()
				searchTimer = nil
				if cur then Recompute() end
			end)
		else
			searchWait = 0
			searchDebounce:Show()
		end
	end

	SelectView = function(view)
		cur = view
		db.lastView = view.id
		cancelSearchDebounce()
		suppress = true
		search:SetText("")
		suppress = nil
		clearBtn:Hide()
		query = ""
		Recompute()
	end

	search:SetScript("OnTextChanged", function()
		if suppress then return end
		query = string.lower(search:GetText() or "")
		if query ~= "" then
			clearBtn:Show()
			scheduleSearchDebounce()
		else
			clearBtn:Hide()
			cancelSearchDebounce()
			if cur then Recompute() end
		end
	end)
	clearBtn:SetScript("OnClick", function()
		cancelSearchDebounce()
		suppress = true
		search:SetText("")
		suppress = nil
		clearBtn:Hide()
		query = ""
		if cur then Recompute() end
	end)
	search:SetScript("OnEnterPressed", function() search:ClearFocus() end)
	search:SetScript("OnEscapePressed", function() search:ClearFocus() end)
	search:SetScript("OnEditFocusGained", function()
		local snap = deps.inserter.Snapshot()
		if snap then stash = snap end
	end)

	ascii:SetScript("OnClick", function()
		db.asciiOnly = ascii:GetChecked() and true or false
		local keep = cur and cur.id
		buildViews()
		local v = (keep and findView(keep)) or firstView()
		if v then SelectView(v) end
	end)

	-- public -----------------------------------------------------------------
	local function usePfuiSkin()
		return (_G["pfUI"] ~= nil) and (db.pfuiSkin ~= false)
	end

	function P.ApplySkin()
		local pf = usePfuiSkin()
		local bd = pf and PFUI_BACKDROP or PANEL_BACKDROP
		frame:SetBackdrop(bd)
		if pf then
			frame:SetBackdropColor(0.05, 0.05, 0.05, 0.92)
			frame:SetBackdropBorderColor(0.2, 0.2, 0.2, 1)
		else
			frame:SetBackdropColor(0.06, 0.06, 0.08, 0.96)
			frame:SetBackdropBorderColor(1, 1, 1, 1)
		end
		menu:SetBackdrop(bd)
		if pf then
			menu:SetBackdropColor(0.04, 0.04, 0.04, 0.96)
			menu:SetBackdropBorderColor(0.2, 0.2, 0.2, 1)
		else
			menu:SetBackdropColor(0.05, 0.05, 0.07, 0.98)
			menu:SetBackdropBorderColor(1, 0.82, 0, 1)
		end
		for _, kind in ipairs(GROUPS) do
			dropBtn[kind]:SetBackdrop(bd)
		end
		updateButtons()
	end

	local function placeDefault()
		frame:ClearAllPoints()
		local eb = deps.editBox and deps.editBox()
		if eb then
			frame:SetPoint("BOTTOMLEFT", eb, "TOPLEFT", 0, 10)
		else
			frame:SetPoint("CENTER", UIParent, "CENTER", 0, 0)
		end
	end

	function P.ResetPosition()
		db.pos = nil
		P.moved = nil
		placeDefault()
	end

	function P.Refresh()
		if not frame:IsShown() then return end
		local keep = cur and cur.id
		ascii:SetChecked(db.asciiOnly and true or false)
		buildViews()
		local v = (keep and findView(keep)) or (db.lastView and findView(db.lastView)) or firstView()
		if v then SelectView(v) end
	end

	function P.Open()
		P.ApplySkin()
		buildViews()
		stash = deps.inserter.Snapshot()
		ascii:SetChecked(db.asciiOnly and true or false)
		local v = (db.lastView and findView(db.lastView)) or firstView()
		if not v then
			deps.print("nothing to show: no TwitchEmotes data and no kaomoji")
			return
		end
		if not P.moved then
			if type(db.pos) == "table" and db.pos[1] and db.pos[2] then
				frame:ClearAllPoints()
				frame:SetPoint(db.pos[1], UIParent, db.pos[2], db.pos[3] or 0, db.pos[4] or 0)
				P.moved = true
			else
				placeDefault()
			end
		end
		frame:Show()
		SelectView(v)
	end

	function P.Close() frame:Hide() end
	function P.IsShown() return frame:IsShown() end
	function P.Toggle()
		if frame:IsShown() then P.Close() else P.Open() end
	end
	return P
end
