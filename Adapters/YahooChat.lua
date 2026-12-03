-- TwitchEmotes+ : Adapters/YahooChat.lua
-- Turns Yahoo smiley codes in incoming chat into their images, and animates
-- them. TwitchEmotes' own replacement cannot carry these codes: it splits text on
-- "space , ' < > ? - . !" and drops each word unescaped into a Lua pattern, so a
-- code like ":-/" or ":)" would never match as one word (or would raise a pattern
-- error). This service therefore does its own whole-token match.
--
-- Rules:
--   * only whole whitespace-separated tokens are replaced, case-insensitively
--   * a code that is also a Twitch emote code is left alone (Twitch has priority);
--     this is decided when the filter is installed, from upstream's own table
--   * "|" travels as "||" on the wire, so those codes are matched in that form
--   * upstream's per-chat-type switches (Emoticons_Settings) are honoured
-- The only thing wrapped is Blizzard's ChatFrame_OnEvent, by name, defensively;
-- if that function is missing the service reports it and does nothing.

local TEP = TwitchEmotesPlus
local C = TEP.Container

C:Register("yahooChat", function(c)
	local up = c:Resolve("upstream")
	local src = c:Resolve("yahooSource")
	local ins = c:Resolve("inserter")

	local M = { active = false, animActive = false, bubblesActive = false, installed = false, autoSleep = false, count = 0, deferred = {} }
	local byToken = {}   -- lower-case wire form of a code -> item
	local byFile = {}    -- "Folder/sheet" -> image (both art styles, for the animator)
	local byId = {}      -- safe ASCII file stem -> item (for |Htepy:<id>|h tooltips & shift-click)
	local MARK = "TwitchEmotesPlus\\Emotes\\Yahoo"
	local PAT = "(|TInterface\\AddOns\\TwitchEmotesPlus\\Emotes\\(Yahoo%a*)\\([%w_]+)%.tga:[^|]*|t)"
	local hasDisplayCallback = false

	-- Fallback chat event allowlist when TwitchEmotes' Emoticons_Settings is absent
	local DEFAULT_CHAT_EVENTS = {
		CHAT_MSG_SAY = true,
		CHAT_MSG_YELL = true,
		CHAT_MSG_GUILD = true,
		CHAT_MSG_OFFICER = true,
		CHAT_MSG_WHISPER = true,
		CHAT_MSG_WHISPER_INFORM = true,
		CHAT_MSG_PARTY = true,
		CHAT_MSG_PARTY_LEADER = true,
		CHAT_MSG_RAID = true,
		CHAT_MSG_RAID_LEADER = true,
		CHAT_MSG_RAID_WARNING = true,
		CHAT_MSG_BATTLEGROUND = true,
		CHAT_MSG_BATTLEGROUND_LEADER = true,
		CHAT_MSG_CHANNEL = true,
		CHAT_MSG_EMOTE = true,
		CHAT_MSG_TEXT_EMOTE = true,
	}

	local driver = CreateFrame("Frame")
	driver:Hide()

	local function wakeDriver()
		if M.installed and M.animActive then
			driver:Show()
		end
	end

	local function syncDriver()
		if M.installed and M.animActive then
			driver:Show()
		else
			driver:Hide()
		end
	end

	function M.SetAnimActive(enabled)
		M.animActive = enabled and true or false
		syncDriver()
	end

	local function wire(code) return (string.gsub(code, "|", "||")) end

	local function clickableEnabled()
		local settings = _G["Emoticons_Settings"]
		if type(settings) == "table" and settings["CLICKABLEEMOTES"] ~= nil then
			return settings["CLICKABLEEMOTES"] and true or false
		end
		return true
	end

	local function bubblesAllowed()
		if not (M.active and M.bubblesActive) then return false end
		local settings = _G["Emoticons_Settings"]
		if type(settings) == "table" and settings["BUBBLEEMOTES"] ~= nil then
			return settings["BUBBLEEMOTES"] and true or false
		end
		return true
	end

	-- |Tpath:height:width:0:0:sheetW:sheetH:left:right:top:bottom|t  (frame `n`)
	local function escapeFor(img, n)
		local cols = math.floor(img.iw / img.fw)
		if cols < 1 then cols = 1 end
		local left = (n % cols) * img.fw
		local top = math.floor(n / cols) * img.fh
		return string.format("|T%s:%d:%d:0:0:%d:%d:%d:%d:%d:%d|t", img.path, img.dh, img.dw,
		                     img.iw, img.ih, left, left + img.fw, top, top + img.fh)
	end

	function M.Build()
		byToken, byFile, byId, M.count, M.deferred = {}, {}, {}, 0, {}
		local deferredSeen = {}
		local emo = up.emoticons()
		local twitch = {}
		if type(emo) == "table" then
			for k in pairs(emo) do twitch[string.lower(k)] = true end
		end
		for _, cat in ipairs(src.Get()) do
			for _, it in ipairs(cat.items) do
				if it.img then
					for _, img in pairs(it.imgs or { it.img }) do
						if img.key then byFile[img.key] = img end
						if img.file and not byId[img.file] then byId[img.file] = it end
					end
					local lc = string.lower(it.text)
					local token = string.lower(wire(it.text))
					if twitch[lc] then
						if not deferredSeen[lc] then
							deferredSeen[lc] = true
							M.deferred[#M.deferred + 1] = it.text      -- Twitch emote owns this code
						end
					elseif not byToken[token] then
						byToken[token] = it
						M.count = M.count + 1
					end
				end
			end
		end
	end

	-- NOTE: the client's string library is Lua 5.0's. There, a gsub callback that
	-- returns nothing replaces the match with an empty string (5.1 keeps it), so
	-- every callback in this file returns the original text when it changes nothing.
	local function rewritePlain(segment, wrapLink)
		return (string.gsub(segment, "%S+", function(tok)
			local it = byToken[string.lower(tok)]
			if it and it.img then
				local tex = escapeFor(it.img, 0)
				if wrapLink and it.img.file then
					return "|Htepy:" .. it.img.file .. "|h" .. tex .. "|h"
				end
				return tex
			end
			return tok
		end))
	end

	local function rewrite(msg, wrapLink)
		-- Peel a leading colour escape and trailing |r (e.g. Turtle WoW GM chat)
		-- so tokens glued to |c<hex>/|r still match cleanly.
		local prefix, suffix = "", ""
		local color = string.match(msg, "^(|c%x%x%x%x%x%x%x%x)")
		if color then
			prefix = color
			msg = string.sub(msg, string.len(color) + 1)
			if string.sub(msg, -2) == "|r" then
				suffix = "|r"
				msg = string.sub(msg, 1, -3)
			end
		end

		-- Fast path when there are no hyperlinks
		if not string.find(msg, "|H", 1, true) then
			return prefix .. rewritePlain(msg, wrapLink) .. suffix
		end

		-- Preserve |H...|h...|h hyperlinks untouched
		local out = {}
		local pos, len = 1, string.len(msg)
		while pos <= len do
			local hStart = string.find(msg, "|H", pos, true)
			if not hStart then
				out[#out + 1] = rewritePlain(string.sub(msg, pos, len), wrapLink)
				break
			end
			if hStart > pos then
				out[#out + 1] = rewritePlain(string.sub(msg, pos, hStart - 1), wrapLink)
			end
			local hMid = string.find(msg, "|h", hStart + 2, true)
			local hEnd = hMid and string.find(msg, "|h", hMid + 2, true)
			if hEnd then
				out[#out + 1] = string.sub(msg, hStart, hEnd + 1)
				pos = hEnd + 2
			elseif hMid then
				out[#out + 1] = string.sub(msg, hStart, hMid + 1)
				pos = hMid + 2
			else
				out[#out + 1] = string.sub(msg, hStart, len)
				break
			end
		end
		return prefix .. table.concat(out) .. suffix
	end

	-- ── Clickable / hoverable Yahoo hyperlinks (|Htepy:<file>|h) ──────────────
	local hyperlinksHooked = false
	local function installHyperlinks()
		if hyperlinksHooked then return end
		hyperlinksHooked = true

		local origSetItemRef = _G["SetItemRef"]
		if type(origSetItemRef) == "function" then
			_G["SetItemRef"] = function(link, text, button, chatFrame)
				if type(link) == "string" and string.sub(link, 1, 5) == "tepy:" then
					if clickableEnabled() and IsShiftKeyDown() then
						local it = byId[string.sub(link, 6)]
						if it then ins.Insert(wire(it.text) .. " ") end
					end
					return
				end
				return origSetItemRef(link, text, button, chatFrame)
			end
		end

		local function onHyperlinkEnter(self, link)
			local l = link or arg1
			if type(l) == "string" and clickableEnabled() and string.sub(l, 1, 5) == "tepy:" then
				local it = byId[string.sub(l, 6)]
				if it then
					GameTooltip:SetOwner(self or this, "ANCHOR_CURSOR")
					GameTooltip:SetText(it.label or "Yahoo", 1, 0.82, 0)
					GameTooltip:AddLine(wire(it.text), 1, 1, 1)
					GameTooltip:AddLine("Shift-click to insert.", 0.7, 0.7, 0.7)
					GameTooltip:Show()
				end
			end
		end

		local function onHyperlinkLeave(self, link)
			local l = link or arg1
			if type(l) == "string" and string.sub(l, 1, 5) == "tepy:" then
				GameTooltip:Hide()
			end
		end

		for i = 1, (NUM_CHAT_WINDOWS or 10) do
			local cf = _G["ChatFrame" .. i]
			if cf and cf.HookScript then
				pcall(cf.HookScript, cf, "OnHyperlinkEnter", onHyperlinkEnter)
				pcall(cf.HookScript, cf, "OnHyperlinkLeave", onHyperlinkLeave)
			end
		end
	end

	-- ── 3D Chat Bubbles (ClassicAPI C_ChatBubbles, coexists with TwitchEmotes) ─
	local bubblesInstalled = false
	local function bubbleDisplayFS(bubble)
		if bubble.frame and bubble.frame.text then
			return bubble.frame.text
		end
		return bubble.tepEngineFS or bubble.tweEngineFS
	end

	local function applyBubbleYahoo(bubble)
		local overlay = bubble.tepOverlay
		if not bubblesAllowed() then
			if overlay then overlay:Hide() end
			return
		end
		-- If TwitchEmotes already drew its own overlay for this bubble, rewrite
		-- Yahoo codes in-place inside it so both sets coexist on the same bubble.
		local twe = bubble.tweOverlay
		if twe and twe:IsShown() then
			if overlay then overlay:Hide() end
			local raw = twe:GetText()
			if raw and raw ~= "" then
				local ok, out = pcall(rewrite, raw, false)
				if ok and type(out) == "string" and out ~= raw and out ~= "" then
					twe:SetText(out)
					wakeDriver()
				end
			end
			return
		end

		local fs = bubbleDisplayFS(bubble)
		if not fs or not overlay then return end
		local raw = fs:GetText()
		if raw and raw ~= "" then
			local ok, out = pcall(rewrite, raw, false)
			if ok and type(out) == "string" and out ~= raw and out ~= "" then
				local r, g, b, a = fs:GetTextColor()
				overlay:SetText(out)
				overlay:SetTextColor(r, g, b, a)
				overlay:Show()
				fs:Hide()
				wakeDriver()
				return
			end
		end
		overlay:Hide()
		if not (twe and twe:IsShown()) then fs:Show() end
	end

	local function scanBubbles()
		if not (C_ChatBubbles and C_ChatBubbles.GetAllChatBubbles) then return end
		for _, bubble in ipairs(C_ChatBubbles.GetAllChatBubbles()) do
			if bubble.tepEngineFS == nil then
				bubble.tepEngineFS = bubble.tweEngineFS or false
				if not bubble.tepEngineFS then
					for j = 1, bubble:GetNumRegions() do
						local region = select(j, bubble:GetRegions())
						if region and region:GetObjectType() == "FontString" then
							bubble.tepEngineFS = region
							break
						end
					end
				end
				if bubble.tepEngineFS then
					local fs = bubbleDisplayFS(bubble)
					local ov = fs:GetParent():CreateFontString(nil, "OVERLAY")
					local font, size, flags = fs:GetFont()
					if font then ov:SetFont(font, size, flags) end
					ov:SetPoint("CENTER", fs, "CENTER", 0, 0)
					ov:Hide()
					bubble.tepOverlay = ov
					if bubble.HookScript then
						pcall(bubble.HookScript, bubble, "OnShow", function(b)
							if b.tepOverlay then b.tepOverlay:Hide() end
						end)
					end
				end
			end
			if bubble.tepEngineFS then
				applyBubbleYahoo(bubble)
			end
		end
	end

	local function installBubbles()
		if bubblesInstalled then return end
		if not (C_ChatBubbles and C_ChatBubbles.GetAllChatBubbles and RunNextFrame) then return end
		bubblesInstalled = true
		local bf = CreateFrame("Frame")
		bf:RegisterEvent("CHAT_MSG_SAY")
		bf:RegisterEvent("CHAT_MSG_YELL")
		bf:RegisterEvent("CHAT_MSG_PARTY")
		bf:RegisterEvent("CHAT_MSG_PARTY_LEADER")
		bf:RegisterEvent("CHAT_MSG_MONSTER_SAY")
		bf:RegisterEvent("CHAT_MSG_MONSTER_YELL")
		bf:RegisterEvent("CHAT_MSG_MONSTER_PARTY")
		bf:SetScript("OnEvent", function()
			if bubblesAllowed() then
				-- Defer 3 frames (1 frame after TwitchEmotes' 2-frame defer) so
				-- bubble.tweOverlay is already populated if Twitch emotes matched.
				RunNextFrame(function()
					RunNextFrame(function()
						RunNextFrame(scanBubbles)
					end)
				end)
			end
		end)
	end

	local function textHasAnim(txt)
		if not txt or not string.find(txt, MARK, 1, true) then return false end
		for _, folder, file in string.gmatch(txt, PAT) do
			local img = byFile[folder .. "/" .. file]
			if img and img.anim then return true end
		end
		return false
	end

	local function frameHasAnim(cf)
		if not (cf and cf:IsShown()) then return false end
		local n = cf:GetNumRegions()
		for j = 1, n do
			local r = select(j, cf:GetRegions())
			if r and r:GetObjectType() == "FontString" and textHasAnim(r:GetText()) then
				return true
			end
		end
		return false
	end

	local function onChatRefreshed(frame)
		if M.installed and M.animActive and not driver:IsShown() and frameHasAnim(frame) then
			wakeDriver()
		end
	end

	local function installDisplayCallbacks()
		local hookedAny = false
		for i = 1, (NUM_CHAT_WINDOWS or 10) do
			local cf = _G["ChatFrame" .. i]
			if cf and type(cf.AddOnDisplayRefreshedCallback) == "function" then
				local ok = pcall(cf.AddOnDisplayRefreshedCallback, cf, onChatRefreshed)
				if ok then hookedAny = true end
			end
		end
		hasDisplayCallback = hookedAny
		M.autoSleep = hookedAny
	end

	function M.Install()
		if M.installed then
			syncDriver()
			return true
		end
		local prev = _G["ChatFrame_OnEvent"]
		if type(prev) ~= "function" then return false end
		M.Build()
		_G["ChatFrame_OnEvent"] = function(ev, ...)
			if M.active and arg1 and type(ev) == "string" and string.sub(ev, 1, 9) == "CHAT_MSG_" then
				local settings = _G["Emoticons_Settings"]
				local allowed = (type(settings) == "table") and settings[ev] or DEFAULT_CHAT_EVENTS[ev]
				if allowed then
					local ok, out = pcall(rewrite, arg1, clickableEnabled())
					-- a failure, or an empty result for a non-empty message, keeps the original
					if ok and type(out) == "string" and (out ~= "" or arg1 == "") then
						if out ~= arg1 and textHasAnim(out) then wakeDriver() end
						arg1 = out
					end
				end
			end
			return prev(ev, ...)
		end
		installHyperlinks()
		installBubbles()
		installDisplayCallbacks()
		M.installed = true
		if not hasDisplayCallback then
			syncDriver()
		else
			-- Sleep until an animated Yahoo smiley actually appears on screen.
			for i = 1, (NUM_CHAT_WINDOWS or 10) do
				if frameHasAnim(_G["ChatFrame" .. i]) then
					wakeDriver()
					break
				end
			end
		end
		return true
	end

	-- animation: rewrite the visible chat lines' Yahoo escapes to the current frame,
	-- the same technique TwitchEmotes uses (it only handles its own folder)
	local clock, since = 0, 0

	local function updateRegion(region)
		local txt = region:GetText()
		if not txt or not string.find(txt, MARK, 1, true) then return false end
		local hasAnim = false
		local new = string.gsub(txt, PAT, function(whole, folder, file)
			local img = byFile[folder .. "/" .. file]
			local a = img and img.anim
			if a then
				hasAnim = true
				return escapeFor(img, math.floor((clock * a.framerate) % a.nFrames))
			end
			return whole
		end)
		if new ~= txt and new ~= "" then region:SetText(new) end
		return hasAnim
	end

	driver:SetScript("OnUpdate", function(a, b)
		if not (M.installed and M.animActive) then
			driver:Hide()
			return
		end
		local el = b or arg1 or 0
		clock = clock + el
		since = since + el
		if since < 0.1 then return end
		since = 0
		local anyAnim = false
		for i = 1, (NUM_CHAT_WINDOWS or 10) do
			local cf = _G["ChatFrame" .. i]
			if cf and cf:IsShown() then
				local n = cf:GetNumRegions()
				for j = 1, n do
					local r = select(j, cf:GetRegions())
					if r and r:GetObjectType() == "FontString" then
						if updateRegion(r) then anyAnim = true end
					end
				end
			end
		end
		if M.bubblesActive and C_ChatBubbles and C_ChatBubbles.GetAllChatBubbles then
			for _, bubble in ipairs(C_ChatBubbles.GetAllChatBubbles()) do
				if bubble.tepOverlay and bubble.tepOverlay:IsShown() then
					if updateRegion(bubble.tepOverlay) then anyAnim = true end
				elseif bubble.tweOverlay and bubble.tweOverlay:IsShown() then
					if updateRegion(bubble.tweOverlay) then anyAnim = true end
				end
			end
		end
		if hasDisplayCallback and not anyAnim then
			driver:Hide()
		end
	end)

	return M
end)
