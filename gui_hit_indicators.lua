local widget = widget ---@type Widget

function widget:GetInfo()
	return {
		name = "Hit Indicators",
		desc = "Floating damage numbers when units are hit, colored by hit type: flanking bonus, weapon strong or weak against the target's armor class, splash, reduced hits and EMP. Shows hits on your allyteam's units (everyone's when spectating with full view). Options in Settings > Plugin.",
		author = "Omar",
		date = "2026-12-01",
		license = "GNU GPL, v2 or later",
		layer = 0,
		enabled = true,
	}
end

--------------------------------------------------------------------------------
-- How hits are classified
--
-- The engine hands widgets the final damage of each hit, after the flanking
-- multiplier and closed-armor reduction (XP does not scale damage in BAR:
-- powerScale = 0). Compared with the weapon's damage value for the target's
-- armor class, the ratio tells what happened:
--   * ratio above the flank threshold on a unit with a flanking bonus -> FLANK
--   * below 1 from a weapon with a real blast radius -> SPLASH. Every hit is an
--     explosion: the unit hit directly is at distance 0 and takes full damage,
--     others in the radius take (R - d) / (R - d * edgeEffectiveness) of it.
--     Weapons with edgeEffectiveness 1 splash at full damage, so can't be told apart.
--   * well below 1 otherwise -> REDUCED (mostly buildings with closed armor)
-- Separately, the weapon's damage table says whether it is strong or weak
-- against that armor class compared with its default damage (e.g. anti-air
-- against aircraft, a ground gun against aircraft).
--
-- Widgets only receive UnitDamaged for units of the allyteam they can read:
-- your own team and allies as a player, everyone as a full-view spectator.
--
-- BAR's widget handler passes widgets only (unit, unitDef, team, damage,
-- paralyzer): the weapon is dropped. So the weapon is worked out from the
-- attacker (Spring.GetUnitLastAttacker, set by the engine just before the
-- event): of its weapons, the one whose damage best explains the hit. Hits
-- with no visible attacker or no fitting weapon show as plain numbers.
--
-- Expected damage also follows the engine's per-weapon rules, so these don't
-- read as reduced or splash: a BeamLaser (without beamburst) splits its damage over
-- every frame of its beamtime and loses up to half of it toward max range,
-- and weapons with dynDamageExp lose damage over distance.
--------------------------------------------------------------------------------

local STRONG_RATIO = 1.5 -- armor-class damage / default damage at or above this: strong
local WEAK_RATIO = 0.67 -- at or below this: weak
local REDUCED_MULT = 0.75 -- actual / expected damage at or below this: reduced
local SPLASH_MULT = 0.95 -- from a weapon with a blast radius, at or below this: splash
local MIN_SPLASH_RADIUS = 16 -- elmos; smaller blasts (e.g. LLT, 6) rarely reach a second unit
local MERGE_WINDOW = 0.35 -- seconds: hits of the same type on the same unit add up
local MAX_ENTRIES = 250
local RISE_PIXELS = 45
local BASE_FONT_SIZE = 15

--------------------------------------------------------------------------------
-- Options
--------------------------------------------------------------------------------

local WIDGET_NAME = "Hit Indicators"
local OPTION_PREFIX = "hit_indicators__"

local PALETTE_NAMES = { "White", "Gold", "Orange", "Red", "Pink", "Purple", "Blue", "Cyan", "Green", "Grey" }
local PALETTE = {
	White = { 1, 1, 1 },
	Gold = { 1, 0.82, 0.2 },
	Orange = { 1, 0.55, 0.15 },
	Red = { 1, 0.25, 0.2 },
	Pink = { 1, 0.45, 0.75 },
	Purple = { 0.72, 0.48, 1 },
	Blue = { 0.38, 0.58, 1 },
	Cyan = { 0.3, 0.9, 1 },
	Green = { 0.35, 1, 0.4 },
	Grey = { 0.62, 0.62, 0.62 },
}

-- In priority order: the first enabled type a hit matches sets its color.
local HIT_TYPES = {
	{
		key = "flank",
		name = "Flank hits",
		tag = "FLANK",
		color = "Gold",
		description = "Hit from a side the unit wasn't guarding: up to 2x damage.",
	},
	{
		key = "strong",
		name = "Strong vs armor",
		tag = "STRONG",
		color = "Orange",
		description = "The weapon does extra damage to this unit's armor class (e.g. anti-air vs aircraft).",
	},
	{
		key = "weak",
		name = "Weak vs armor",
		tag = "RESISTED",
		color = "Purple",
		description = "The weapon does reduced damage to this unit's armor class (e.g. a ground gun vs aircraft).",
	},
	{
		key = "splash",
		name = "Splash hits",
		tag = "SPLASH",
		color = "Pink",
		description = "Caught in a blast aimed elsewhere. The % is how much of a direct hit it did.",
	},
	{
		key = "reduced",
		name = "Reduced hits",
		tag = "REDUCED",
		color = "Grey",
		description = "Less than full damage without a blast to explain it, mostly buildings with closed armor.",
	},
	{
		key = "emp",
		name = "EMP hits",
		tag = "EMP",
		color = "Cyan",
		description = "Paralyzer damage.",
	},
	{
		key = "normal",
		name = "Normal hits",
		tag = nil,
		color = "White",
		description = "Full damage with no modifiers. Can be busy in large fights.",
	},
}

local config = {
	includeAllies = true,
	showLabels = true,
	textSize = 1.0,
	duration = 1.2,
	minDamage = 0,
	flankThreshold = 1.2,
}
for _, hitType in ipairs(HIT_TYPES) do
	config["show_" .. hitType.key] = true
	config["color_" .. hitType.key] = hitType.color
end

local SLIDERS = {
	{
		key = "textSize",
		name = "Text size",
		min = 0.5,
		max = 2.5,
		step = 0.1,
		description = "Size of the damage numbers.",
	},
	{
		key = "duration",
		name = "Duration (seconds)",
		min = 0.5,
		max = 3,
		step = 0.1,
		description = "How long each number stays on screen.",
	},
	{
		key = "minDamage",
		name = "Minimum damage shown",
		min = 0,
		max = 500,
		step = 5,
		description = "Hide numbers below this. Rapid hits on one unit add up first, so flamethrowers still show.",
	},
	{
		key = "flankThreshold",
		name = "Flank threshold",
		min = 1.05,
		max = 1.95,
		step = 0.05,
		description = "Damage multiplier from flanking needed to count as a flank hit (max 2x).",
	},
}

local optionsRegistered = false

--------------------------------------------------------------------------------
-- Locals
--------------------------------------------------------------------------------

local spGetUnitPosition = Spring.GetUnitPosition
local spWorldToScreenCoords = Spring.WorldToScreenCoords
local spIsSphereInView = Spring.IsSphereInView
local spIsGUIHidden = Spring.IsGUIHidden
local spGetSpectatingState = Spring.GetSpectatingState
local spGetMyTeamID = Spring.GetMyTeamID
local spGetUnitLastAttacker = Spring.GetUnitLastAttacker
local spGetUnitDefID = Spring.GetUnitDefID

local mathFloor, mathMax, mathMin, mathAbs, mathLog, mathSqrt = math.floor, math.max, math.min, math.abs, math.log, math.sqrt
local GAME_SPEED = (Game and Game.gameSpeed) or 30
local strFormat = string.format

local vsx, vsy = Spring.GetViewGeometry()
local myTeamID = spGetMyTeamID()
local fullView = false

local entries = {} -- active numbers
local entryByKey = {} -- unitID .. ":" .. type index -> entry, for merging

local unitInfoCache = {} -- unitDefID -> { armorType, canFlank, flankMax, height }
local damageCache = {} -- weaponDefID -> { base = default damage, paralyzer, [armorType] = damage } or false
local unitWeaponsCache = {} -- unitDefID -> { weaponDefID, ... }

--------------------------------------------------------------------------------
-- Lookups
--------------------------------------------------------------------------------

local function getUnitInfo(unitDefID)
	local info = unitInfoCache[unitDefID]
	if not info then
		local ud = UnitDefs[unitDefID]
		info = {
			armorType = (ud and ud.armorType) or 0,
			canFlank = ud ~= nil and (ud.flankingBonusMode or 0) > 0 and (ud.flankingBonusMax or 1) > 1.001,
			flankMax = (ud and ud.flankingBonusMax) or 1,
			height = (ud and ud.height) or 30,
		}
		unitInfoCache[unitDefID] = info
	end
	return info
end

-- WeaponDefs[].damages builds a new table on every access, so copy it once per weapon.
local function getWeaponDamages(weaponDefID)
	local cached = damageCache[weaponDefID]
	if cached == nil then
		cached = false
		local wd = WeaponDefs[weaponDefID]
		local damages = wd and wd.damages
		if damages then
			cached = {
				base = damages[0] or 0,
				paralyzer = (damages.paralyzeDamageTime or 0) > 0,
				tickMult = 1,
				-- damageAreaOfEffect is a radius (half of the unit-def areaofeffect diameter)
				splashes = (wd.damageAreaOfEffect or 0) >= MIN_SPLASH_RADIUS and (wd.edgeEffectiveness or 0) < 1,
			}
			for k, v in pairs(damages) do
				if type(k) == "number" then
					cached[k] = v
				end
			end
			if wd.type == "BeamLaser" and not wd.beamburst then
				-- engine: salvoSize = int(beamtime * GAME_SPEED), each frame deals 1 / salvoSize
				cached.tickMult = 1 / mathMax(1, mathFloor((wd.beamtime or 0) * GAME_SPEED))
				cached.beamRange = wd.range or 0
				cached.minIntensity = wd.minIntensity or 0
			end
			if (wd.dynDamageExp or 0) > 0 then
				cached.dynExp = wd.dynDamageExp
				cached.dynRange = ((wd.dynDamageRange or 0) > 0) and wd.dynDamageRange or (wd.range or 0)
				cached.dynMin = wd.dynDamageMin or 0
				cached.dynInverted = wd.dynDamageInverted or false
			end
		end
		damageCache[weaponDefID] = cached
	end
	return cached
end

-- How much of its listed damage a weapon deals at this distance (1 when the distance is unknown).
local function distanceFactor(damages, dist3D, dist2D)
	local factor = 1
	if damages.beamRange and damages.beamRange > 0 and dist3D then
		-- engine: hitIntensity = max(minIntensity, 1 - length / (range * 2))
		factor = mathMax(damages.minIntensity, 1 - dist3D / (damages.beamRange * 2))
	end
	if damages.dynExp and damages.dynRange > 0 and dist2D then
		local travelled = mathMin(damages.dynRange, dist2D)
		local mod = 1 - (travelled / damages.dynRange) ^ damages.dynExp
		local dyn = damages.dynInverted and (1 - mod) or mod
		if damages.dynMin > 0 and damages.base > 0 then
			dyn = mathMax(damages.dynMin / damages.base, dyn)
		end
		factor = factor * dyn
	end
	return factor
end

-- Damage one hit of this weapon should deal to this armor class, before flanking.
local function expectedDamage(damages, armorType, dist3D, dist2D)
	local value = damages[armorType] or damages.base
	if not value or value <= 0 then
		return nil
	end
	return value * damages.tickMult * distanceFactor(damages, dist3D, dist2D)
end

local function getUnitWeapons(unitDefID)
	local list = unitWeaponsCache[unitDefID]
	if not list then
		list = {}
		local ud = UnitDefs[unitDefID]
		local seen = {}
		for _, weapon in ipairs((ud and ud.weapons) or {}) do
			local weaponDefID = weapon.weaponDef
			if weaponDefID and not seen[weaponDefID] then
				seen[weaponDefID] = true
				list[#list + 1] = weaponDefID
			end
		end
		unitWeaponsCache[unitDefID] = list
	end
	return list
end

-- Of the attacker's weapons, the one whose damage best explains this hit (closest to 1x).
-- A multiplier the hit can't reach (beyond the flank maximum) rules a weapon out.
local function findWeapon(unitID, info, damage, paralyzer)
	local attackerID = spGetUnitLastAttacker and spGetUnitLastAttacker(unitID)
	local attackerDefID = attackerID and spGetUnitDefID(attackerID)
	if not attackerDefID then
		return nil
	end
	local dist3D, dist2D
	local ax, ay, az = spGetUnitPosition(attackerID)
	local tx, ty, tz = spGetUnitPosition(unitID)
	if ax and tx then
		local dx, dy, dz = tx - ax, ty - ay, tz - az
		dist2D = mathSqrt(dx * dx + dz * dz)
		dist3D = mathSqrt(dx * dx + dy * dy + dz * dz)
	end
	local maxMult = (info.canFlank and info.flankMax or 1) + 0.05
	local bestID, bestScore
	for _, weaponDefID in ipairs(getUnitWeapons(attackerDefID)) do
		local damages = getWeaponDamages(weaponDefID)
		if damages and damages.paralyzer == paralyzer then
			local expected = expectedDamage(damages, info.armorType, dist3D, dist2D)
			if expected then
				local mult = damage / expected
				if mult >= 0.02 and mult <= maxMult then
					local score = mathAbs(mathLog(mult))
					if not bestScore or score < bestScore then
						bestID, bestScore = weaponDefID, score
					end
				end
			end
		end
	end
	return bestID, dist3D, dist2D
end

local function colorOf(hitType)
	return PALETTE[config["color_" .. hitType.key]] or PALETTE.White
end

local function paletteIndex(name)
	for i, paletteName in ipairs(PALETTE_NAMES) do
		if paletteName == name then
			return i
		end
	end
	return 1
end

--------------------------------------------------------------------------------
-- Entries
--------------------------------------------------------------------------------

local function removeEntry(i)
	local entry = entries[i]
	entryByKey[entry.key] = nil
	entries[i] = entries[#entries]
	entries[#entries] = nil
end

local function formatDamage(damage)
	if damage >= 10000 then
		return strFormat("%.0fk", damage / 1000)
	elseif damage >= 1000 then
		return strFormat("%.1fk", damage / 1000)
	elseif damage >= 10 or damage == mathFloor(damage) then
		return tostring(mathFloor(damage + 0.5))
	end
	return strFormat("%.1f", damage)
end

local function buildText(entry)
	local text = formatDamage(entry.damage)
	if not config.showLabels then
		return text
	end
	for _, hitType in ipairs(HIT_TYPES) do
		if hitType.tag and entry.tags[hitType.key] and config["show_" .. hitType.key] then
			if hitType.key == "flank" then
				text = text .. strFormat(" FLANK x%.1f", entry.flankMult)
			elseif hitType.key == "splash" then
				text = text .. strFormat(" SPLASH %d%%", mathFloor(entry.splashMult * 100 + 0.5))
			else
				text = text .. " " .. hitType.tag
			end
		end
	end
	return text
end

local function classify(unitID, unitDefID, damage, paralyzer, weaponDefID)
	local tags = {}
	local flankMult, splashMult = 1, 1
	if paralyzer then
		tags.emp = true
		return tags, flankMult, splashMult
	end
	local info = getUnitInfo(unitDefID)
	local dist3D, dist2D
	if not weaponDefID then
		weaponDefID, dist3D, dist2D = findWeapon(unitID, info, damage, false)
	end
	local damages = weaponDefID and getWeaponDamages(weaponDefID)
	local expected = damages and expectedDamage(damages, info.armorType, dist3D, dist2D)
	if expected then
		local listed = damages[info.armorType] or damages.base
		local ratio = (damages.base > 0) and (listed / damages.base) or math.huge
		if ratio >= STRONG_RATIO then
			tags.strong = true
		elseif ratio <= WEAK_RATIO then
			tags.weak = true
		end
		local mult = damage / expected
		if info.canFlank and mult >= config.flankThreshold then
			tags.flank = true
			flankMult = mathMin(mult, 9.9)
		elseif damages.splashes and mult <= SPLASH_MULT then
			tags.splash = true
			splashMult = mult
		elseif mult <= REDUCED_MULT then
			tags.reduced = true
		end
	end
	if not next(tags) then
		tags.normal = true
	end
	return tags, flankMult, splashMult
end

--------------------------------------------------------------------------------
-- Options registration
--------------------------------------------------------------------------------

local function refreshTexts()
	for i = 1, #entries do
		entries[i].text = nil
	end
end

local function registerOptions()
	if optionsRegistered then
		return
	end
	if not (WG["options"] and WG["options"].addOptions) then
		return
	end
	local options = {}
	local function add(option)
		option.widgetname = WIDGET_NAME
		options[#options + 1] = option
	end

	for _, hitType in ipairs(HIT_TYPES) do
		local showKey, colorKey = "show_" .. hitType.key, "color_" .. hitType.key
		add({
			id = OPTION_PREFIX .. showKey,
			name = hitType.name,
			description = hitType.description,
			type = "bool",
			value = config[showKey],
			onchange = function(_, value)
				config[showKey] = value
				refreshTexts()
			end,
		})
		add({
			id = OPTION_PREFIX .. colorKey,
			name = hitType.name .. " color",
			description = "Color of " .. string.lower(hitType.name) .. ".",
			type = "select",
			options = PALETTE_NAMES,
			value = paletteIndex(config[colorKey]),
			onchange = function(_, value)
				config[colorKey] = PALETTE_NAMES[value] or config[colorKey]
			end,
		})
	end

	add({
		id = OPTION_PREFIX .. "includeAllies",
		name = "Allied players' units",
		description = "Also show hits on units of allied players, not only your own.",
		type = "bool",
		value = config.includeAllies,
		onchange = function(_, value)
			config.includeAllies = value
		end,
	})
	add({
		id = OPTION_PREFIX .. "showLabels",
		name = "Hit type labels",
		description = "Add FLANK / STRONG / RESISTED / SPLASH / REDUCED / EMP after the number.",
		type = "bool",
		value = config.showLabels,
		onchange = function(_, value)
			config.showLabels = value
			refreshTexts()
		end,
	})
	for _, slider in ipairs(SLIDERS) do
		local key = slider.key
		add({
			id = OPTION_PREFIX .. key,
			name = slider.name,
			description = slider.description,
			type = "slider",
			min = slider.min,
			max = slider.max,
			step = slider.step,
			value = config[key],
			onchange = function(_, value)
				config[key] = value
			end,
		})
	end

	WG["options"].addOptions(options)
	optionsRegistered = true
end

local function optionIDs()
	local ids = {}
	for _, hitType in ipairs(HIT_TYPES) do
		ids[#ids + 1] = OPTION_PREFIX .. "show_" .. hitType.key
		ids[#ids + 1] = OPTION_PREFIX .. "color_" .. hitType.key
	end
	ids[#ids + 1] = OPTION_PREFIX .. "includeAllies"
	ids[#ids + 1] = OPTION_PREFIX .. "showLabels"
	for _, slider in ipairs(SLIDERS) do
		ids[#ids + 1] = OPTION_PREFIX .. slider.key
	end
	return ids
end

local function unregisterOptions()
	if WG["options"] and WG["options"].removeOptions then
		WG["options"].removeOptions(optionIDs())
	end
	optionsRegistered = false
end

--------------------------------------------------------------------------------
-- Call-ins
--------------------------------------------------------------------------------

local function updatePlayerState()
	local spec, fv = spGetSpectatingState()
	fullView = (spec and fv) or false
	myTeamID = spGetMyTeamID()
end

function widget:Initialize()
	updatePlayerState()
	registerOptions()
end

function widget:Shutdown()
	unregisterOptions()
end

function widget:PlayerChanged()
	updatePlayerState()
end

function widget:ViewResize(x, y)
	vsx, vsy = x, y
end

function widget:UnitDamaged(unitID, unitDefID, unitTeam, damage, paralyzer, weaponDefID)
	if not damage or damage <= 0 then
		return
	end
	if weaponDefID and weaponDefID < 0 then
		return -- debris, crushing, collisions etc. (only if a future handler passes the weapon)
	end
	if not fullView and not config.includeAllies and unitTeam ~= myTeamID then
		return
	end

	local tags, flankMult, splashMult = classify(unitID, unitDefID, damage, paralyzer, weaponDefID)
	local typeIndex
	for i, hitType in ipairs(HIT_TYPES) do
		if tags[hitType.key] and config["show_" .. hitType.key] then
			typeIndex = i
			break
		end
	end
	if not typeIndex then
		return
	end

	local key = unitID .. ":" .. typeIndex
	local entry = entryByKey[key]
	if entry and entry.age < MERGE_WINDOW then
		entry.damage = entry.damage + damage
		entry.flankMult = mathMax(entry.flankMult, flankMult)
		entry.splashMult = mathMax(entry.splashMult, splashMult)
		for tagKey in pairs(tags) do
			entry.tags[tagKey] = true
		end
		entry.text = nil
		return
	end
	if #entries >= MAX_ENTRIES then
		return
	end

	local x, y, z = spGetUnitPosition(unitID)
	if not x then
		return
	end
	local height = getUnitInfo(unitDefID).height
	entry = {
		key = key,
		unitID = unitID,
		typeIndex = typeIndex,
		damage = damage,
		flankMult = flankMult,
		splashMult = splashMult,
		tags = tags,
		age = 0,
		height = height,
		x = x,
		y = y + height,
		z = z,
		xJitter = (math.random() - 0.5) * 24,
	}
	if entryByKey[key] then
		-- an older number for the same unit and type is still fading out: start a new one
		entryByKey[key].key = key .. ":old"
	end
	entryByKey[key] = entry
	entries[#entries + 1] = entry
end

function widget:Update(dt)
	-- Settings may load after this widget; keep trying until the options are listed
	if not optionsRegistered then
		registerOptions()
	end
	local life = config.duration
	local i = 1
	while i <= #entries do
		local entry = entries[i]
		entry.age = entry.age + dt
		if entry.age >= life then
			removeEntry(i)
		else
			i = i + 1
		end
	end
end

local function getFont()
	return WG.fonts and WG.fonts.getFont and WG.fonts.getFont(2)
end

function widget:DrawScreen()
	if #entries == 0 or spIsGUIHidden() then
		return
	end
	local font = getFont()
	local scale = vsy / 1080
	local life = config.duration
	local baseSize = BASE_FONT_SIZE * config.textSize * scale

	if font then
		font:Begin()
	end
	for i = 1, #entries do
		local entry = entries[i]
		if entry.damage >= config.minDamage then
			local x, y, z = spGetUnitPosition(entry.unitID)
			if x then
				entry.x, entry.y, entry.z = x, y + entry.height, z
			end
			if spIsSphereInView(entry.x, entry.y, entry.z, 40) then
				local sx, sy = spWorldToScreenCoords(entry.x, entry.y, entry.z)
				local t = entry.age / life
				local alpha = (t < 0.6) and 1 or mathMax(0, 1 - (t - 0.6) / 0.4)
				-- pop in slightly larger, bigger hits get bigger numbers
				local pop = 1 + mathMax(0, 0.25 - t) * 1.2
				local weight = 1 + mathMin(0.5, entry.damage / 3000)
				local size = baseSize * pop * weight
				local px = sx + entry.xJitter * scale
				local py = sy + RISE_PIXELS * scale * t
				local c = colorOf(HIT_TYPES[entry.typeIndex])
				if not entry.text then
					entry.text = buildText(entry)
				end
				if font then
					font:SetTextColor(c[1], c[2], c[3], alpha)
					font:SetOutlineColor(0, 0, 0, alpha * 0.9)
					font:Print(entry.text, px, py, size, "co")
				else
					gl.Color(c[1], c[2], c[3], alpha)
					gl.Text(entry.text, px, py, size, "co")
				end
			end
		end
	end
	if font then
		font:End()
	end
	gl.Color(1, 1, 1, 1)
end

--------------------------------------------------------------------------------
-- Saved settings
--------------------------------------------------------------------------------

function widget:GetConfigData()
	local data = {}
	for k, v in pairs(config) do
		data[k] = v
	end
	return data
end

function widget:SetConfigData(data)
	if type(data) ~= "table" then
		return
	end
	-- "Glancing" was split into Splash and Reduced: keep its saved choices for Reduced
	if data.show_reduced == nil and data.show_glancing ~= nil then
		data.show_reduced = data.show_glancing
	end
	if data.color_reduced == nil and data.color_glancing ~= nil then
		data.color_reduced = data.color_glancing
	end
	for k, default in pairs(config) do
		local value = data[k]
		if type(value) == type(default) then
			if type(value) == "string" then
				if PALETTE[value] then
					config[k] = value
				end
			else
				config[k] = value
			end
		end
	end
end
