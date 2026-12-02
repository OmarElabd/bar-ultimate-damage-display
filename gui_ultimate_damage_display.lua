local widget = widget ---@type Widget

function widget:GetInfo()
	return {
		name = "Ultimate Damage Display",
		desc = "Floating damage and healing numbers, colored by hit type: flanking bonus, weapon strong or weak against the target's armor class, splash, reduced hits, EMP and healing. Also HP numbers beside health bars. Options in Settings > Plugin.",
		author = "Omar",
		date = "2026-12-02",
		license = "GNU GPL, v2 or later",
		layer = 0,
		enabled = true,
	}
end

--------------------------------------------------------------------------------
-- How hits are classified
--
-- BAR's widget handler passes widgets only (unit, unitDef, team, damage,
-- paralyzer) for each hit: the weapon and attacker are dropped. The attacker
-- comes from Spring.GetUnitLastAttacker (set by the engine just before the
-- event), and of its weapons the one whose damage best explains the hit is used.
--
-- The engine computes a hit as
--   listed damage for the armor class
--     x tick share and range falloff (beam lasers, dynDamage weapons)
--     x blast falloff  (R - d) / (R - d * edgeEffectiveness), 1 for a direct hit
--     x flanking bonus (from the unit's flanking direction and min/max)
--     x closed-armor multiple
-- The flanking bonus and armor multiple are read from the unit and divided
-- out exactly, so what is left is the blast falloff:
--   * flanking bonus at or above the threshold -> FLANK
--   * weapon damage for this armor class vs its default -> STRONG / RESISTED
--   * blast falloff below 1 from a weapon with a real blast radius -> SPLASH
--   * closed armor, or an unexplained drop to 75% or less -> REDUCED
--
-- Damage that doesn't come straight from a mounted weapon is matched too
-- (found by checking every BAR unit's weapon defs and the damage gadgets):
--   * submunitions and alternate weapons: weapon defs named "<unit>_<weapon>"
--     (cluster munitions, split rockets, underwater variants), plus the
--     attacker's death and self-destruct explosions
--   * chain lightning forks (spark_forkdamage): default damage x fork share
--   * burning ground (area_onhit_damage): a fixed amount per tick
--   * torpedoes and depth charges against land targets (land_damage_mult):
--     reduced, shown as RESISTED
--   * commander D-Gun against commanders: the gadget sets the listed damage,
--     so flanking and armor are not applied
-- Forks and burn ticks are raw damage (no armor class) and show as plain hits.
--
-- Healing has no engine event for widgets: health of units on screen is
-- sampled, damage taken in between is added back, and the rise is shown.
--
-- Widgets only receive hits on units of the allyteam they can read: your own
-- team and allies as a player, everyone as a full-view spectator.
--
-- HP numbers sit to the right of BAR's health bar (its % sits to the left). The
-- bar's place and size follow Health Bars GL4: a camera-facing bar at unit height
-- + 3 + 24 * scale, 2 * 2.56 * 4 * scale wide and thickness * 4 * scale tall, with
-- scale = barScale (* a per-unit size when "variable sizes" is on), fading out
-- between 3200 and 3800 elmos. Its settings are read from WG.healthbars when that
-- widget is on, and its defaults used when it is off, so HP numbers show either way.
--------------------------------------------------------------------------------

local STRONG_RATIO = 1.5 -- armor-class damage / default damage at or above this: strong
-- aircraft are what anti-air is for: hits on them are never tagged strong
local VTOL_ARMOR = Game and Game.armorTypes and Game.armorTypes.vtol
local WEAK_RATIO = 0.67 -- at or below this: weak
local SPLASH_MULT = 0.95 -- blast falloff at or below this, from a weapon with a blast radius: splash
local REDUCED_MULT = 0.75 -- unexplained damage at or below this share: reduced
local MIN_SPLASH_RADIUS = 16 -- elmos; smaller blasts (e.g. LLT, 6) rarely reach a second unit
local MERGE_WINDOW = 0.35 -- seconds: hits of the same type on the same unit add up
local MAX_ENTRIES = 250
local RISE_PIXELS = 45
local BASE_FONT_SIZE = 15

local HEAL_SAMPLE_INTERVAL = 0.25 -- seconds between health samples of units on screen
local HEAL_EMIT_INTERVAL = 1.0 -- healing adds up for this long before it is shown
local HEAL_MIN_FRACTION = 0.02 -- shown only if at least this share of max health (skips idle regen)
local BASELINE_STALE = 0.75 -- a unit not sampled for this long starts a fresh baseline
local NEW_UNIT_QUIET = 2.0 -- seconds after a unit is created, finished, given or taken without healing numbers
local COLORS_VERSION = 3 -- 2: "Strong vs armor" Orange -> Gold; 3: "Weak vs armor" Purple -> Grey, "Splash" Pink -> Yellow

local ZOOM_NEAR = 1500 -- camera distance (elmos) where the zoomed-out minimum starts to apply
local ZOOM_FAR = 4500 -- camera distance where it applies fully
local TEXT_FULL_SIZE_DIST = 1200 -- damage numbers are full size up to this camera distance, then shrink with it
local TEXT_MIN_SCALE = 0.4 -- but never below this share of full size

-- Health Bars GL4 geometry (luaui/Widgets/gui_healthbars_gl4.lua and its shaders)
local BAR_WIDTH = 2.56 -- half width, in bar units
local BAR_SCALE = 4.0 -- bar units to elmos
local BAR_ABOVE_UNIT = 24 -- elmos above the unit's height, times the bar scale
local BAR_HEIGHT_OFFSET = 3
local BAR_FADE_START, BAR_FADE_END, BAR_MIN_ALPHA = 3200, 3800, 0.2
local BAR_FULL = 0.999 -- the bar (and the HP number) hides above this share of max health
local HP_REFRESH_INTERVAL = 0.1 -- seconds between refreshes of the on-screen unit list
local HP_MIN_FONT, HP_MAX_FONT = 7, 26 -- pixels; smaller than the minimum is not drawn

--------------------------------------------------------------------------------
-- Options
--------------------------------------------------------------------------------

local WIDGET_NAME = "Ultimate Damage Display"
local OPTION_PREFIX = "ultimate_damage_display__"

local PALETTE_NAMES = { "White", "Yellow", "Gold", "Orange", "Red", "Pink", "Purple", "Blue", "Cyan", "Green", "Grey" }
local PALETTE = {
	White = { 1, 1, 1 },
	Yellow = { 1, 1, 0.25 },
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
		color = "Gold",
		description = "The weapon does extra damage to this unit's armor class (e.g. anti-air vs aircraft).",
	},
	{
		key = "weak",
		name = "Weak vs armor",
		tag = "RESISTED",
		color = "Grey",
		description = "The weapon does reduced damage to this unit's armor class (e.g. a ground gun vs aircraft).",
	},
	{
		key = "splash",
		name = "Splash hits",
		tag = "SPLASH",
		color = "Yellow",
		description = "Caught in a blast aimed elsewhere. The % is how much of a direct hit it did.",
	},
	{
		key = "reduced",
		name = "Reduced hits",
		tag = "REDUCED",
		color = "Grey",
		description = "Less damage because the building has its armor closed, or for a reason the widget can't see.",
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
	{
		key = "heal",
		name = "Healing",
		tag = nil,
		color = "Green",
		description = "Health regained by units from repair, regeneration or healing, shown as +number. Not shown for buildings, or for idle regeneration under 2% of max health per second.",
	},
}
local HEAL_TYPE_INDEX = #HIT_TYPES

local config = {
	includeAllies = true,
	showLabels = true,
	zoomFilter = true,
	showHP = true,
	hpShowMax = true,
	color_hp = "White",
	textSize = 1.0,
	hpTextSize = 1.0,
	duration = 1.2,
	minDamage = 0,
	zoomMinDamage = 500,
	flankThreshold = 1.2,
}
for _, hitType in ipairs(HIT_TYPES) do
	config["show_" .. hitType.key] = true
	config["color_" .. hitType.key] = hitType.color
end

local BOOLS = {
	{
		key = "includeAllies",
		name = "Allied players' units",
		description = "Also show hits and healing on units of allied players, not only your own.",
	},
	{
		key = "showLabels",
		name = "Hit type labels",
		description = "Add FLANK / x1.5 (strong vs armor) / RESISTED / SPLASH / REDUCED / EMP after the number.",
	},
	{
		key = "zoomFilter",
		name = "Fewer numbers when zoomed out",
		description = "The further the camera is from a hit, the bigger it must be to show (see Zoomed-out minimum).",
	},
	{
		key = "showHP",
		name = "HP numbers on health bars",
		description = "Current health beside each health bar, on the side opposite BAR's %. Shows even with BAR's health bars turned off, and follows their scale, thickness and size settings.",
	},
	{
		key = "hpShowMax",
		name = "Show max HP",
		description = "Show HP as 1234/2000 instead of 1234.",
	},
}

local SLIDERS = {
	{
		key = "textSize",
		name = "Text size",
		min = 0.5,
		max = 2.5,
		step = 0.1,
		description = "Size of the damage and healing numbers up close. They shrink as you zoom out (to 40% at most).",
	},
	{
		key = "hpTextSize",
		name = "HP number size",
		min = 0.5,
		max = 3,
		step = 0.1,
		description = "Size of the HP numbers relative to the health bar. Bigger numbers also stay readable further out (numbers under 7 pixels are hidden).",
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
		name = "Minimum shown",
		min = 0,
		max = 500,
		step = 5,
		description = "Hide numbers below this. Rapid hits on one unit add up first, so flamethrowers still show.",
	},
	{
		key = "zoomMinDamage",
		name = "Zoomed-out minimum",
		min = 50,
		max = 5000,
		step = 50,
		description = "Smallest number still shown when zoomed far out. In between, the minimum rises gradually with camera distance.",
	},
	{
		key = "flankThreshold",
		name = "Flank threshold",
		min = 1.05,
		max = 1.95,
		step = 0.05,
		description = "Flanking bonus needed to count as a flank hit (max 2x).",
	},
}

local registeredOptionIDs = nil

--------------------------------------------------------------------------------
-- Locals
--------------------------------------------------------------------------------

local spGetUnitPosition = Spring.GetUnitPosition
local spGetUnitDefID = Spring.GetUnitDefID
local spGetUnitTeam = Spring.GetUnitTeam
local spGetUnitAllyTeam = Spring.GetUnitAllyTeam
local spGetUnitHealth = Spring.GetUnitHealth
local spGetUnitLastAttacker = Spring.GetUnitLastAttacker
local spGetUnitIsDead = Spring.GetUnitIsDead
local spGetUnitFlanking = Spring.GetUnitFlanking
local spGetUnitArmored = Spring.GetUnitArmored
local spGetUnitVectors = Spring.GetUnitVectors
local spGetVisibleUnits = Spring.GetVisibleUnits
local spGetUnitViewPosition = Spring.GetUnitViewPosition
local spGetCameraVectors = Spring.GetCameraVectors
local spGetCameraPosition = Spring.GetCameraPosition
local spWorldToScreenCoords = Spring.WorldToScreenCoords
local spIsSphereInView = Spring.IsSphereInView
local spIsGUIHidden = Spring.IsGUIHidden
local spGetSpectatingState = Spring.GetSpectatingState
local spGetMyTeamID = Spring.GetMyTeamID
local spGetMyAllyTeamID = Spring.GetMyAllyTeamID

local mathFloor, mathMax, mathMin, mathAbs, mathLog, mathSqrt =
	math.floor, math.max, math.min, math.abs, math.log, math.sqrt
local strFormat = string.format
local GAME_SPEED = (Game and Game.gameSpeed) or 30
local ALL_UNITS = Spring.ALL_UNITS or -1

local vsx, vsy = Spring.GetViewGeometry()
local myTeamID = spGetMyTeamID()
local myAllyTeamID = spGetMyAllyTeamID()
local fullView = false

local entries = {} -- active numbers
local entryByKey = {} -- unitID .. ":" .. type index -> entry, for merging

local unitInfoCache = {} -- unitDefID -> { armorType, canFlank, flankMax, height }
local damageCache = {} -- weaponDefID -> damage info or false
local unitWeaponsCache = {} -- unitDefID -> { weaponDefID, ... }

local clock = 0
local healSampleTimer = 0
local healTrack = {} -- unitID -> { health, maxHealth, time, pending, pendingSince }
local damageSince = {} -- unitID -> damage taken since the last health sample
local quietUntil = {} -- unitID -> clock time until which new units show no healing

local hpUnits = {} -- units on screen, refreshed every HP_REFRESH_INTERVAL
local hpRefreshTimer = HP_REFRESH_INTERVAL
local barSizeCache = {} -- unitDefID -> Health Bars GL4 per-unit size multiplier
-- Health Bars GL4 settings, read every frame (its defaults when it is off)
local hbScale, hbHeight, hbVariable, hbWhenGuiHidden = 1, 0.9, true, false

--------------------------------------------------------------------------------
-- Definitions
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
			-- buildings (factories, defenses, walls...) never show healing
			isBuilding = ud ~= nil and (ud.isBuilding or ud.isFactory or ud.isImmobile) and true or false,
			isCommander = ud ~= nil and ud.customParams ~= nil and ud.customParams.iscommander ~= nil,
			-- walls (dragon's teeth, fortification walls: customParams.objectify): no damage numbers
			isWall = ud ~= nil and ud.customParams ~= nil and ud.customParams.objectify ~= nil,
		}
		unitInfoCache[unitDefID] = info
	end
	return info
end

local function readHealthBarSettings()
	local hb = WG.healthbars
	hbScale = (hb and hb.getScale and hb.getScale()) or 1
	hbHeight = (hb and hb.getHeight and hb.getHeight()) or 0.9
	if hb and hb.getVariableSizes then
		hbVariable = hb.getVariableSizes() and true or false
	else
		hbVariable = true
	end
	hbWhenGuiHidden = (hb and hb.getDrawWhenGuiHidden and hb.getDrawWhenGuiHidden()) or false
end

-- Health Bars GL4's per-unit size, used when "variable sizes" is on (same formula).
local function barSizeMultiplier(unitDefID)
	local mult = barSizeCache[unitDefID]
	if not mult then
		local ud = UnitDefs[unitDefID]
		local dims = Spring.GetUnitDefDimensions and Spring.GetUnitDefDimensions(unitDefID)
		local radius = (dims and dims.radius) or 0
		local power = (ud and ud.power) or 0
		local health = (ud and ud.health) or 0
		mult = mathMin(1.45, mathMax(0.85, radius / 150 + mathMin(0.6, power / 4000))) + mathMin(0.6, health / 22000)
		barSizeCache[unitDefID] = mult
	end
	return mult
end

-- Scale of this unit's health bar, and the height of its bottom edge above the unit.
local function barGeometry(unitDefID)
	local scale = (hbVariable and barSizeMultiplier(unitDefID) or 1) * hbScale
	local bottom = getUnitInfo(unitDefID).height + BAR_HEIGHT_OFFSET + BAR_ABOVE_UNIT * scale
	return scale, bottom
end

-- Damage and healing numbers start just above the health bar.
local function numbersHeight(unitDefID)
	local scale, bottom = barGeometry(unitDefID)
	return bottom + hbHeight * BAR_SCALE * scale + 4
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
				range = wd.range or 0,
				blastRadius = wd.damageAreaOfEffect or 0,
				-- damageAreaOfEffect is a radius (half of the unit-def areaofeffect diameter)
				splashes = (wd.damageAreaOfEffect or 0) >= MIN_SPLASH_RADIUS and (wd.edgeEffectiveness or 0) < 1,
			}
			for k, v in pairs(damages) do
				if type(k) == "number" then
					cached[k] = v
				end
			end
			if wd.type == "BeamLaser" then
				-- every beam laser loses damage toward max range (CBeamLaser: hitIntensity), beamburst or not
				cached.beamRange = wd.range or 0
				cached.minIntensity = wd.minIntensity or 0
				if not wd.beamburst then
					-- engine: salvoSize = int(beamtime * GAME_SPEED), each frame deals 1 / salvoSize
					cached.tickMult = 1 / mathMax(1, mathFloor((wd.beamtime or 0) * GAME_SPEED))
				end
			end
			local cp = wd.customParams or {}
			cached.sparkFork = tonumber(cp.spark_forkdamage) -- chain lightning: forks deal default damage x this
			cached.burnDamage = tonumber(cp.area_onhit_damage) -- burning ground: this much per tick
			cached.landMult = tonumber(cp.land_damage_mult) -- against targets on land
			cached.isDGun = wd.type == "DGun"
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

-- Weapon defs by the unit they belong to: BAR names them "<unit name>_<weapon>" (unit names can
-- contain underscores), which also finds submunitions and alternates that are not mounted.
local weaponsByUnitName = nil
local function buildWeaponsByUnitName()
	weaponsByUnitName = {}
	for weaponDefID, wd in pairs(WeaponDefs) do
		local name = wd.name
		if type(name) == "string" then
			local pos = 0
			while true do
				pos = string.find(name, "_", pos + 1, true)
				if not pos then
					break
				end
				local prefix = string.sub(name, 1, pos - 1)
				if UnitDefNames[prefix] then
					local list = weaponsByUnitName[prefix] or {}
					list[#list + 1] = weaponDefID
					weaponsByUnitName[prefix] = list
				end
			end
		end
	end
end

-- Every weapon def whose damage this unit can cause: mounted weapons (fired from the unit, so
-- they must reach the target), its other weapon defs (submunitions, split rockets, alternates)
-- and its death and self-destruct explosions (only while it is dying).
local function getUnitWeapons(unitDefID)
	local weapons = unitWeaponsCache[unitDefID]
	if not weapons then
		weapons = { ids = {}, mounted = {}, explosion = {} }
		local ud = UnitDefs[unitDefID]
		local seen = {}
		local function add(weaponDefID)
			if weaponDefID and not seen[weaponDefID] then
				seen[weaponDefID] = true
				weapons.ids[#weapons.ids + 1] = weaponDefID
				return true
			end
		end
		for _, weapon in ipairs((ud and ud.weapons) or {}) do
			if add(weapon.weaponDef) then
				weapons.mounted[weapon.weaponDef] = true
			end
		end
		if ud then
			if not weaponsByUnitName then
				buildWeaponsByUnitName()
			end
			for _, weaponDefID in ipairs(weaponsByUnitName[ud.name] or {}) do
				add(weaponDefID)
			end
			for _, key in ipairs({ "deathExplosion", "selfDExplosion" }) do
				local name = ud[key]
				local wd = type(name) == "string" and WeaponDefNames[string.lower(name)]
				if wd and add(wd.id) then
					weapons.explosion[wd.id] = true
				end
			end
		end
		unitWeaponsCache[unitDefID] = weapons
	end
	return weapons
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

-- Damage one hit of this weapon deals to this armor class at this distance, before
-- blast falloff, flanking and armor.
local function expectedDamage(damages, armorType, dist3D, dist2D)
	local value = damages[armorType] or damages.base
	if not value or value <= 0 then
		return nil
	end
	return value * damages.tickMult * distanceFactor(damages, dist3D, dist2D)
end

--------------------------------------------------------------------------------
-- Per-hit engine state
--------------------------------------------------------------------------------

-- The flanking bonus this hit got, recomputed from the unit's flanking state. The engine
-- moves the flanking direction toward the attack before computing the bonus, and the
-- event fires right after, so the direction read here is the one it used.
-- nil when it can't be read (then it is inferred from the damage instead).
local function flankingBonus(unitID, attackerID)
	if not (spGetUnitFlanking and attackerID) then
		return nil
	end
	local mode, _, minDamage, maxDamage, dirX, dirY, dirZ = spGetUnitFlanking(unitID)
	if not (mode and minDamage and dirX) then
		return nil
	end
	if mode <= 0 then
		return 1
	end
	local ax, ay, az = spGetUnitPosition(attackerID)
	local ux, uy, uz = spGetUnitPosition(unitID)
	if not (ax and ux) then
		return nil
	end
	local vx, vy, vz = ax - ux, ay - uy, az - uz
	local length = mathSqrt(vx * vx + vy * vy + vz * vz)
	local dot = 0
	if length > 0.0001 then
		vx, vy, vz = vx / length, vy / length, vz / length
		if mode ~= 1 then
			-- modes 2 and 3 work in the unit's own coordinates
			local front, up, right = nil, nil, nil
			if spGetUnitVectors then
				front, up, right = spGetUnitVectors(unitID)
			end
			if not (front and up and right) then
				return nil
			end
			vx, vy, vz = vx * right[1] + vy * right[2] + vz * right[3],
				vx * up[1] + vy * up[2] + vz * up[3],
				vx * front[1] + vy * front[2] + vz * front[3]
		end
		dot = vx * dirX + vy * dirY + vz * dirZ
	end
	local avg = (minDamage + maxDamage) * 0.5
	local dif = (maxDamage - minDamage) * 0.5
	return avg - dot * dif
end

local function armorMultiple(unitID)
	if not spGetUnitArmored then
		return 1
	end
	local armored, multiple = spGetUnitArmored(unitID)
	if armored and multiple then
		return multiple
	end
	return 1
end

-- Of the attacker's weapons, the one whose damage best explains this hit: the blast
-- falloff left over should be at most 1 (a bit more when flanking had to be guessed),
-- and closest to 1 wins.
-- Each weapon can explain a hit in a few ways ("kinds"): a normal hit, a chain lightning fork,
-- a burning-ground tick, or a hit on a land target by a weapon that does less there.
local function pickWeapon(attackerDefID, info, damage, knownMult, maxResidual, dist3D, dist2D, onLand, attackerDying)
	local bestID, bestKind, bestExpected, bestScore
	local function consider(weaponDefID, kind, expected)
		if expected and expected > 0 then
			local residual = damage / (expected * knownMult)
			if residual >= 0.02 and residual <= maxResidual then
				local score = mathAbs(mathLog(residual))
				if not bestScore or score < bestScore then
					bestID, bestKind, bestExpected, bestScore = weaponDefID, kind, expected, score
				end
			end
		end
	end
	local weapons = getUnitWeapons(attackerDefID)
	for _, weaponDefID in ipairs(weapons.ids) do
		local damages = getWeaponDamages(weaponDefID)
		local usable = damages and not damages.paralyzer
		if usable and weapons.explosion[weaponDefID] then
			usable = attackerDying -- death explosions only come from a dying unit
		elseif usable and attackerDying and not weapons.explosion[weaponDefID] then
			usable = damages.burnDamage ~= nil -- a dying unit's earlier shots can still be burning
		end
		if usable and weapons.mounted[weaponDefID] and dist2D and damages.range > 0 then
			-- fired from the attacker: the target must be within reach (with some slack for blast and movement)
			usable = dist2D <= damages.range * 1.15 + damages.blastRadius + 50
		end
		if usable then
			local expected = expectedDamage(damages, info.armorType, dist3D, dist2D)
			consider(weaponDefID, "hit", expected)
			if expected and damages.landMult and onLand then
				consider(weaponDefID, "land", expected * damages.landMult)
			end
			if damages.sparkFork then
				consider(weaponDefID, "fork", damages.base * damages.sparkFork)
			end
			if damages.burnDamage then
				consider(weaponDefID, "burn", damages.burnDamage)
			end
		end
	end
	return bestID, bestKind, bestExpected
end

local function classify(unitID, unitDefID, damage, paralyzer, weaponDefID)
	local tags = {}
	local flankMult, splashMult, strongMult = 1, 1, 1
	if paralyzer then
		tags.emp = true
		return tags, flankMult, splashMult, strongMult
	end

	local info = getUnitInfo(unitDefID)
	local attackerID = spGetUnitLastAttacker and spGetUnitLastAttacker(unitID)
	local attackerDefID = attackerID and spGetUnitDefID(attackerID)

	local dist3D, dist2D
	if attackerDefID then
		local ax, ay, az = spGetUnitPosition(attackerID)
		local tx, ty, tz = spGetUnitPosition(unitID)
		if ax and tx then
			local dx, dy, dz = tx - ax, ty - ay, tz - az
			dist2D = mathSqrt(dx * dx + dz * dz)
			dist3D = mathSqrt(dx * dx + dy * dy + dz * dz)
		end
	end

	local flank = attackerDefID and flankingBonus(unitID, attackerID)
	local armor = armorMultiple(unitID)
	local knownMult = (flank or 1) * armor
	local maxResidual = flank and 1.05 or ((info.canFlank and info.flankMax or 1) + 0.05)

	if flank and flank >= config.flankThreshold then
		tags.flank = true
		flankMult = flank
	end
	if armor < 0.999 then
		tags.reduced = true
	end

	local kind, expected = "hit", nil
	if not weaponDefID and attackerDefID then
		local _, ty = spGetUnitPosition(unitID)
		local dying = spGetUnitIsDead and spGetUnitIsDead(attackerID) and true or false
		weaponDefID, kind, expected =
			pickWeapon(attackerDefID, info, damage, knownMult, maxResidual, dist3D, dist2D, (ty or 0) > 0, dying)
	end
	local damages = weaponDefID and getWeaponDamages(weaponDefID)
	if damages and not expected then
		expected = expectedDamage(damages, info.armorType, dist3D, dist2D)
	end

	if damages and damages.isDGun and info.isCommander and attackerDefID and getUnitInfo(attackerDefID).isCommander then
		-- commander D-Gun on a commander: the gadget sets the listed damage, no flanking or armor
		knownMult = 1
		tags.flank, tags.reduced, flankMult = nil, nil, 1
	end

	if expected and (kind == "fork" or kind == "burn") then
		-- raw damage added by a gadget: no armor class, no blast falloff
		if kind == "burn" then
			tags.flank, flankMult = nil, 1
		end
	elseif expected then
		local listed = damages[info.armorType] or damages.base
		local ratio = (damages.base > 0) and (listed / damages.base) or math.huge
		if ratio >= STRONG_RATIO and info.armorType ~= VTOL_ARMOR then
			tags.strong = true
			strongMult = ratio
		elseif ratio <= WEAK_RATIO or kind == "land" then
			tags.weak = true
		end

		local residual = damage / (expected * knownMult)
		if not flank and info.canFlank and residual >= config.flankThreshold then
			-- flanking state unreadable: infer it from the damage instead
			tags.flank = true
			flankMult = mathMin(residual, 9.9)
			residual = 1
		end
		if damages.splashes and residual <= SPLASH_MULT then
			tags.splash = true
			splashMult = residual
		elseif residual <= REDUCED_MULT then
			tags.reduced = true
		end
	end

	if not next(tags) then
		tags.normal = true
	end
	return tags, flankMult, splashMult, strongMult
end

--------------------------------------------------------------------------------
-- Entries
--------------------------------------------------------------------------------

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

local function removeEntry(i)
	local entry = entries[i]
	if entryByKey[entry.key] == entry then
		entryByKey[entry.key] = nil
	end
	entries[i] = entries[#entries]
	entries[#entries] = nil
end

local function formatAmount(amount)
	if amount >= 10000 then
		return strFormat("%.0fk", amount / 1000)
	elseif amount >= 1000 then
		return strFormat("%.1fk", amount / 1000)
	elseif amount >= 10 or amount == mathFloor(amount) then
		return tostring(mathFloor(amount + 0.5))
	end
	return strFormat("%.1f", amount)
end

local function buildText(entry)
	if entry.typeIndex == HEAL_TYPE_INDEX then
		return "+" .. formatAmount(entry.amount)
	end
	local text = formatAmount(entry.amount)
	if not config.showLabels then
		return text
	end
	for _, hitType in ipairs(HIT_TYPES) do
		if hitType.tag and entry.tags[hitType.key] and config["show_" .. hitType.key] then
			if hitType.key == "flank" then
				text = text .. strFormat(" FLANK x%.1f", entry.flankMult)
			elseif hitType.key == "splash" then
				text = text .. strFormat(" SPLASH (%d%%)", mathFloor(entry.splashMult * 100 + 0.5))
			elseif hitType.key == "strong" then
				-- the weapon's damage to this armor class over its default damage
				local mult = entry.strongMult
				if mult >= 100 then
					text = text .. " x100+"
				elseif mult >= 10 then
					text = text .. strFormat(" x%d", mathFloor(mult + 0.5))
				else
					text = text .. strFormat(" x%.1f", mult)
				end
			else
				text = text .. " " .. hitType.tag
			end
		end
	end
	return text
end

local function addEntry(unitID, unitDefID, typeIndex, amount, tags, flankMult, splashMult, strongMult)
	strongMult = strongMult or 1
	local key = unitID .. ":" .. typeIndex
	local entry = entryByKey[key]
	if entry and entry.age < MERGE_WINDOW then
		entry.amount = entry.amount + amount
		entry.flankMult = mathMax(entry.flankMult, flankMult)
		entry.splashMult = mathMax(entry.splashMult, splashMult)
		entry.strongMult = mathMax(entry.strongMult, strongMult)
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
	local height = numbersHeight(unitDefID)
	entry = {
		key = key,
		unitID = unitID,
		typeIndex = typeIndex,
		amount = amount,
		flankMult = flankMult,
		splashMult = splashMult,
		strongMult = strongMult,
		tags = tags,
		age = 0,
		height = height,
		x = x,
		y = y + height,
		z = z,
		xJitter = (math.random() - 0.5) * 24,
	}
	-- an older number for the same unit and type may still be fading out; it keeps going
	entryByKey[key] = entry
	entries[#entries + 1] = entry
end

local function refreshTexts()
	for i = 1, #entries do
		entries[i].text = nil
	end
end

--------------------------------------------------------------------------------
-- Healing
--------------------------------------------------------------------------------

-- Same rule the engine applies to hit events: your allyteam as a player, everyone in full view.
local function canShowUnit(unitID, unitTeam)
	if fullView then
		return true
	end
	if spGetUnitAllyTeam(unitID) ~= myAllyTeamID then
		return false
	end
	return config.includeAllies or unitTeam == myTeamID
end

local function sampleHealing()
	local units = spGetVisibleUnits(ALL_UNITS, 30, true) or {}
	for i = 1, #units do
		local unitID = units[i]
		local unitTeam = spGetUnitTeam(unitID)
		local unitDefID = spGetUnitDefID(unitID)
		if unitTeam and unitDefID and not getUnitInfo(unitDefID).isBuilding and canShowUnit(unitID, unitTeam) then
			local health, maxHealth, _, _, buildProgress = spGetUnitHealth(unitID)
			if health and maxHealth and maxHealth > 0 then
				local track = healTrack[unitID]
				local beingBuilt = (buildProgress or 1) < 1
				-- under construction, or just created/finished/given: health rising is not healing
				local fresh = beingBuilt or (quietUntil[unitID] or 0) > clock
				if
					not track
					or fresh
					or track.building -- first sample after construction ended: start counting from here
					or (clock - track.time) > BASELINE_STALE
					or track.maxHealth ~= maxHealth -- XP raised max health: rescaled, not healed
				then
					track = track or { pending = 0, pendingSince = clock }
					healTrack[unitID] = track
					track.health, track.maxHealth, track.time = health, maxHealth, clock
					track.building = beingBuilt
					if fresh then
						track.pending = 0
					end
				else
					local gained = health - track.health + (damageSince[unitID] or 0)
					track.health, track.time = health, clock
					if gained > 0.01 then
						if track.pending <= 0 then
							track.pendingSince = clock
						end
						track.pending = track.pending + gained
					end
				end
				damageSince[unitID] = nil

				if track.pending > 0 and (clock - track.pendingSince) >= HEAL_EMIT_INTERVAL then
					if track.pending >= maxHealth * HEAL_MIN_FRACTION and config.show_heal then
						addEntry(unitID, unitDefID, HEAL_TYPE_INDEX, track.pending, {}, 1, 1)
					end
					track.pending = 0
				end
			end
		end
	end
	-- forget units that haven't been on screen for a while
	for unitID, track in pairs(healTrack) do
		if clock - track.time > 5 then
			healTrack[unitID] = nil
			damageSince[unitID] = nil
		end
	end
	for unitID, untilTime in pairs(quietUntil) do
		if untilTime <= clock then
			quietUntil[unitID] = nil
		end
	end
end

--------------------------------------------------------------------------------
-- Options registration
--------------------------------------------------------------------------------

local function registerOptions()
	if registeredOptionIDs then
		return
	end
	if not (WG["options"] and WG["options"].addOptions) then
		return
	end
	local options, ids = {}, {}
	local function add(option)
		option.widgetname = WIDGET_NAME
		options[#options + 1] = option
		ids[#ids + 1] = option.id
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
	for _, bool in ipairs(BOOLS) do
		local key = bool.key
		add({
			id = OPTION_PREFIX .. key,
			name = bool.name,
			description = bool.description,
			type = "bool",
			value = config[key],
			onchange = function(_, value)
				config[key] = value
				refreshTexts()
			end,
		})
	end
	add({
		id = OPTION_PREFIX .. "color_hp",
		name = "HP number color",
		description = "Color of the HP numbers beside health bars.",
		type = "select",
		options = PALETTE_NAMES,
		value = paletteIndex(config.color_hp),
		onchange = function(_, value)
			config.color_hp = PALETTE_NAMES[value] or config.color_hp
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
	registeredOptionIDs = ids
end

local function unregisterOptions()
	if registeredOptionIDs and WG["options"] and WG["options"].removeOptions then
		WG["options"].removeOptions(registeredOptionIDs)
	end
	registeredOptionIDs = nil
end

--------------------------------------------------------------------------------
-- Call-ins
--------------------------------------------------------------------------------

local function updatePlayerState()
	local spec, fv = spGetSpectatingState()
	fullView = (spec and fv) or false
	myTeamID = spGetMyTeamID()
	myAllyTeamID = spGetMyAllyTeamID()
	healTrack, damageSince = {}, {}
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

function widget:UnitDestroyed(unitID)
	healTrack[unitID] = nil
	damageSince[unitID] = nil
	quietUntil[unitID] = nil
end

-- New units (built, spawned, resurrected, given or taken) show no healing for a moment.
local function quietNewUnit(unitID)
	quietUntil[unitID] = clock + NEW_UNIT_QUIET
	local track = healTrack[unitID]
	if track then
		track.pending = 0
	end
end

function widget:UnitCreated(unitID)
	quietNewUnit(unitID)
end

function widget:UnitFinished(unitID)
	quietNewUnit(unitID)
end

function widget:UnitGiven(unitID)
	quietNewUnit(unitID)
end

function widget:UnitTaken(unitID)
	quietNewUnit(unitID)
end

function widget:UnitDamaged(unitID, unitDefID, unitTeam, damage, paralyzer, weaponDefID)
	if not damage or damage <= 0 then
		return
	end
	if weaponDefID and weaponDefID < 0 then
		return -- debris, crushing, collisions etc. (only if a future handler passes the weapon)
	end
	if not paralyzer and healTrack[unitID] then
		damageSince[unitID] = (damageSince[unitID] or 0) + damage -- so healing isn't hidden by it
	end
	if not fullView and not config.includeAllies and unitTeam ~= myTeamID then
		return
	end
	if getUnitInfo(unitDefID).isWall then
		return
	end

	local tags, flankMult, splashMult, strongMult = classify(unitID, unitDefID, damage, paralyzer, weaponDefID)
	local typeIndex
	for i, hitType in ipairs(HIT_TYPES) do
		if tags[hitType.key] and config["show_" .. hitType.key] then
			typeIndex = i
			break
		end
	end
	if typeIndex then
		addEntry(unitID, unitDefID, typeIndex, damage, tags, flankMult, splashMult, strongMult)
	end
end

function widget:Update(dt)
	-- Settings may load after this widget; keep trying until the options are listed
	if not registeredOptionIDs then
		registerOptions()
	end
	clock = clock + dt
	readHealthBarSettings()

	if config.showHP then
		hpRefreshTimer = hpRefreshTimer + dt
		if hpRefreshTimer >= HP_REFRESH_INTERVAL then
			hpRefreshTimer = 0
			hpUnits = spGetVisibleUnits(ALL_UNITS, 30, false) or {}
		end
	end

	if config.show_heal then
		healSampleTimer = healSampleTimer + dt
		if healSampleTimer >= HEAL_SAMPLE_INTERVAL then
			healSampleTimer = 0
			sampleHealing()
		end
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

-- The smallest number shown at this camera distance.
local function minimumAt(distance)
	local minimum = config.minDamage
	if config.zoomFilter and config.zoomMinDamage > minimum and distance > ZOOM_NEAR then
		local t = mathMin(1, (distance - ZOOM_NEAR) / (ZOOM_FAR - ZOOM_NEAR))
		minimum = minimum + t * (config.zoomMinDamage - minimum)
	end
	return minimum
end

local function formatHP(value)
	if value >= 10000 then
		local text = strFormat("%.1fk", value / 1000)
		return (text:gsub("%.0k$", "k"))
	end
	return tostring(mathFloor(value + 0.5))
end

-- HP beside each damaged unit's health bar, sized and faded like the bar.
local function drawHPNumbers(font, camX, camY, camZ)
	local vectors = spGetCameraVectors and spGetCameraVectors()
	local right, up = vectors and vectors.right, vectors and vectors.up
	if not (right and up) then
		return
	end
	local c = PALETTE[config.color_hp] or PALETTE.White
	for i = 1, #hpUnits do
		local unitID = hpUnits[i]
		local health, maxHealth, _, _, buildProgress = spGetUnitHealth(unitID)
		if
			health
			and maxHealth
			and maxHealth > 0
			and health > 0
			and health < maxHealth * BAR_FULL
			and (buildProgress or 1) >= 1
		then
			local unitDefID = spGetUnitDefID(unitID)
			local x, y, z
			if spGetUnitViewPosition then
				x, y, z = spGetUnitViewPosition(unitID)
			end
			if not x then
				x, y, z = spGetUnitPosition(unitID)
			end
			if x and unitDefID then
				local scale, bottom = barGeometry(unitDefID)
				local barHeight = hbHeight * BAR_SCALE * scale
				local by = y + bottom + barHeight * 0.5 -- vertical middle of the bar
				local dx, dy, dz = x - camX, by - camY, z - camZ
				local distance = mathSqrt(dx * dx + dy * dy + dz * dz)
				local alpha = 1 - mathMin(1, mathMax(0, (distance - BAR_FADE_START) / (BAR_FADE_END - BAR_FADE_START)))
				if alpha >= BAR_MIN_ALPHA then
					-- just past the bar's right end
					local offset = BAR_WIDTH * BAR_SCALE * scale + barHeight * 0.4
					local ax, ay, az = x + right[1] * offset, by + right[2] * offset, z + right[3] * offset
					local sx, sy = spWorldToScreenCoords(ax, ay, az)
					local tx, ty = spWorldToScreenCoords(ax + up[1] * barHeight, ay + up[2] * barHeight, az + up[3] * barHeight)
					local barPixels = mathSqrt((tx - sx) ^ 2 + (ty - sy) ^ 2)
					local size = mathMin(HP_MAX_FONT * config.hpTextSize, barPixels * 1.3 * config.hpTextSize)
					if size >= HP_MIN_FONT then
						local text = formatHP(health)
						if config.hpShowMax then
							text = text .. "/" .. formatHP(maxHealth)
						end
						if font then
							font:SetTextColor(c[1], c[2], c[3], alpha)
							font:SetOutlineColor(0, 0, 0, alpha * 0.9)
							font:Print(text, sx, sy, size, "vo")
						else
							gl.Color(c[1], c[2], c[3], alpha)
							gl.Text(text, sx, sy, size, "vo")
						end
					end
				end
			end
		end
	end
end

function widget:DrawScreen()
	local guiHidden = spIsGUIHidden()
	local drawHP = config.showHP and #hpUnits > 0 and (not guiHidden or hbWhenGuiHidden)
	local drawEntries = #entries > 0 and not guiHidden
	if not (drawHP or drawEntries) then
		return
	end
	local font = getFont()
	local scale = vsy / 1080
	local life = config.duration
	local baseSize = BASE_FONT_SIZE * config.textSize * scale
	local camX, camY, camZ = spGetCameraPosition()

	if font then
		font:Begin()
	end
	if drawHP then
		drawHPNumbers(font, camX, camY, camZ)
	end
	for i = 1, (drawEntries and #entries or 0) do
		local entry = entries[i]
		local x, y, z = spGetUnitPosition(entry.unitID)
		if x then
			entry.x, entry.y, entry.z = x, y + entry.height, z
		end
		local dx, dy, dz = entry.x - camX, entry.y - camY, entry.z - camZ
		local distance = mathSqrt(dx * dx + dy * dy + dz * dz)
		if entry.amount >= minimumAt(distance) and spIsSphereInView(entry.x, entry.y, entry.z, 40) then
			-- smaller when zoomed out, like the world: full size up close, then in proportion to distance
			local zoomScale = mathMax(TEXT_MIN_SCALE, mathMin(1, TEXT_FULL_SIZE_DIST / mathMax(distance, 1)))
			local sx, sy = spWorldToScreenCoords(entry.x, entry.y, entry.z)
			local t = entry.age / life
			local alpha = (t < 0.6) and 1 or mathMax(0, 1 - (t - 0.6) / 0.4)
			-- pop in slightly larger, bigger amounts get bigger numbers
			local pop = 1 + mathMax(0, 0.25 - t) * 1.2
			local weight = 1 + mathMin(0.5, entry.amount / 3000)
			local size = baseSize * pop * weight * zoomScale
			local px = sx + entry.xJitter * scale * zoomScale
			local py = sy + RISE_PIXELS * scale * zoomScale * t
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
	data.colorsVersion = COLORS_VERSION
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
	-- defaults that changed: settings saved before then move to the new color
	local savedVersion = data.colorsVersion or 1
	if savedVersion < 2 and data.color_strong == "Orange" then
		data.color_strong = "Gold"
	end
	if savedVersion < 3 then
		if data.color_weak == "Purple" then
			data.color_weak = "Grey"
		end
		if data.color_splash == "Pink" then
			data.color_splash = "Yellow"
		end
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
