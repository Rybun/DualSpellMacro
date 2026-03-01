-- DualSpellMacro 1.8.3 (Retail)
-- Auto-detects spell targeting via C_Spell.IsSpellInRange workaround (TWW+)
-- Supports spells, items, and mounts
local ADDON = ...

DualSpellMacroDB = DualSpellMacroDB or {
  slot1 = nil,
  slot2 = nil,
  optDismount = true,
  optCleartarget = true,
  perCharacter = true,
  lastMacroName = nil,
}
local DB = DualSpellMacroDB

-- ========== Utilities ==========

local function dprint(msg)
  DEFAULT_CHAT_FRAME:AddMessage("|cff33ff99DualSpellMacro|r: " .. tostring(msg))
end

local function SafeClearCursor()
  if ClearCursor then ClearCursor() end
end

-- ========== Spell info helpers ==========

local function SpellInfoByID(spellID)
  if not spellID or spellID == 0 then return nil end
  local name, texture
  if C_Spell and C_Spell.GetSpellInfo then
    local info = C_Spell.GetSpellInfo(spellID)
    if info and info.name then
      name = info.name
      if C_Spell.GetSpellTexture then
        texture = C_Spell.GetSpellTexture(spellID)
      end
      return name, texture
    end
  end
  if GetSpellInfo then
    name = GetSpellInfo(spellID)
    if name then
      if GetSpellTexture then texture = GetSpellTexture(spellID) end
      return name, texture
    end
  end
  return nil
end

local function ItemInfoFromCursor(itemID, itemLink)
  local name, texture
  if GetItemInfoInstant then
    local _, _, _, _, icon = GetItemInfoInstant(itemID)
    texture = icon
  end
  if GetItemInfo then
    name = GetItemInfo(itemID)
  end
  if (not name or name == "") and type(itemLink) == "string" then
    local n = itemLink:match("%[(.-)%]")
    if n and n ~= "" then name = n end
  end
  if not name or name == "" then
    name = ("item:%s"):format(tostring(itemID))
  end
  return name, texture
end

-- ========== Spell targeting detection ==========
-- Detects: isHelpful, isHarmful, hasRange, maxRange
-- From these we derive the "targeting type":
--   "self"      = not helpful, not harmful, maxRange == 0  (Ice Block, etc.)
--   "notarget"  = not helpful, not harmful, has some range or is AoE ground target
--   "help"      = helpful only
--   "harm"      = harmful only
--   "helpHarm"  = both helpful and harmful (Purge/Dispel, etc.)

local function DetectSpellTargeting(spellName, spellID)
  if not spellName and not spellID then return nil end

  local isHelpful, isHarmful, hasRange, maxRange

  -- C_Spell.SpellHasRange / C_Spell.GetSpellInfo accept both spellID and name
  local identifier = spellID or spellName

  -- C_Spell.SpellHasRange (retail 11+)
  if C_Spell and C_Spell.SpellHasRange then
    hasRange = C_Spell.SpellHasRange(identifier) and true or false
  elseif SpellHasRange then
    hasRange = SpellHasRange(identifier) and true or false
  else
    hasRange = false
  end

  -- maxRange from C_Spell.GetSpellInfo or GetSpellInfo
  maxRange = 0
  if C_Spell and C_Spell.GetSpellInfo then
    local info = C_Spell.GetSpellInfo(identifier)
    if info and info.maxRange then
      maxRange = info.maxRange
    end
  elseif GetSpellInfo then
    local _, _, _, _, _, mr = GetSpellInfo(identifier)
    if mr then maxRange = mr end
  end

  -- Detect helpful/harmful
  -- Strategy:
  --   1) Try IsHelpfulSpell/IsHarmfulSpell (pre-TWW, may be nil in 11.0+)
  --   2) Fallback: C_Spell.IsSpellInRange(spell, "player")
  --      - Returns true/false (boolean) → spell can target allies (helpful)
  --      - Returns nil → spell cannot target allies
  --      If not helpful but hasRange or maxRange>0, assume harmful.

  isHelpful = false
  isHarmful = false

  local hasLegacyAPI = (IsHelpfulSpell ~= nil)

  if hasLegacyAPI then
    -- Pre-TWW path (IsHelpfulSpell/IsHarmfulSpell exist)
    local nameStr = spellName or ""
    if nameStr ~= "" then
      isHelpful = IsHelpfulSpell(nameStr) and true or false
      isHarmful = IsHarmfulSpell(nameStr) and true or false
    end
  else
    -- TWW+ path: IsHelpfulSpell/IsHarmfulSpell removed in 11.0
    -- Workaround: C_Spell.IsSpellInRange(spell, "player")
    --   non-nil (boolean) = can be cast on a friendly unit = helpful
    --   nil              = cannot target friendlies
    if C_Spell and C_Spell.IsSpellInRange then
      local rangeOnPlayer = C_Spell.IsSpellInRange(identifier, "player")
      if rangeOnPlayer ~= nil then
        -- Spell returned a boolean → it can target friendlies
        isHelpful = true
      else
        -- nil → cannot target friendlies; if it has range, assume harmful
        if hasRange or maxRange > 0 then
          isHarmful = true
        end
      end
    end
  end

  -- Derive targeting type
  local targeting
  if isHelpful and isHarmful then
    targeting = "helpHarm"
  elseif isHelpful then
    targeting = "help"
  elseif isHarmful then
    targeting = "harm"
  elseif maxRange > 0 or hasRange then
    targeting = "notarget" -- AoE / ground targeted / special
  else
    targeting = "self"
  end

  return {
    isHelpful = isHelpful,
    isHarmful = isHarmful,
    hasRange  = hasRange,
    maxRange  = maxRange,
    targeting = targeting,
  }
end

-- Human-readable label for UI display
local TARGETING_LABELS = {
  self     = "Self (sin target)",
  notarget = "AoE / sin target",
  help     = "Solo aliados",
  harm     = "Solo enemigos",
  helpHarm = "Aliados y enemigos",
  mount    = "Montura",
}

local function TargetingLabel(targeting)
  return TARGETING_LABELS[targeting] or "Desconocido"
end

-- ========== Mount detection helper ==========
-- Returns a mount data table if spellID belongs to a mount, nil otherwise.
-- Needed when a mount is dragged from the spellbook/action bar (ctype="spell"
-- instead of "mount"), so we can still classify it correctly.

local function CheckIfMount(spellID)
  if not spellID then return nil end
  if not (C_MountJournal and C_MountJournal.GetMountIDs) then return nil end
  local mountIDs = C_MountJournal.GetMountIDs()
  -- Pass 1: exact spellID match
  for _, mID in ipairs(mountIDs) do
    local mName, mSpellID, mIcon = C_MountJournal.GetMountInfoByID(mID)
    if mSpellID == spellID then
      return { kind="mount", name=mName, spellID=mSpellID, mountID=mID, texture=mIcon }
    end
  end
  -- Pass 2: case-insensitive name match (class abilities may have a different
  -- spellID in the spellbook than in the mount journal, and names can differ in
  -- capitalisation between the two sources)
  local spellName = SpellInfoByID(spellID)
  if spellName then
    local lower = spellName:lower()
    for _, mID in ipairs(mountIDs) do
      local mName, mSpellID, mIcon = C_MountJournal.GetMountInfoByID(mID)
      if mName and mName:lower() == lower then
        return { kind="mount", name=mName, spellID=mSpellID, mountID=mID, texture=mIcon }
      end
    end
  end
  -- Not found — print debug so the user can report the exact values
  dprint(("[debug] CheckIfMount: spellID="..tostring(spellID)
    .." nombre='"..tostring(spellName).."'"
    .." monturas_en_diario="..#mountIDs))
  return nil
end

-- ========== Cursor resolution ==========

local function ResolveFromCursor()
  if not GetCursorInfo then return nil end
  local ctype, a, b, c, d = GetCursorInfo()

  if ctype == "item" then
    local itemID, itemLink = a, b
    if not itemID then return { err = "No pude leer el itemID del cursor." } end
    local name, texture = ItemInfoFromCursor(itemID, itemLink)
    return { kind="item", name=name, itemID=itemID, itemLink=itemLink, texture=texture }
  end

  if ctype == "action" and GetActionInfo then
    local actionSlot = a
    local atype, id = GetActionInfo(actionSlot)
    if atype == "spell" and id then
      local mountData = CheckIfMount(id)
      if mountData then return mountData end
      local name, texture = SpellInfoByID(id)
      if name then return { kind="spell", name=name, spellID=id, texture=texture } end
      return { err=("No pude leer el hechizo desde action slot %s (spellID %s)"):format(tostring(actionSlot), tostring(id)) }
    elseif atype == "item" and id then
      local name, texture = ItemInfoFromCursor(id, select(2, GetItemInfo(id)))
      return { kind="item", name=name, itemID=id, itemLink=select(2, GetItemInfo(id)), texture=texture }
    else
      return { err=("Eso no es un hechizo/item (action slot %s, type %s)"):format(tostring(actionSlot), tostring(atype)) }
    end
  end

  if ctype == "spell" then
    if type(c) == "number" and c > 0 then
      local mountData = CheckIfMount(c)
      if mountData then return mountData end
      local name, texture = SpellInfoByID(c)
      if name then return { kind="spell", name=name, spellID=c, texture=texture } end
      return { err=("No pude leer el nombre del hechizo (spellID %s)"):format(tostring(c)) }
    end

    local raw, bookType = a, b
    if bookType and type(raw) == "number" and raw > 0 and GetSpellBookItemName then
      local sbName = GetSpellBookItemName(raw, bookType)
      if sbName then
        local texture = GetSpellBookItemTexture and GetSpellBookItemTexture(raw, bookType) or nil
        local realSpellID
        if GetSpellBookItemInfo then
          local _, sid = GetSpellBookItemInfo(raw, bookType)
          if sid and sid ~= 0 then realSpellID = sid end
        end
        if realSpellID then
          local mountData = CheckIfMount(realSpellID)
          if mountData then return mountData end
          local canonName, canonTex = SpellInfoByID(realSpellID)
          return { kind="spell", name=canonName or sbName, spellID=realSpellID, texture=canonTex or texture }
        end
        return { kind="spell", name=sbName, spellID=nil, texture=texture }
      end
    end

    if type(raw) == "number" and raw > 0 then
      local mountData = CheckIfMount(raw)
      if mountData then return mountData end
      local name, texture = SpellInfoByID(raw)
      if name then return { kind="spell", name=name, spellID=raw, texture=texture } end
    end

    return { err=("No pude resolver el hechizo del cursor: spell a=%s b=%s c=%s d=%s"):format(tostring(a), tostring(b), tostring(c), tostring(d)) }
  end

  -- Mount from the Mount Journal
  -- In TWW+ (11.0), GetCursorInfo() returns ("mount", mountID) where mountID
  -- is the C_MountJournal mount ID, NOT the spellID.
  if ctype == "mount" then
    local mountID = a
    -- First try: direct lookup by mountID (the correct approach for TWW+)
    if C_MountJournal and C_MountJournal.GetMountInfoByID then
      local mName, mSpellID, mIcon = C_MountJournal.GetMountInfoByID(mountID)
      if mName then
        return { kind="mount", name=mName, spellID=mSpellID, mountID=mountID, texture=mIcon }
      end
    end
    -- Fallback for older clients: mountActionID might be a spellID, search all mounts
    if C_MountJournal and C_MountJournal.GetMountIDs then
      local mountIDs = C_MountJournal.GetMountIDs()
      for _, mID in ipairs(mountIDs) do
        local mName, mSpellID, mIcon = C_MountJournal.GetMountInfoByID(mID)
        if mSpellID == mountID then
          return { kind="mount", name=mName, spellID=mSpellID, mountID=mID, texture=mIcon }
        end
      end
    end
    -- Last resort: try C_Spell
    local mountName, mountTexture
    if C_Spell and C_Spell.GetSpellInfo then
      local info = C_Spell.GetSpellInfo(mountID)
      if info then mountName = info.name end
      if C_Spell.GetSpellTexture then mountTexture = C_Spell.GetSpellTexture(mountID) end
    end
    if mountName then
      return { kind="mount", name=mountName, spellID=mountID, mountID=nil, texture=mountTexture }
    end
    return { err=("No pude resolver la montura (mountID=%s)"):format(tostring(mountID)) }
  end

  return { err=("Tipo de cursor no soportado: %s"):format(tostring(ctype)) }
end

-- ========== Macro name (<=16 chars) ==========

local function Acronym(name)
  if not name or name == "" then return "X" end
  local out = {}
  for word in name:gmatch("[0-9%aÀ-ÿ]+") do
    out[#out+1] = word:sub(1,1):upper()
  end
  if #out == 0 then return "X" end
  return table.concat(out, "")
end

local function Trunc(s, n)
  if #s <= n then return s end
  return s:sub(1, n)
end

local function GetMacroCounts()
  if not GetNumMacros then return 0, 0 end
  return GetNumMacros()
end

local MAX_ACCOUNT_MACROS = 120

local function FindMacroIndexInScope(name, perChar)
  if not GetMacroInfo then return nil end
  local numGlobal, numChar = GetMacroCounts()
  local startIdx, endIdx
  if perChar then
    -- Per-character macros are ALWAYS slots 121..120+numChar
    startIdx = MAX_ACCOUNT_MACROS + 1
    endIdx = MAX_ACCOUNT_MACROS + numChar
  else
    startIdx = 1
    endIdx = numGlobal
  end
  for i = startIdx, endIdx do
    local mname = GetMacroInfo(i)
    if mname == name then return i end
  end
  return nil
end

local function MakeMacroName(slot1, slot2)
  local base = Trunc(Acronym(slot1.name) .. "-" .. Acronym(slot2.name), 16)
  return base
end

-- Find if a macro with this base name (or numbered variant) already exists
local function FindExistingMacroForName(baseName, perChar)
  -- Check exact name first
  local idx = FindMacroIndexInScope(baseName, perChar)
  if idx then return idx, baseName end
  -- Check numbered variants
  for suffix = 1, 99 do
    local suf = tostring(suffix)
    local name = Trunc(baseName, 16 - #suf) .. suf
    idx = FindMacroIndexInScope(name, perChar)
    if idx then return idx, name end
  end
  return nil, nil
end

-- Generate a unique macro name (appending numbers if needed)
local function MakeUniqueMacroName(baseName, perChar)
  local name = baseName
  local suffix = 1
  while FindMacroIndexInScope(name, perChar) and suffix < 100 do
    local suf = tostring(suffix)
    name = Trunc(baseName, 16 - #suf) .. suf
    suffix = suffix + 1
  end
  return name
end

-- ========== Smart macro builder ==========

-- WoW macro syntax rules:
--   /cast [cond1][cond2]Spell1;[cond3]Spell2;Spell2
-- - Multiple conditions for the SAME spell concatenated WITHOUT ; between them.
-- - Different spells separated BY ;
-- - When switching command (/cast ↔ /use), put the new command after ; explicitly:
--     /use [mod:shift]Potion;/cast [@mouseover,harm,nodead][harm,nodead]Spell;Spell
--
-- Shift assignment rule:
--   Shift = healing / support / help spell. Always.
--   No mod = offensive / harm / default spell.
--   If both same type (ambiguous): slot1 = no mod, slot2 = shift.

local function castSegment(condsList, spellName)
  return table.concat(condsList, "") .. spellName
end

local function BuildMacro(slot1, slot2)
  local lines = {}
  lines[#lines+1] = "#showtooltip"

  local cmd1 = (slot1.kind == "item") and "/use" or "/cast"
  local cmd2 = (slot2.kind == "item") and "/use" or "/cast"
  local n1 = slot1.name
  local n2 = slot2.name

  local t1 = slot1.targetInfo or {}
  local t2 = slot2.targetInfo or {}
  local tgt1 = t1.targeting or "unknown"
  local tgt2 = t2.targeting or "unknown"

  local isMount1 = (tgt1 == "mount")
  local isMount2 = (tgt2 == "mount")

  -- Class mount abilities (e.g. Divine Steed) have no target and are detected as
  -- targeting="self". When paired with a confirmed mount, treat them as mounts.
  if isMount1 and tgt2 == "self" then isMount2 = true end
  if isMount2 and tgt1 == "self" then isMount1 = true end

  -- ---------------------------------------------------------------
  -- MOUNT COMBOS
  -- ---------------------------------------------------------------
  if isMount1 and isMount2 then
    -- Class mount abilities (e.g. Divine Steed) are dragged from the spellbook,
    -- so their slot has mountID=nil (never found in C_MountJournal).
    -- Always put the class ability in [combat][mod:shift][indoors] (works indoors/combat);
    -- put the journal mount in [nocombat,nomounted,outdoors].
    local first, second = n1, n2
    local s1HasMountID = (slot1.mountID ~= nil)
    local s2HasMountID = (slot2.mountID ~= nil)
    if s1HasMountID and not s2HasMountID then
      -- slot2 is the class ability → put it first
      first, second = n2, n1
    elseif tgt2 == "self" and tgt1 ~= "self" then
      -- fallback: targeting heuristic (for fresh drops where mountID may not differ)
      first, second = n2, n1
    end
    if DB.optDismount then lines[#lines+1] = "/dismount [mounted]" end
    lines[#lines+1] = ("/cast [combat][mod:shift][indoors] %s"):format(first)
    lines[#lines+1] = ("/cast [nocombat,nomounted,outdoors] %s"):format(second)
    return table.concat(lines, "\n")

  elseif isMount1 or isMount2 then
    local mountName = isMount1 and n1 or n2
    local spellSlot = isMount1 and slot2 or slot1
    local spellName = isMount1 and n2 or n1
    local spellCmd  = (spellSlot.kind == "item") and "/use" or "/cast"

    if DB.optDismount then
      lines[#lines+1] = "/dismount [mounted]"
    end

    local st = spellSlot.targetInfo or {}
    local stgt = st.targeting or "unknown"

    lines[#lines+1] = ("/cast [nocombat,nomounted,outdoors,nomod:shift] %s"):format(mountName)

    if stgt == "help" or stgt == "helpHarm" then
      local segs = {
        castSegment({"[mod:shift,@player]"}, spellName),
        castSegment({"[@mouseover,help,nodead]", "[help,nodead]"}, spellName),
      }
      lines[#lines+1] = spellCmd .. " " .. table.concat(segs, ";")
    elseif stgt == "harm" then
      if DB.optCleartarget then
        lines[#lines+1] = "/cleartarget [noharm][dead]"
      end
      local segs = {
        castSegment({"[@mouseover,harm,nodead]", "[harm,nodead]"}, spellName),
        spellName,
      }
      lines[#lines+1] = spellCmd .. " " .. table.concat(segs, ";")
    else
      lines[#lines+1] = spellCmd .. " " .. spellName
    end

    return table.concat(lines, "\n")
  end

  -- ---------------------------------------------------------------
  -- NON-MOUNT: prefix lines
  -- ---------------------------------------------------------------
  if DB.optDismount then
    lines[#lines+1] = "/dismount [mounted]"
  end
  -- /cleartarget only makes sense when at least one spell can harm (clearing a friendly
  -- target before a harm spell). For help+help or self+self it would break the macro.
  local anyHarm = (tgt1 == "harm" or tgt1 == "helpHarm" or tgt2 == "harm" or tgt2 == "helpHarm")
  if DB.optCleartarget and anyHarm then
    lines[#lines+1] = "/cleartarget [noharm][dead]"
  end

  -- ---------------------------------------------------------------
  -- Determine which slot is "shift" (heal/support) and which is "normal" (harm/default)
  -- ---------------------------------------------------------------
  local canHelp1 = (tgt1 == "help" or tgt1 == "helpHarm")
  local canHarm1 = (tgt1 == "harm" or tgt1 == "helpHarm")
  local isSelf1  = (tgt1 == "self")

  local canHelp2 = (tgt2 == "help" or tgt2 == "helpHarm")
  local canHarm2 = (tgt2 == "harm" or tgt2 == "helpHarm")
  local isSelf2  = (tgt2 == "self")

  -- Decide: shiftSlot = the one that goes on shift, normalSlot = the other.
  -- Rules (in priority order):
  --   1. If one is help and the other is not → help goes to shift (healing/support).
  --   2. If one is harm and the other is not (self/unknown/item) → the non-harm goes to shift
  --      (items/self/unknown are likely support/utility, harm is the offensive default).
  --   3. If both are the same type → slot1 = normal (no mod), slot2 = shift.
  local shiftIdx, normalIdx
  if canHelp1 and not canHelp2 then
    shiftIdx, normalIdx = 1, 2
  elseif canHelp2 and not canHelp1 then
    shiftIdx, normalIdx = 2, 1
  elseif canHarm2 and not canHarm1 then
    -- slot2 is harm, slot1 is not → slot1 (non-harm) goes to shift
    shiftIdx, normalIdx = 1, 2
  elseif canHarm1 and not canHarm2 then
    -- slot1 is harm, slot2 is not → slot2 (non-harm) goes to shift
    shiftIdx, normalIdx = 2, 1
  else
    -- Both same type or both unknown: slot1 = normal, slot2 = shift
    shiftIdx, normalIdx = 2, 1
  end

  local shiftSlot  = (shiftIdx == 1) and slot1 or slot2
  local normalSlot = (normalIdx == 1) and slot1 or slot2
  local shiftCmd   = (shiftIdx == 1) and cmd1 or cmd2
  local normalCmd  = (normalIdx == 1) and cmd1 or cmd2
  local shiftName  = (shiftIdx == 1) and n1 or n2
  local normalName = (normalIdx == 1) and n1 or n2
  local shiftTgt   = (shiftIdx == 1) and tgt1 or tgt2
  local normalTgt  = (normalIdx == 1) and tgt1 or tgt2

  local shiftCanHelp = (shiftTgt == "help" or shiftTgt == "helpHarm")
  local shiftCanHarm = (shiftTgt == "harm" or shiftTgt == "helpHarm")
  local shiftIsSelf  = (shiftTgt == "self")

  local normalCanHelp = (normalTgt == "help" or normalTgt == "helpHarm")
  local normalCanHarm = (normalTgt == "harm" or normalTgt == "helpHarm")
  local normalIsSelf  = (normalTgt == "self")

  -- ---------------------------------------------------------------
  -- Build segments: shift segments first, then normal segments.
  -- All go in one /cast line. When command changes, prepend it after ;
  -- ---------------------------------------------------------------

  -- The line starts with shiftCmd
  local primaryCmd = shiftCmd
  local allSegments = {}

  -- Helper: add a segment, prepending the command if it differs from primaryCmd
  local function addSeg(cmd, seg, forceCmd)
    if forceCmd or (cmd ~= primaryCmd and #allSegments > 0) then
      -- Need to switch command: only prepend on the FIRST segment of this group
      allSegments[#allSegments+1] = cmd .. " " .. seg
    else
      allSegments[#allSegments+1] = seg
    end
  end

  -- Track if we already prepended the normalCmd (only do it once)
  local normalCmdPrepended = false

  -- ---- Shift segments (the heal/support slot) ----
  if shiftCanHelp then
    -- Help spell on shift: @player with shift, then mouseover+target help
    addSeg(shiftCmd, castSegment({"[mod:shift,@player]"}, shiftName))
    addSeg(shiftCmd, castSegment({"[@mouseover,help,nodead]", "[help,nodead]"}, shiftName))
  elseif shiftCanHarm then
    -- Harm on shift (both-harm case)
    addSeg(shiftCmd, castSegment({"[mod:shift,@mouseover,harm,nodead]", "[mod:shift,harm,nodead]", "[mod:shift]"}, shiftName))
  elseif shiftIsSelf then
    addSeg(shiftCmd, castSegment({"[mod:shift]"}, shiftName))
  elseif shiftSlot.kind == "spell" then
    -- Unknown targeting for a spell on shift: assume help as safe fallback
    addSeg(shiftCmd, castSegment({"[mod:shift,@player]"}, shiftName))
    addSeg(shiftCmd, castSegment({"[@mouseover,help,nodead]", "[help,nodead]"}, shiftName))
  else
    -- Item without targeting: just shift
    addSeg(shiftCmd, castSegment({"[mod:shift]"}, shiftName))
  end

  -- ---- Normal segments (the offensive/default slot) ----
  -- If command changes, the first segment of this group gets the new command prepended
  local function addNormalSeg(seg)
    if not normalCmdPrepended and normalCmd ~= primaryCmd then
      allSegments[#allSegments+1] = normalCmd .. " " .. seg
      normalCmdPrepended = true
    else
      allSegments[#allSegments+1] = seg
    end
  end

  if normalCanHarm then
    addNormalSeg(castSegment({"[@mouseover,harm,nodead]", "[harm,nodead]"}, normalName))
    addNormalSeg(normalName)
  elseif normalCanHelp then
    -- Both help case: normal without shift
    addNormalSeg(castSegment({"[@mouseover,help,nodead]", "[help,nodead]"}, normalName))
    addNormalSeg(castSegment({"[@player]"}, normalName))
  elseif normalIsSelf then
    addNormalSeg(normalName)
  elseif normalSlot.kind == "spell" then
    -- Unknown targeting for a spell: assume harm as safe fallback
    -- (if the spell can't target enemies, WoW just falls through to the bare name)
    addNormalSeg(castSegment({"[@mouseover,harm,nodead]", "[harm,nodead]"}, normalName))
    addNormalSeg(normalName)
  else
    -- Item or truly unknown: just the name
    addNormalSeg(normalName)
  end

  lines[#lines+1] = primaryCmd .. " " .. table.concat(allSegments, ";")

  return table.concat(lines, "\n")
end

-- ========== Macro creation ==========

local function CreateOrUpdateMacro(name, icon, body, perChar)
  local idx = FindMacroIndexInScope(name, perChar)
  if idx then
    EditMacro(idx, name, icon, body)
    return idx, "updated"
  end

  local created = CreateMacro(name, icon, body, perChar and true or false)
  if not created then
    return nil, "failed"
  end
  return created, "created"
end

-- ========== UI ==========

local frame = CreateFrame("Frame", "DualSpellMacroFrame", UIParent, "BackdropTemplate")
frame:SetSize(400, 420)
frame:SetPoint("CENTER")
frame:SetFrameStrata("DIALOG")
frame:SetMovable(true)
frame:EnableMouse(true)
frame:RegisterForDrag("LeftButton")
frame:SetScript("OnDragStart", frame.StartMoving)
frame:SetScript("OnDragStop", frame.StopMovingOrSizing)

frame:SetBackdrop({
  bgFile="Interface/Tooltips/UI-Tooltip-Background",
  edgeFile="Interface/Tooltips/UI-Tooltip-Border",
  tile=true, tileSize=16, edgeSize=16,
  insets={left=4,right=4,top=4,bottom=4}
})
frame:SetBackdropColor(0,0,0,0.9)
frame:Hide()

local title = frame:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
title:SetPoint("TOP", 0, -12)
title:SetText("DualSpellMacro")

local subtitle = frame:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
subtitle:SetPoint("TOP", 0, -36)
subtitle:SetText("Arrastra 2 hechizos o items y crea la macro")

local hint = frame:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
hint:SetPoint("TOP", 0, -52)
hint:SetText("Click derecho en una casilla: limpiar")

-- ---- Slot creation helper ----

local function CreateSlot(parent, labelText, y)
  local label = parent:CreateFontString(nil, "OVERLAY", "GameFontNormal")
  label:SetPoint("TOPLEFT", 18, y)
  label:SetText(labelText)

  local btn = CreateFrame("Button", nil, parent, "BackdropTemplate")
  btn:SetSize(52, 52)
  btn:SetPoint("TOPLEFT", 18, y - 18)
  btn:SetBackdrop({
    bgFile="Interface/Buttons/WHITE8x8",
    edgeFile="Interface/Tooltips/UI-Tooltip-Border",
    tile=false, edgeSize=14,
    insets={left=2,right=2,top=2,bottom=2}
  })
  btn:SetBackdropColor(0.12,0.12,0.12,1)

  local icon = btn:CreateTexture(nil, "ARTWORK")
  icon:SetAllPoints()
  icon:SetTexCoord(0.08,0.92,0.08,0.92)

  local nameText = parent:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
  nameText:SetPoint("LEFT", btn, "RIGHT", 12, 6)
  nameText:SetJustifyH("LEFT")
  nameText:SetWidth(300)
  nameText:SetText("|cff888888(sin asignar)|r")

  local detailText = parent:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
  detailText:SetPoint("LEFT", btn, "RIGHT", 12, -10)
  detailText:SetJustifyH("LEFT")
  detailText:SetWidth(300)
  detailText:SetText("")

  btn:RegisterForClicks("LeftButtonUp", "RightButtonUp")
  return btn, icon, nameText, detailText
end

local slot1Btn, slot1Icon, slot1NameText, slot1DetailText = CreateSlot(frame, "Slot 1:", -72)
local slot2Btn, slot2Icon, slot2NameText, slot2DetailText = CreateSlot(frame, "Slot 2:", -150)

-- ---- Checkboxes ----

local dismountCheck = CreateFrame("CheckButton", nil, frame, "UICheckButtonTemplate")
dismountCheck:SetPoint("TOPLEFT", 18, -228)
dismountCheck.Text:SetText("/dismount [mounted]")
dismountCheck:SetChecked(DB.optDismount and true or false)

local cleartargetCheck = CreateFrame("CheckButton", nil, frame, "UICheckButtonTemplate")
cleartargetCheck:SetPoint("TOPLEFT", 18, -254)
cleartargetCheck.Text:SetText("/cleartarget [noharm][dead]")
cleartargetCheck:SetChecked(DB.optCleartarget and true or false)

local perCharCheck = CreateFrame("CheckButton", nil, frame, "UICheckButtonTemplate")
perCharCheck:SetPoint("TOPLEFT", 18, -280)
perCharCheck.Text:SetText("Macro de personaje (si no, global)")
perCharCheck:SetChecked(DB.perCharacter and true or false)

-- ---- Buttons ----

local createBtn = CreateFrame("Button", nil, frame, "UIPanelButtonTemplate")
createBtn:SetSize(160, 30)
createBtn:SetPoint("BOTTOMRIGHT", -18, 18)
createBtn:SetText("Crear macro")

-- Macro drag button
local macroBoxLabel = frame:CreateFontString(nil, "OVERLAY", "GameFontNormal")
macroBoxLabel:SetPoint("BOTTOMLEFT", 18, 64)
macroBoxLabel:SetText("Macro creada (arrastra a la barra):")

local macroBtn = CreateFrame("Button", nil, frame, "BackdropTemplate")
macroBtn:SetSize(44, 44)
macroBtn:SetPoint("BOTTOMLEFT", 18, 18)
macroBtn:SetBackdrop({
  bgFile="Interface/Buttons/WHITE8x8",
  edgeFile="Interface/Tooltips/UI-Tooltip-Border",
  tile=false, edgeSize=14,
  insets={left=2,right=2,top=2,bottom=2}
})
macroBtn:SetBackdropColor(0.08,0.08,0.08,1)

local macroIcon = macroBtn:CreateTexture(nil, "ARTWORK")
macroIcon:SetAllPoints()
macroIcon:SetTexCoord(0.08,0.92,0.08,0.92)

local macroNameText = frame:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
macroNameText:SetPoint("LEFT", macroBtn, "RIGHT", 10, 0)
macroNameText:SetJustifyH("LEFT")
macroNameText:SetWidth(280)
macroNameText:SetText("|cff888888(ninguna)|r")

macroBtn:RegisterForDrag("LeftButton")
macroBtn:SetScript("OnDragStart", function()
  if not DB.lastMacroName or DB.lastMacroName == "" then
    dprint("Aún no has creado ninguna macro.")
    return
  end
  local idx = GetMacroIndexByName and GetMacroIndexByName(DB.lastMacroName) or 0
  if idx and idx > 0 and PickupMacro then
    PickupMacro(idx)
  else
    dprint("No encuentro la macro para arrastrar (¿la borraste?).")
  end
end)

macroBtn:SetScript("OnEnter", function()
  if DB.lastMacroName and DB.lastMacroName ~= "" and GameTooltip then
    GameTooltip:SetOwner(macroBtn, "ANCHOR_RIGHT")
    GameTooltip:SetText(DB.lastMacroName)
    GameTooltip:Show()
  end
end)
macroBtn:SetScript("OnLeave", function()
  if GameTooltip then GameTooltip:Hide() end
end)

local closeBtn = CreateFrame("Button", nil, frame, "UIPanelCloseButton")
closeBtn:SetPoint("TOPRIGHT", 2, 2)

-- ========== Slot management ==========

local function FormatSlotDetail(data)
  if not data or not data.targetInfo then return "" end
  local ti = data.targetInfo
  local parts = {}
  parts[#parts+1] = "|cffaaaaaa" .. TargetingLabel(ti.targeting) .. "|r"

  local flags = {}
  if ti.isHelpful then flags[#flags+1] = "|cff00ff00help|r" end
  if ti.isHarmful then flags[#flags+1] = "|cffff4444harm|r" end
  if ti.hasRange  then flags[#flags+1] = "range" end
  flags[#flags+1] = ("maxR=%d"):format(ti.maxRange or 0)

  parts[#parts+1] = "|cff666666[" .. table.concat(flags, " ") .. "]|r"
  return table.concat(parts, "  ")
end

local function ClearSlot(n)
  if n == 1 then
    DB.slot1 = nil
    slot1NameText:SetText("|cff888888(sin asignar)|r")
    slot1Icon:SetTexture(nil)
    slot1DetailText:SetText("")
  else
    DB.slot2 = nil
    slot2NameText:SetText("|cff888888(sin asignar)|r")
    slot2Icon:SetTexture(nil)
    slot2DetailText:SetText("")
  end
end

local function SetSlot(n, data)
  -- Detect targeting for spells
  if data.kind == "spell" then
    data.targetInfo = DetectSpellTargeting(data.name, data.spellID)
    if data.targetInfo then
      dprint(("Slot %d: %s → %s (help=%s harm=%s range=%s maxR=%d)"):format(
        n, data.name,
        data.targetInfo.targeting,
        tostring(data.targetInfo.isHelpful),
        tostring(data.targetInfo.isHarmful),
        tostring(data.targetInfo.hasRange),
        data.targetInfo.maxRange or 0
      ))
    end
  elseif data.kind == "mount" then
    -- Mounts are always "mount" targeting
    data.targetInfo = {
      isHelpful = false,
      isHarmful = false,
      hasRange  = false,
      maxRange  = 0,
      targeting = "mount",
    }
    dprint(("Slot %d: %s → montura"):format(n, data.name))
  else
    -- Items: no targeting detection (yet)
    data.targetInfo = nil
  end

  if n == 1 then
    DB.slot1 = data
    slot1NameText:SetText(("%s |cff888888(%s)|r"):format(data.name, data.kind))
    slot1Icon:SetTexture(data.texture or nil)
    slot1DetailText:SetText(FormatSlotDetail(data))
  else
    DB.slot2 = data
    slot2NameText:SetText(("%s |cff888888(%s)|r"):format(data.name, data.kind))
    slot2Icon:SetTexture(data.texture or nil)
    slot2DetailText:SetText(FormatSlotDetail(data))
  end
end

local function SlotOnClick(n, button)
  if button == "RightButton" then ClearSlot(n) end
end

local function SlotOnReceiveDrag(n)
  local data = ResolveFromCursor()
  SafeClearCursor()
  if not data then return end
  if data.err then dprint(data.err) return end
  SetSlot(n, data)
end

slot1Btn:SetScript("OnClick", function(_, button) SlotOnClick(1, button) end)
slot1Btn:SetScript("OnReceiveDrag", function() SlotOnReceiveDrag(1) end)
slot2Btn:SetScript("OnClick", function(_, button) SlotOnClick(2, button) end)
slot2Btn:SetScript("OnReceiveDrag", function() SlotOnReceiveDrag(2) end)

-- ========== Refresh ==========

local function RefreshMacroBox()
  if DB.lastMacroName and DB.lastMacroName ~= "" then
    macroNameText:SetText(DB.lastMacroName)
    local idx = GetMacroIndexByName and GetMacroIndexByName(DB.lastMacroName) or 0
    if idx and idx > 0 and GetMacroInfo then
      local _, icon = GetMacroInfo(idx)
      if icon and icon ~= "" then
        macroIcon:SetTexture(icon)
      else
        macroIcon:SetTexture("INV_Misc_QuestionMark")
      end
    else
      macroIcon:SetTexture("INV_Misc_QuestionMark")
    end
  else
    macroNameText:SetText("|cff888888(ninguna)|r")
    macroIcon:SetTexture(nil)
  end
end

local function RefreshUI()
  dismountCheck:SetChecked(DB.optDismount and true or false)
  cleartargetCheck:SetChecked(DB.optCleartarget and true or false)
  perCharCheck:SetChecked(DB.perCharacter and true or false)

  if DB.slot1 and DB.slot1.name then
    slot1NameText:SetText(("%s |cff888888(%s)|r"):format(DB.slot1.name, DB.slot1.kind or "?"))
    slot1Icon:SetTexture(DB.slot1.texture or nil)
    slot1DetailText:SetText(FormatSlotDetail(DB.slot1))
  else
    ClearSlot(1)
  end

  if DB.slot2 and DB.slot2.name then
    slot2NameText:SetText(("%s |cff888888(%s)|r"):format(DB.slot2.name, DB.slot2.kind or "?"))
    slot2Icon:SetTexture(DB.slot2.texture or nil)
    slot2DetailText:SetText(FormatSlotDetail(DB.slot2))
  else
    ClearSlot(2)
  end

  RefreshMacroBox()
end

-- ========== Checkbox handlers ==========

dismountCheck:SetScript("OnClick", function(self) DB.optDismount = self:GetChecked() and true or false end)
cleartargetCheck:SetScript("OnClick", function(self) DB.optCleartarget = self:GetChecked() and true or false end)
perCharCheck:SetScript("OnClick", function(self) DB.perCharacter = self:GetChecked() and true or false end)

-- ========== Create button ==========

-- ========== Confirmation dialog for duplicate macros ==========

local confirmFrame = CreateFrame("Frame", "DualSpellMacroConfirmFrame", UIParent, "BackdropTemplate")
confirmFrame:SetSize(340, 130)
confirmFrame:SetPoint("CENTER", 0, 80)
confirmFrame:SetFrameStrata("FULLSCREEN_DIALOG")
confirmFrame:SetBackdrop({
  bgFile="Interface/Tooltips/UI-Tooltip-Background",
  edgeFile="Interface/Tooltips/UI-Tooltip-Border",
  tile=true, tileSize=16, edgeSize=16,
  insets={left=4,right=4,top=4,bottom=4}
})
confirmFrame:SetBackdropColor(0.1,0.05,0.05,0.95)
confirmFrame:Hide()

local confirmText = confirmFrame:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
confirmText:SetPoint("TOP", 0, -14)
confirmText:SetWidth(310)
confirmText:SetJustifyH("CENTER")

local replaceBtn = CreateFrame("Button", nil, confirmFrame, "UIPanelButtonTemplate")
replaceBtn:SetSize(140, 26)
replaceBtn:SetPoint("BOTTOMLEFT", 14, 12)
replaceBtn:SetText("Sustituir existente")

local newBtn = CreateFrame("Button", nil, confirmFrame, "UIPanelButtonTemplate")
newBtn:SetSize(140, 26)
newBtn:SetPoint("BOTTOMRIGHT", -14, 12)
newBtn:SetText("Crear nueva")

local cancelConfirmBtn = CreateFrame("Button", nil, confirmFrame, "UIPanelCloseButton")
cancelConfirmBtn:SetPoint("TOPRIGHT", 2, 2)

-- Pending state for the confirmation dialog
local pendingConfirm = {}

local function DoCreateMacro(macroName, icon, body, perChar)
  local idx, what = CreateOrUpdateMacro(macroName, icon, body, perChar)
  if idx then
    DB.lastMacroName = macroName
    RefreshMacroBox()
    dprint(("Macro %s: %s"):format(what, macroName))
    dprint("Arrastra la macro desde el icono de abajo a tu barra.")
  else
    dprint("No se pudo crear/editar la macro (¿límite de macros?).")
  end
end

replaceBtn:SetScript("OnClick", function()
  confirmFrame:Hide()
  if pendingConfirm.existingName then
    -- Update the existing macro
    local idx = FindMacroIndexInScope(pendingConfirm.existingName, pendingConfirm.perChar)
    if idx then
      EditMacro(idx, pendingConfirm.existingName, pendingConfirm.icon, pendingConfirm.body)
      DB.lastMacroName = pendingConfirm.existingName
      RefreshMacroBox()
      dprint(("Macro sustituida: %s"):format(pendingConfirm.existingName))
      dprint("Arrastra la macro desde el icono de abajo a tu barra.")
    else
      dprint("No encontré la macro existente para sustituir.")
    end
  end
end)

newBtn:SetScript("OnClick", function()
  confirmFrame:Hide()
  if pendingConfirm.baseName then
    local uniqueName = MakeUniqueMacroName(pendingConfirm.baseName, pendingConfirm.perChar)
    DoCreateMacro(uniqueName, pendingConfirm.icon, pendingConfirm.body, pendingConfirm.perChar)
  end
end)

createBtn:SetScript("OnClick", function()
  if not (DB.slot1 and DB.slot1.name) then dprint("Falta el slot 1.") return end
  if not (DB.slot2 and DB.slot2.name) then dprint("Falta el slot 2.") return end

  -- Warn if both spells have the same targeting type
  local t1 = DB.slot1.targetInfo and DB.slot1.targetInfo.targeting or "unknown"
  local t2 = DB.slot2.targetInfo and DB.slot2.targetInfo.targeting or "unknown"
  if t1 == t2 and t1 ~= "unknown" then
    dprint("|cffFFFF00Aviso:|r ambos hechizos son del mismo tipo (" .. TargetingLabel(t1) .. "). Se usará Shift como modificador para Slot 1.")
  end

  local baseName = MakeMacroName(DB.slot1, DB.slot2)
  local icon = "INV_Misc_QuestionMark"
  local body = BuildMacro(DB.slot1, DB.slot2)

  -- Print the macro body to chat for debugging
  dprint("--- Macro generada ---")
  for line in body:gmatch("[^\n]+") do
    dprint("  " .. line)
  end
  dprint(("--- Fin (%d caracteres) ---"):format(#body))

  -- Validate WoW's 255 character limit for macro body
  local MAX_MACRO_CHARS = 255
  if #body > MAX_MACRO_CHARS then
    dprint("|cffFF4444Error:|r La macro generada tiene " .. #body .. " caracteres (máximo " .. MAX_MACRO_CHARS .. ").")
    dprint("|cffFF4444Los nombres de los hechizos son demasiado largos para esta combinación.|r")
    return
  end

  -- Check if a macro with the same base name already exists
  local existingIdx, existingName = FindExistingMacroForName(baseName, DB.perCharacter)
  if existingIdx then
    -- Show confirmation dialog
    confirmText:SetText(("Ya existe la macro |cffFFFF00%s|r.\n¿Sustituir la existente o crear una nueva?"):format(existingName))
    pendingConfirm = {
      baseName = baseName,
      existingName = existingName,
      icon = icon,
      body = body,
      perChar = DB.perCharacter,
    }
    confirmFrame:Show()
  else
    -- No conflict, create directly
    DoCreateMacro(baseName, icon, body, DB.perCharacter)
  end
end)

-- ========== Slash command ==========

SLASH_DUALSPELLMACRO1 = "/dsm"
SlashCmdList["DUALSPELLMACRO"] = function()
  if frame:IsShown() then frame:Hide() else RefreshUI(); frame:Show() end
end

-- ========== Addon loaded ==========

local function migrateSlotToMount(slot)
  if not (slot and slot.kind == "spell" and slot.spellID) then return end
  local m = CheckIfMount(slot.spellID)
  if m then
    slot.kind    = "mount"
    slot.name    = m.name
    slot.mountID = m.mountID
    slot.texture = m.texture or slot.texture
    slot.targetInfo = { isHelpful=false, isHarmful=false, hasRange=false, maxRange=0, targeting="mount" }
  end
end

local ev = CreateFrame("Frame")
ev:RegisterEvent("ADDON_LOADED")
ev:RegisterEvent("PLAYER_LOGIN")
ev:SetScript("OnEvent", function(self, event, addonName)
  if event == "ADDON_LOADED" and addonName == "DualSpellMacro" then
    DualSpellMacroDB = DualSpellMacroDB or DB
    DB = DualSpellMacroDB
    -- Migration: add new DB fields if missing
    if DB.optDismount == nil then DB.optDismount = true end
    if DB.optCleartarget == nil then DB.optCleartarget = true end
    -- Remove old field
    DB.allowAlly = nil
    RefreshUI()
  elseif event == "PLAYER_LOGIN" then
    -- Mount migration runs at PLAYER_LOGIN so C_MountJournal is fully loaded
    migrateSlotToMount(DB.slot1)
    migrateSlotToMount(DB.slot2)
    -- Heuristic: class mount abilities show as "self" targeting; reclassify when
    -- paired with a confirmed mount so the slot display is also correct
    local s1, s2 = DB.slot1, DB.slot2
    if s1 and s2 then
      local t1 = s1.targetInfo and s1.targetInfo.targeting
      local t2 = s2.targetInfo and s2.targetInfo.targeting
      -- Only change kind → "mount"; keep targeting as "self" so BuildMacro
      -- can still detect the class ability and place it in the correct slot.
      if s1.kind == "mount" and s2.kind == "spell" and t2 == "self" then
        s2.kind = "mount"
      elseif s2.kind == "mount" and s1.kind == "spell" and t1 == "self" then
        s1.kind = "mount"
      end
    end
    RefreshUI()
    self:UnregisterEvent("PLAYER_LOGIN")
  end
end)
