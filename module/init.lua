--[[
  Ally Support

  The game already lets an AI ally help a human: it sends goods when the player asks (if it has
  enough left over by its AIC rule MinimumGoodsRequiredAfterTrade), and it sends its attack
  troops to the player's keep when asked for help (if it is not nervous itself and has at least
  AttForceSupportAllyThreshold attack troops). Between AI allies none of this happens:

  * An AI short of goods it cannot buy calls requestGoods, which writes the request into the
    request slot of every teammate (PlayerData.requestedGoodsArray1Unk[requester] = resource,
    ...Array2Unk[requester] = amount). Only a human ever answers it, so the slots of AI
    teammates fill up and stay full.
  * A nervous AI (enemies near its keep, PlayerData.isNotNervousByEnemyTroopValue = 1, the name
    is the wrong way round) only asks the human player for help.

  This module runs once per AI player per AI cycle, right before the AI's food purchase plan
  (setFoodBuyPlan, the third call in updateAIBehaviour's per player block), and:

  1. Goods (see 2b for how an AI's request reaches AI allies at all): answers the requests in
     that AI's slots from AI allies with the same AIC test the
     game uses for the player (isResourceLargerOrEqualThanMinimumGoodsRequiredAfterTrade) and the
     same transfer (processResourceGain / processResourceLoss). A request is cleared either way,
     and once one ally has sent the goods the same request is cleared from the other AI allies.
     A request that can't be filled is denied the way the player's deny button does it (slot
     emptied), and all AI allies' slots are settled on every AI cycle, so the asker can ask
     again right away.
     Statistics (goods sent / received by value) are added as the game adds them. A weak ally
     (aiStrengthFeeling 1) gets up to half of what it asked for if the giver can spare that by
     going down to half its trade minimum.
  2. Gold: a lord asked for goods that holds more than its gold line also sends the asker a
     share of the gold above that line. The line is a flat setting (1000 by default): the gold a
     giver keeps to go on recruiting for its own next attack.
  2b. Asking: the game's requestGoods only reaches human allies, so a lord that wants goods it
     cannot afford offers the request to its AI allies directly (by the game's request rules),
     and asks for the gold it is still short - AI allies directly (they send it if they stay
     above their gold line, see 2; a weak ally up to half, going down to half the line), human
     allies through requestGoods with resource 15, which their ally screen shows and answers.
  2c. Sharing that helps (each a setting; a game log showed allies passing the same 90 stone
     back and forth every second or two):
     - No ping-pong: a filled request clears the asker's resourcesToAcquire entry (as a purchase
       does), a lord never gives a good it wants itself, nor one it got from an ally in the last
       REGIFT_MONTHS.
     - Only what helps: just what the asker wants (the game asks double), never more than it
       can store (AIC Max* + MaxResourceVariance, else sellExcessGoods sells it at a loss),
       weapons and food first, building materials only while the asker is not threatened.
     - Givers protected: a threatened or weak lord gives nothing, a giver must have a higher
       aiStrengthState than the asker (best off asked first), and gives at most a share of each
       good per month.
     - Gold for recruits: a weak or threatened lord short of its recruit line gets the gold from
       a better-off ally's surplus above its gold line.
     - Diagnostics: a monthly summary of what each AI lord gave and got and how it stands.
     - Rebuilding: a lord with fewer of a key building (mercenary post, barracks, armoury,
       granary, market - logicalState 2, counted every 100 ticks) than it has had this game gets
       wood and stone first, even while threatened.
  3. Help: an idle AI that is not nervous and has its AIC's support threshold of attack troops
     answers a nervous AI ally the way it answers the player: requestStateUnk = 2,
     playerID_askerUnk = the ally. The AI's own state machine then sends the attack troops to
     that keep every cycle. The help ends once the ally is out of danger (not nervous) and
     the minimum stay (6 in-game months by default) is over, or at once when, by the setting,
     the ally feels strong again (aiStrengthFeeling 2, set monthly by updateAIStrengthState) or
     the helper's own attack army is full (the game's test before it attacks). The game leaves
     the troops where they are when a help ends, so they are sent home with
     sendUnitsToPlayerIDsKeepIfPossible(helper, helper); the lord then waits 3 months or for its
     own attack before it helps again.
  4. Army share: the game sends every attack troop to help. Whenever an AI is helping an AI ally
     (a human too with army.whole_for_player off; else a human gets the whole army, as in the
     unmodified game, and the module never ends that help), 25% of its attack army (behaviours 10-20) is moved into a troop of its own
     (createTribeForPlayer) that the AI has not registered in aiTribeIDs and so never orders,
     and sent back to its own camp; the other 75% go. Jobs (engineers, laddermen, tunnellers,
     siege crews) stay home first. Recruits joining the attack army while it helps are split
     the same way. When the help ends the kept troops go back into the AI's own troops
     (addUnitToItsTribe). Nothing is written to the save: after a load, attack units in
     troops the AI has not registered go back to the AI and are split again.
  5. Gates: a castle under attack keeps its gates shut, so the relief stands outside. While an
     AI helps, every gatehouse of the castle it helps is watched in the game's own gate logic
     (updateGateDrawBridgeOpenCloseLogic, per gatehouse per tick, where the open / close part
     for a gate nobody has captured starts). Every few ticks the module looks for the helper's
     troops within a few tiles of the gate on the outside (the area map, built with every gate
     shut, tells inside from outside the keep's walls). If there are any, the gate is opened
     the way the game opens it (+0x2A3 = 0xB "opening", applyGateOrDrawbridgeOpenCloseChange
     for a drawbridge in front), the game's own close check is skipped, and their troop is
     ordered onto the helped lord's keep with the game's sendUnitsToKeep (troops already inside
     get the same order every cycle, since the game keeps sending them to the gate). Once nobody waits, the game's own logic takes over again and shuts
     it. When the help ends, the gate opens the same way for the helper's troops leaving.
]]

local MODULE_NAME = "ally-support"

local DEFAULTS = {
  goods = { enabled = true, weak = true, no_pingpong = true, useful = true, protect = true,
    give_share = 30, rebuild = true },
  gold = { enabled = true, keep = 1000, share = 25, ask = true, recruit = true, player = true, after_castle = true,
    recruit_buffer = 300 },
  help = { enabled = true, months = 6, recall = "strong", attack_move = true },
  army = { enabled = true, share = 75, whole_for_player = true },
  gates = { enabled = true, keep = true },
  diagnostics = { log = false },
}

---------------------------------------------------------------------------------------
-- What the game's code looks like where this module reads it
---------------------------------------------------------------------------------------

-- updateAIBehaviour, per AI player: updateAIPlayerState / aiUpdateTaxesAndRations /
-- setFoodBuyPlan. lord-hunt hooks the second call; this module the third.
local AOB_CALLS = "57 8B CB E8 ? ? ? ? 57 8B CB E8 ? ? ? ? 57 8B CB E8 ? ? ? ? 39 3D ? ? ? ? 74"
local CALL_HOOK = 0x13

-- AICState::addUnitToItsTribe(unit, behaviour)
local AOB_ADD_TO_ITS_TRIBE = "56 57 8B 7C 24 0C 8B C7 69 C0 90 04 00 00 0F BF 90 ? ? ? ? 8B F2 69 F6 F4 39 00 00"
local ITS_UNIT_OWNER = { 0x0E, { 0x0F, 0xBF, 0x90 } }
local ITS_AI_TYPE = { 0x1D, { 0x83, 0xBE } }
local ITS_TRIBES = { 0x3F, { 0xB9 } }
local AOB_REMOVE_FROM_TRIBE = "53 55 56 8B 74 24 10 8B D9 8B CE 69 C9 90 04 00 00 66 83 B9 ? ? ? ? 00 57 8B 7C 24 18"
local REMOVE_STRIDE = { 0x5B, { 0x69, 0xC0 } }
local ITS_ADD_TO_TRIBE = 0x44
local AOB_CREATE_TRIBE = "53 55 8B 6C 24 0C 56 57 BF ? ? 00 00 2B FD 33 DB 3B FB 7E"
local AOB_MOVE = "83 EC 34 33 C0 55 8B 6C 24 44 57 8B 7C 24 44 3B F8 89 4C 24 08 89 44 24 18"

-- ProcessAllyRequestingGoods, the branch where an AI ally sends the player what they asked for.
local AOB_GIFT = "53 8B 5C 24 1C 55 53 56 B9 ? ? ? ? E8 ? ? ? ? 8B 6C 24 1C 55 57 53 B9 ? ? ? ? E8 ? ? ? ? 6A 00 55 57 56 B9 ? ? ? ? E8"
local GIFT_BUILDINGS = { 0x19, { 0xB9 } }
local GIFT_GAIN = 0x1E
local GIFT_LOSS = 0x2D
local GIFT_GAME_STATE = { 0x35, { 0xB9 } }
local GIFT_SELL_PRICE = 0x3A
local GIFT_RECEIVED = { 0x3F, { 0x01, 0x04, 0x9D } }   -- add [receiver*4 + goods received], eax
local GIFT_SENT = { 0x4E, { 0x8D, 0x1C, 0xB5 } }       -- lea ebx, [sender*4 + goods sent]

-- buyRequiredGoods: the wish list and the price check before buying.
local AOB_ACQUIRE = "8B 3C 8D ? ? ? ? 85 FF 74"
local ACQUIRE_LIST = { 0x00, { 0x8B, 0x3C, 0x8D } }
local AOB_BUY = "57 56 55 B9 ? ? ? ? E8 ? ? ? ? 39 83 ? ? ? ? 8B 4C 24 10 7D"
local BUY_PRICE = 0x08
-- AICState::requestGoods(player, resource, amount)
local AOB_REQUEST_GOODS = "51 8B 54 24 08 8B C2 69 C0 F4 39 00 00 83 B8 ? ? ? ? 00 89 0C 24 0F 84"

-- AICState::isResourceLargerOrEqualThanMinimumGoodsRequiredAfterTrade(player, resource, amount)
local AOB_ENOUGH = "8B 44 24 04 8B D0 69 D2 F4 39 00 00 8B 92 ? ? ? ? 85 D2 75 06 8D 42 01 C2 0C 00"
-- ...where it refuses gold outright for an AI (`cmp esi,15 / jne <goods> / xor eax,eax / pop esi /
-- ret 0xC`): the ally screen asks this before an AI ally sends the player what they asked for, so
-- in the unmodified game an AI never gives the player gold. Also its player stride in dwords
-- (`imul eax,eax,0xE7D`) and the resources it compares (`cmp [eax*4+RESOURCES],ecx`).
local ENOUGH_GOLD = { site = 0x21, size = 5, bytes = { 0x83, 0xFE, 0x0F, 0x75, 0x06 }, goods = 0x2C,
  stride = { 0x32, { 0x69, 0xC0 } }, resources = { 0x47, { 0x39, 0x0C, 0x85 } },
  -- The command that carries out an ally's answer (sender, resource index, amount, receiver):
  -- for gold it only handles a human sender, so an AI's "yes" did nothing at all. Its start
  -- (`mov edx,[esp+8] / push esi / push edi / lea edi,[edx+1] / cmp edi,15 / jne`) is hooked; the
  -- goods branch's call of playGoodsSentBikFromPlayerToPlayer (aiState, sender, receiver) at +0x101.
  request = "8B 54 24 08 56 57 8D 7A 01 83 FF 0F 75", requestSize = 6, sentSpeech = 0x101 }

-- updateAIPlayerState: requestStateUnk 2 -> clearRallyFlagOnAllAIAttackTribes,
-- sendUnitsToPlayerIDsKeepIfPossible(player, playerID_askerUnk).
local AOB_SEND = "8B 87 ? ? ? ? 83 F8 01 74 ? 83 F8 02 75 ? 8B 87 ? ? ? ? 50 B9"
local SEND_STATE = { 0x00, { 0x8B, 0x87 } }
local SEND_ASKER = { 0x10, { 0x8B, 0x87 } }
local SEND_TROOPS = 0x37
local SEND_TO_KEEP = 0x142       -- in sendUnitsToPlayerIDsKeepIfPossible: call sendUnitsToKeep
-- Attack-move for helpers: the help's moves are all giveTribeMoveInstruction calls, from
-- sendUnitsToPlayerIDsKeepIfPossible itself (to a gatehouse when the keep can't be reached) and
-- from commandUnitsToLocation (sendUnitsToKeep, sendUnitsToCampfire). Both call sites are
-- redirected; while the help send runs they pass rallyBool -1 and storeAsRoute 1, the same
-- route a human Shift waypoint order writes (tribe +0x22E = -1), which makes melee engage and
-- ranged stop and shoot on the way.
local SEND_MOVE = 0x15F          -- in sendUnitsToPlayerIDsKeepIfPossible: call giveTribeMoveInstruction
local KEEP_COMMAND = 0x3C        -- in sendUnitsToKeep: call commandUnitsToLocation
local COMMAND_MOVE = 0x1D2       -- in commandUnitsToLocation: call giveTribeMoveInstruction
-- sendUnitsToPlayerIDsKeepIfPossible reads the helper's own camp: y, then x.
local CAMP_Y = { 0x16, { 0x8B, 0x9E } }
local CAMP_X = { 0x1D, { 0x8B, 0xBE } }

local AOB_TEAMS = "8B 0C 85 ? ? ? ? 8B 44 24 30 3B 0C 85 ? ? ? ?"
local TEAMS_OPERAND = 0x03
local AOB_TICKS = "8B 87 50 0A 00 00 8B 8F 98 09 00 00 8B 15"
local TICKS_OPERAND = 0x0E
-- processSingleTimeTick copies the date: mov ecx, [year] / mov edx, [month].
local AOB_DATE = "8B 0D ? ? ? ? 8B 15 ? ? ? ? 89 0D ? ? ? ? 8B CE 89 15"
local DATE_YEAR, DATE_MONTH = 0x02, 0x08

-- updateGateDrawBridgeOpenCloseLogic, after the capture part: movzx eax, word [edi + enemy timer].
-- Offsets below are from the hook site (pattern + 1).
local AOB_GATE = "C3 0F B7 87 ? ? ? ? 66 3B C2 7E 21 8B CD 69 C9 F4 39 00 00 83 C0 FF 39 91"
local GATE_SITE, GATE_SITE_SIZE = 0x01, 7
local GATE_TIMER = { 0x00, { 0x0F, 0xB7, 0x87 } }
local GATE_DONE = { 0x79, { 0x0F, 0x8C } }       -- jl to the function's end
local GATE_LINK = { 0x17D, { 0x80, 0xBF } }      -- cmp byte [edi + gate link state], 2
local GATE_STATE = { 0x188, { 0xC6, 0x87 } }     -- mov byte [edi + gate state], 0xB
local GATE_APPLY = 0x196

-- GameState::canNavigateFromKeepToKeep: the area map. The tile map: rows and y of a tile.
local AOB_KEEP_TO_KEEP = "56 8B 74 24 08 8B C6 69 C0 F4 39 00 00 03 C1 83 B8 ? ? ? ? 00 75 09 B8 01 00 00 00"
local K2K_AREA = { 0x42, { 0x0F, 0xB7, 0x04, 0x4D } }
local AOB_TILE_FLAGS = "F7 04 9D ? ? ? ? 00 01 00 00"
local TILE_FLAGS_OPERAND = 0x03

---------------------------------------------------------------------------------------
-- Layouts (the same in both executables unless read from code above)
---------------------------------------------------------------------------------------

local U = { STRIDE = 0x490, STATE = 0x8C, TYPE = 0x8E, OWNER = 0x96, UID = 0x98, X = 0xC4, Y = 0xC6,
  TILE = 0xD4, DYING = 0x2A0, TRIBE = 0x2D8, BEHAVIOUR = 0x42A, STATE_OFFSET = 0x614 }
local B = { STRIDE = 0x32C, LOGIC = 0xD0, TYPE = 0xD2, OWNER = 0xD6, X = 0xEE, Y = 0xF0, SIZE = 0xF8, LINK = 0x2A2,
  STATE = 0x2A3, TIMER = 0x2C0, ARRAY = 0x14, MAX = 2000 }
local MAP = { FLAGS = 0x165160, Y_OF_TILE = 0x742B90, ROWS = 0x8A40F8, AREA = 0x363ED0 }
local P = {
  STRIDE = 0x39F4, HAS_KEEP = 0x94, KEEP = 0x94, KEEP_TILE = 0x1E0, CAMP_X = 0x1D8, CAMP_Y = 0x1DC,
  RESOURCES = 0x4D0,
  LORD = 0x21F8, LORD_UID = 0x21FC,
  AI_TYPE = 0x2300, AI_STATE = 0x2BA4, ATTACK_TROOPS = 0x30F0, TRIBE_IDS = 0x310C,
  TRIBE_UIDS = 0x329C, NERVOUS = 0x3820, REQUESTED = 0x3824, REQUESTED_AMOUNT = 0x3838,
  REQUEST_STATE = 0x384C, ASKER = 0x38E4, TO_ACQUIRE = 0x2A70, TOTAL_FOOD = 0x209C,
  REQUEST_DELAY = 0x3898, STRENGTH_FEELING = 0x30F4, ATTACK_ENGINEERS = 0x2BA8, STRENGTH_STATE = 0x2B74,
  WAVE_EXTRA = 0x38A0, AIV_ID = 0x22FC,
}
-- An AI's castle plan (AIV) in the AIV state: per plan (the player's aivID) a block of 0x6D98
-- bytes with its sub type (+0x14, 0 = no plan), the step it may build up to (+0x18) and its last
-- step (+0x24); its steps at +0x38 + (aivID * 0x922 + step) * 12, each a state byte (0 = not yet
-- placed - not reached or not affordable yet; 3/4 placed; 5 blocked, by terrain or units) and
-- its building type word at +2. A castle is done once every step was tried: the step goal is at
-- the last step and no step is still at 0.
local AIV = { SPEC = 0x6D98, SUB_TYPE = 0x14, GOAL = 0x18, TOTAL = 0x24, STEPS = 0x38, STEP_ROW = 0x922,
  STEP = 12, MAX_STEPS = 1000,
  -- `... jne / push 0 / mov ecx, AIVState / call / pop ebx / ret` in the AI's update
  AOB = "01 0A 75 0C 6A 00 B9 ? ? ? ? E8 ? ? ? ? 5B C3", OPERAND = 7 }
local T = { UID = 0x34, STATE = 0x40 }
-- AIC fields live in the AI state object: (character - 1) * 0x2A4 + field.
local AIC = { STRIDE = 0x2A4, REQUEST_DELAY = 0xA0, MIN_GOODS = 0xA4, VARIANCE = 0xC0, RECRUIT_GOLD = 0xC4,
  ATTACK_FORCE = 0x1F4, SUPPORT_THRESHOLD = 0x1FC }
-- The AIC storage limit sellExcessGoods holds each good to (the game's AIResourceTradeAICMapping,
-- the same in both executables): MaxWood 0xAC, MaxStone 0xB0, MaxFood 0x80, MaxBeer 0xBC,
-- MaxEquipment 0xB8, MaxResourceOther 0xB4 for the rest.
local CAP_FIELD = { [2] = 0xAC, [3] = 0xB4, [4] = 0xB0, [6] = 0xB4, [7] = 0xB4, [9] = 0x80, [10] = 0x80,
  [11] = 0x80, [12] = 0x80, [13] = 0x80, [14] = 0xBC, [16] = 0xB4 }
for resource = 17, 24 do CAP_FIELD[resource] = 0xB8 end

local GOLD = 15
local LORD_TYPE = 55
local REQUEST_HELP = 2
local WEAK, STRONG = 1, 2       -- aiStrengthFeeling: 0 normal, 1 weak, 2 strong
local HELP_PAUSE_MONTHS = 3     -- after its help ends, a lord waits this long (or for its own
                                -- attack) before it helps again
local RETRY_WEEKS = 4           -- after a refused request a lord waits this many AI cycles
local REGIFT_MONTHS = 3         -- a good got from an ally is not given away for this long
local KEY_COUNT_TICKS = 100     -- key buildings are counted at most this often
local GOLD_ASK_MAX = 30000      -- the request slot is a short
local LOAD_GAP = 4000           -- a jump in the tick counter this big is a load

-- aiUnitBehaviourType 10-20: the attack army, the troops the game sends to help.
local ATTACK_FIRST, ATTACK_LAST = 10, 20
-- No use defending an ally's castle, so these stay home first: tunnellers, engineers,
-- laddermen, siege engines.
local STAY_FIRST = { [5] = true, [29] = true, [30] = true, [39] = true, [40] = true, [41] = true,
  [58] = true, [59] = true, [60] = true, [61] = true, [77] = true }

-- Large and small stone gatehouses, wooden gates.
local GATEHOUSE = { [45] = true, [46] = true, [47] = true, [48] = true }
local GATE_CLOSED, GATE_OPENING = 2, 0xB
local GATE_RANGE = 5            -- tiles beyond the gatehouse's edge that count as at the door
local GATE_CHECK_TICKS = 8      -- how often a watched gate looks for troops at its door
local ORDER_TICKS = 40          -- a troop at the door is ordered inside at most this often

---------------------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------------------

local rd32, rd16, rd8 = core.readInteger, core.readSmallInteger, core.readByte
local wr32, wr16, wr8 = core.writeInteger, core.writeSmallInteger, core.writeByte

local function scan(pattern, purpose)
  local ok, address = pcall(core.AOBScan, pattern)
  if not ok or address == nil then
    error(MODULE_NAME .. ": could not find " .. purpose)
  end
  return address
end

local function expectBytes(address, bytes, purpose)
  for index, byte in ipairs(bytes) do
    if (rd8(address + index - 1) & 0xFF) ~= byte then
      error(string.format("%s: %s at 0x%X is not the code this module knows", MODULE_NAME, purpose,
        address))
    end
  end
end

local function readOperand(base, site, purpose)
  expectBytes(base + site[1], site[2], purpose)
  return rd32(base + site[1] + #site[2])
end

local function readCallTarget(base, offset, purpose)
  expectBytes(base + offset, { 0xE8 }, purpose)
  return base + offset + 5 + rd32(base + offset + 1)
end

local function setting(config, group, name)
  local section = config[group]
  if type(section) == "table" and section[name] ~= nil then
    return section[name]
  end
  return DEFAULTS[group][name]
end

local function number(value, low, high)
  value = math.tointeger(math.floor(tonumber(value) or 0)) or 0
  if value < low then return low end
  if value > high then return high end
  return value
end

---------------------------------------------------------------------------------------
-- State
---------------------------------------------------------------------------------------

local G = {}             -- addresses, filled by enable
local F = {}             -- the game's functions, exposed to lua
local O = {}             -- options
local kept = {}         -- per AI player: { id, uid } of the troop kept home while it helps
local swept = {}        -- per AI player: troops checked after a load
local visitors = {}     -- per helped player: { [helper] = true } whose troops may use its gates
local visitorUnits = {} -- per helper: its attack units sent to help
local gates = {}        -- per watched gatehouse id: { owner, next, hold }
local ordered = {}      -- per troop id: tick it was last ordered inside
local helpSince = {}    -- per AI player helping an AI: { asker, month } the help started
local pause = {}        -- per AI player: month its last help ended
local retry = {}        -- per AI player: AI cycles left before it asks again after a refusal
local wasHelping = {}   -- per AI player: it was helping someone at its last cycle
local gifts = {}        -- per AI player: { month, [good] = amount } given away this month
local received = {}     -- per AI player: { [good] = month } it last got that good from an ally
local tally = {}        -- per AI player: this month's goods value and gold given and got
local lastMonth = nil
local keySeen = {}      -- per player: { [building type] = most of that key building it has had }
local keyNow = {}       -- per player: { [building type] = standing now }, counted every KEY_COUNT_TICKS
local keyTick = nil
local lastTick = nil
local broken = false

local function diag(fmt, ...)
  if O.log then
    log(INFO, MODULE_NAME .. ": " .. string.format(fmt, ...))
  end
end

local function player(p) return G.players + p * P.STRIDE end
local function unit(id) return G.units + id * U.STRIDE end
local function tribe(id) return G.tribes + id * G.tribeStride end
local function building(id) return G.buildingArray + id * B.STRIDE end

local function area(tile)
  if tile == nil or tile <= 0 then return 0 end
  return rd16(G.area + tile * 2) & 0xFFFF
end

local function tileXY(tile)
  local y = rd16(G.yOfTile + tile * 2)
  return tile - rd32(G.rows + y * 12), y
end

local function team(p) return rd32(G.teams + p * 4) end
local function isAI(p) return rd32(player(p) + P.AI_TYPE) ~= 0 end
local function nervous(p) return rd32(player(p) + P.NERVOUS) ~= 0 end
local function gold(p) return rd32(player(p) + P.RESOURCES + GOLD * 4) end
-- Has AI h built its castle as far as the ground lets it (see AIV)? Until then it gives no gold
-- away, so its starting gold goes into the castle (gold.after_castle). Players without a plan
-- (humans, AIs placed without one) count as done.
local function castleDone(h)
  if not O.goldAfterCastle or G.aivState == nil then return true end
  local id = rd32(player(h) + P.AIV_ID)
  if id <= 0 or id > 8 then return true end
  local spec = G.aivState + id * AIV.SPEC
  if rd32(spec + AIV.SUB_TYPE) == 0 then return true end
  local total = rd32(spec + AIV.TOTAL)
  if total <= 0 or total > AIV.MAX_STEPS then return true end
  if rd32(spec + AIV.GOAL) < total then return false end
  for step = 1, total do
    local at = G.aivState + AIV.STEPS + (id * AIV.STEP_ROW + step) * AIV.STEP
    if rd16(at + 2) ~= 0 and rd8(at) & 0xFF == 0 then return false end
  end
  return true
end
local function months() return rd32(G.year) * 12 + rd32(G.month) end

-- Same non-zero team: team 0 means allied with nobody.
local function allies(a, b)
  return a ~= b and team(a) ~= 0 and team(a) == team(b)
end

local function aic(p, field)
  return rd32(G.aiState + (rd32(player(p) + P.AI_TYPE) - 1) * AIC.STRIDE + field)
end

local function lordAlive(p)
  local id = rd32(player(p) + P.LORD)
  if id <= 0 then return false end
  local u = unit(id)
  return rd16(u + U.STATE) == 2 and rd16(u + U.TYPE) == LORD_TYPE and rd16(u + U.DYING) == 0
    and rd32(u + U.UID) == rd32(player(p) + P.LORD_UID)
end

---------------------------------------------------------------------------------------
-- 1 + 2: goods and gold
---------------------------------------------------------------------------------------

local function clearRequest(p, from)
  wr16(player(p) + P.REQUESTED + from * 2, 0)
  wr16(player(p) + P.REQUESTED_AMOUNT + from * 2, 0)
end

local function stock(p, resource) return rd32(player(p) + P.RESOURCES + resource * 4) end
local function wishes(p, resource) return rd32(player(p) + P.TO_ACQUIRE + resource * 4) end
local function weak(p) return rd32(player(p) + P.STRENGTH_FEELING) == WEAK end
local function strength(p) return rd32(player(p) + P.STRENGTH_STATE) end

-- What a lord stores before sellExcessGoods sells the rest: its AIC limit for the kind of good
-- (the game's AIResourceTradeAICMapping) plus MaxResourceVariance. nil = no limit.
local function storageLimit(p, resource)
  local field = CAP_FIELD[resource]
  if field == nil then return nil end
  return aic(p, field) + aic(p, AIC.VARIANCE)
end

-- What a weak lord is helped up to so it can recruit: its AIC RecruitGoldThreshold (what the
-- game makes it hold before it starts spending each month) plus the recruiting buffer.
local function recruitLine(p) return math.max(0, aic(p, AIC.RECRUIT_GOLD)) + O.recruitBuffer end
-- The gold a giver always keeps for its own recruiting (a flat setting, 1000 by default).
local function goldLine(h) return O.goldKeep end

-- Book-keeping: what each lord gave away this month (the monthly allowance), when it last got
-- each good from an ally (no passing it on), and the month's totals for the log summary.
local function givenThisMonth(h)
  local g = gifts[h]
  local m = months()
  if g == nil or g.month ~= m then
    g = { month = m }
    gifts[h] = g
  end
  return g
end

local function count(h, r, key, value)
  tally[h] = tally[h] or { gave = 0, got = 0, gaveGold = 0, gotGold = 0 }
  tally[r] = tally[r] or { gave = 0, got = 0, gaveGold = 0, gotGold = 0 }
  tally[h]["gave" .. key] = tally[h]["gave" .. key] + value
  tally[r]["got" .. key] = tally[r]["got" .. key] + value
end

-- Moves goods the way the game does when an AI ally sends the player what they asked for,
-- end-of-game statistics (goods sent / received, by value) included.
local function sendGoods(h, r, resource, amount)
  F.gain(G.buildings, r, resource, amount)
  F.loss(G.buildings, h, resource, amount, 0)
  local value = F.sellPrice(G.gameState, h, resource, amount)
  wr32(G.goodsReceived + r * 4, rd32(G.goodsReceived + r * 4) + value)
  wr32(G.goodsSent + h * 4, rd32(G.goodsSent + h * 4) + value)
  local g = givenThisMonth(h)
  g[resource] = (g[resource] or 0) + amount
  received[r] = received[r] or {}
  received[r][resource] = months()
  count(h, r, "", value)
  -- The asker's wish is met, as a purchase would meet it (buyRequiredGoods zeroes the entry);
  -- left standing it asks again as soon as its request delay is over.
  if O.noPingPong then wr32(player(r) + P.TO_ACQUIRE + resource * 4, 0) end
end

-- Gold moves as the game moves it when the player sends gold (straight between treasuries,
-- counted at face value in the statistics).
local function sendGold(h, r, amount)
  wr32(player(h) + P.RESOURCES + GOLD * 4, gold(h) - amount)
  wr32(player(r) + P.RESOURCES + GOLD * 4, gold(r) + amount)
  wr32(G.goodsReceived + r * 4, rd32(G.goodsReceived + r * 4) + amount)
  wr32(G.goodsSent + h * 4, rd32(G.goodsSent + h * 4) + amount)
  local g = givenThisMonth(h)
  g[GOLD] = (g[GOLD] or 0) + amount
  count(h, r, "Gold", amount)
  -- An AI sending a player gold says so, with the same message as for goods.
  if isAI(h) and not isAI(r) and F.sentSpeech ~= nil then F.sentSpeech(G.aiState or 0, h, r) end
end

-- May h give anything to r? An AI ally, and - with givers protected - not threatened or weak
-- itself and better off than r (its monthly aiStrengthState, the score its strong / normal /
-- weak feeling comes from, is higher).
local function mayGive(h, r)
  if h == r or not isAI(h) or not lordAlive(h) or not allies(h, r) then return false end
  if O.protect and (nervous(h) or weak(h) or strength(h) <= strength(r)) then return false end
  return true
end

-- What h may still give away of a good this month: the share of its stock (counting what it
-- already gave this month).
local function allowance(h, resource, have)
  if not O.protect then return have end
  local done = givenThisMonth(h)[resource] or 0
  return math.max(0, (have + done) * O.giveShare // 100 - done)
end

-- How much h sends of a request for goods: all of it if it keeps its AIC trade minimum
-- afterwards (the game's own test); a weak ally gets up to half of it if h can spare that by
-- going down to half its trade minimum. Then the new limits: never a good h wants itself or got
-- from an ally lately, never more than r can store, never more than h's monthly allowance.
local function goodsAmount(h, r, resource, amount)
  if O.noPingPong then
    if wishes(h, resource) > 0 then return 0 end
    local got = received[h] and received[h][resource]
    if got ~= nil and got <= months() and months() - got < REGIFT_MONTHS then return 0 end
  end
  local send = 0
  if F.enough(G.aiState, h, resource, amount) ~= 0 then
    send = amount
  elseif O.goodsWeak and weak(r) then
    send = math.min(amount // 2, stock(h, resource) - (aic(h, AIC.MIN_GOODS) + 1) // 2)
  end
  if send > 0 and O.useful then
    local limit = storageLimit(r, resource)
    if limit ~= nil then send = math.min(send, limit - stock(r, resource)) end
  end
  if send > 0 then send = math.min(send, allowance(h, resource, stock(h, resource))) end
  return math.max(0, send)
end

-- Gold asked for: all of it if h stays above its gold line, a weak ally up to half of it if h
-- can spare that by going down to half its line; within h's monthly allowance.
local function goldAmount(h, r, amount)
  if not castleDone(h) then return 0 end
  local line = goldLine(h)
  local send = 0
  if gold(h) - amount >= line then
    send = amount
  elseif O.goodsWeak and weak(r) then
    send = math.min(amount // 2, gold(h) - (line + 1) // 2)
  end
  if send > 0 then send = math.min(send, allowance(h, GOLD, gold(h))) end
  return math.max(0, send)
end

-- The allies that may give to r, best off first (highest aiStrengthState, then most gold).
local function givers(r)
  local list = {}
  for h = 1, 8 do
    if mayGive(h, r) then list[#list + 1] = h end
  end
  table.sort(list, function(a, b)
    if strength(a) ~= strength(b) then return strength(a) > strength(b) end
    if gold(a) ~= gold(b) then return gold(a) > gold(b) end
    return a < b
  end)
  return list
end

local function shareGold(h, r)
  if not castleDone(h) then return end
  local line = goldLine(h)
  local have = gold(h)
  if have < line or have <= gold(r) then return end
  local gift = math.min((have - line) * O.goldShare // 100, allowance(h, GOLD, have))
  if gift <= 0 then return end
  sendGold(h, r, gift)
  diag("player %d sends player %d %d gold (had %d, keeps at least %d)", h, r, gift, have, line)
end

-- Requests in AI slots (the player's own ones never land there, but other modules' might).
local function answerRequests(h)
  local base = player(h)
  for r = 1, 8 do
    local resource = rd16(base + P.REQUESTED + r * 2)
    if r ~= h and resource > 0 then
      local amount = rd16(base + P.REQUESTED_AMOUNT + r * 2)
      clearRequest(h, r)
      if isAI(r) and lordAlive(r) and amount > 0 and mayGive(h, r) then
        local send = 0
        if resource == GOLD then
          if O.goldAsk then send = goldAmount(h, r, amount) end
        elseif O.goods then
          send = goodsAmount(h, r, resource, amount)
        end
        if send > 0 then
          if resource == GOLD then sendGold(h, r, send) else sendGoods(h, r, resource, send) end
          diag("player %d sends player %d %d of %d asked of resource %d", h, r, send, amount, resource)
          for o = 1, 8 do
            if o ~= h and o ~= r and isAI(o) and rd16(player(o) + P.REQUESTED + r * 2) == resource then
              clearRequest(o, r)
            end
          end
          if O.gold and resource ~= GOLD then shareGold(h, r) end
        else
          diag("player %d can't spare %d of resource %d for player %d", h, amount, resource, r)
        end
      end
    end
  end
end

---------------------------------------------------------------------------------------
-- 2b: AI lords ask their AI allies directly
---------------------------------------------------------------------------------------

-- The game's requestGoods only writes into the slots of human teammates (it skips every player
-- whose CurrentPlayerFullIDArray entry is -1, i.e. every AI), so an AI ally never hears of a
-- request. When a lord wants goods (resourcesToAcquireArray, what buyRequiredGoods buys) it
-- cannot afford, it offers the request to its AI allies here, by the game's request rules: never
-- hops, wheat or ale, food only when it has less than 5 left; the game asks twice what it wants,
-- with "only what helps" just what it wants. Weapons and food come first, and building materials
-- only while the asker is not in danger. What it still can't afford it asks gold for - from AI
-- allies here, from human allies with the game's own requestGoods (they see it on their ally
-- screen). The AIC's AIRequestDelay applies as in the game.
local NEVER_ASKED = { [3] = true, [9] = true, [14] = true }
local FOOD_FIRST, FOOD_LAST, STARVING = 10, 13, 5
local WEAPONS_FIRST, WEAPONS_LAST = 17, 24

-- Key buildings a lord must have back to defend itself: mercenary post, barracks, armoury,
-- granary, market. A lord with fewer of one than it has had this game is rebuilding it, and then
-- wood and stone reach it first, threatened or not.
local KEY_BUILDINGS = { 8, 9, 11, 19, 26 }
local REBUILD_GOODS = { [2] = true, [4] = true }

-- Once per AI cycle: every lord's standing key buildings, and the most it has had of each.
local function countKeyBuildings()
  local key = {}
  for _, kind in ipairs(KEY_BUILDINGS) do key[kind] = true end
  local now = {}
  for p = 1, 8 do now[p] = {} end
  local count = math.min(rd32(G.buildings), B.MAX)
  for id = 1, count - 1 do
    local b = building(id)
    local kind = rd16(b + B.TYPE)
    if key[kind] and rd16(b + B.LOGIC) == 2 then
      local owner = rd16(b + B.OWNER)
      if owner >= 1 and owner <= 8 then now[owner][kind] = (now[owner][kind] or 0) + 1 end
    end
  end
  for p = 1, 8 do
    keySeen[p] = keySeen[p] or {}
    for _, kind in ipairs(KEY_BUILDINGS) do
      keySeen[p][kind] = math.max(keySeen[p][kind] or 0, now[p][kind] or 0)
    end
  end
  keyNow = now
end

-- The first key building p has lost and not rebuilt yet, or nil.
local function rebuilding(p)
  if not O.rebuild or keyNow[p] == nil or keySeen[p] == nil then return nil end
  for _, kind in ipairs(KEY_BUILDINGS) do
    if (keySeen[p][kind] or 0) > (keyNow[p][kind] or 0) then return kind end
  end
  return nil
end

local function priority(resource, rebuild)
  if rebuild and REBUILD_GOODS[resource] then return 0 end
  if resource >= WEAPONS_FIRST and resource <= WEAPONS_LAST then return 1 end
  if resource >= FOOD_FIRST and resource <= FOOD_LAST then return 2 end
  return 3
end

local function askAllies(r)
  local base = player(r)
  -- The AIC request delay, kept the game's way: requestGoods asks only while PlayerData
  -- aiRequestDelay is 0, an accepted request sets it to the AIC's AIRequestDelay (as
  -- playThanksBikFromPlayerToPlayer does when the player sends goods), and updateAIBehaviour
  -- counts it down by one each AI cycle (a week). After a refusal the lord waits RETRY_WEEKS.
  if rd32(base + P.REQUEST_DELAY) > 0 then return end
  if (retry[r] or 0) > 0 then
    retry[r] = retry[r] - 1
    return
  end
  local wants, total, cheapest = {}, 0, nil
  for resource = 0, 24 do
    local want = wishes(r, resource)
    if want > 0 and resource ~= GOLD then
      local price = F.buyPrice(G.gameState, r, resource, want)
      total = total + price
      if cheapest == nil or price < cheapest then cheapest = price end
      if gold(r) < price then
        wants[#wants + 1] = { resource = resource, amount = O.useful and want or want * 2 }
      end
    end
  end
  if #wants == 0 then return end
  local rebuild = rebuilding(r)
  if O.useful then
    table.sort(wants, function(a, b)
      local pa, pb = priority(a.resource, rebuild), priority(b.resource, rebuild)
      if pa ~= pb then return pa < pb end
      return a.resource < b.resource
    end)
  end
  local accepted = false
  local list = givers(r)

  if O.goods then
    local starving = rd32(base + P.TOTAL_FOOD) < STARVING
    local danger = nervous(r)
    for _, w in ipairs(wants) do
      local food = w.resource >= FOOD_FIRST and w.resource <= FOOD_LAST
      local material = priority(w.resource) == 3
      local forRebuild = rebuild ~= nil and REBUILD_GOODS[w.resource]
      if not NEVER_ASKED[w.resource] and (starving or not food)
          and not (O.useful and material and danger and not forRebuild) then
        local given = false
        for _, h in ipairs(list) do
          if not given then
            local send = goodsAmount(h, r, w.resource, w.amount)
            if send > 0 then
              sendGoods(h, r, w.resource, send)
              given = true
              accepted = true
              diag("player %d sends player %d %d of %d asked of resource %d%s", h, r, send, w.amount,
                w.resource, forRebuild and string.format(" (rebuilding building type %d)", rebuild) or "")
              if O.gold then shareGold(h, r) end
            end
          end
        end
        if not given then
          diag("no AI ally of player %d can spare %d of resource %d", r, w.amount, w.resource)
        end
      end
    end
  end

  if O.goldAsk and cheapest ~= nil and gold(r) < cheapest then
    local amount = math.min(total - gold(r), GOLD_ASK_MAX)
    if amount > 0 then
      local given = false
      for _, h in ipairs(list) do
        if not given then
          local send = goldAmount(h, r, amount)
          if send > 0 then
            sendGold(h, r, send)
            given = true
            accepted = true
            diag("player %d sends player %d %d of %d gold asked", h, r, send, amount)
          end
        end
      end
      if not given then
        diag("no AI ally of player %d can spare %d gold", r, amount)
        F.requestGoods(G.aiState, r, GOLD, amount)       -- human allies see it on their ally screen
      end
    end
  end
  if accepted then
    wr32(base + P.REQUEST_DELAY, math.max(0, aic(r, AIC.REQUEST_DELAY)))
  else
    retry[r] = RETRY_WEEKS
  end
end

-- A weak or threatened lord that can't pay for recruits gets the gold from a better-off ally:
-- up to its recruit line (AIC RecruitGoldThreshold plus the recruiting buffer), from what the
-- giver has above its own gold line. Also bound by the request delay and the monthly allowance.
local function recruitGold(r)
  if rd32(player(r) + P.REQUEST_DELAY) > 0 then return end
  if not (weak(r) or nervous(r)) then return end
  local need = recruitLine(r) - gold(r)
  if need <= 0 then return end
  for _, h in ipairs(givers(r)) do
    local send = castleDone(h) and math.min(need, gold(h) - goldLine(h), allowance(h, GOLD, gold(h))) or 0
    if send > 0 then
      sendGold(h, r, send)
      wr32(player(r) + P.REQUEST_DELAY, math.max(0, aic(r, AIC.REQUEST_DELAY)))
      diag("player %d pays player %d %d gold for recruits (it had %d, needs %d)", h, r, send,
        gold(r) - send, recruitLine(r))
      return
    end
  end
end

-- Once a month, with diagnostics on: what each AI lord gave and got and how it stands.
local function monthlySummary()
  for p = 1, 8 do
    if isAI(p) and lordAlive(p) and team(p) ~= 0 then
      local t = tally[p] or { gave = 0, got = 0, gaveGold = 0, gotGold = 0 }
      local feeling = ({ [0] = "normal", [1] = "weak", [2] = "strong" })[rd32(player(p) + P.STRENGTH_FEELING)]
        or "?"
      diag("month summary, player %d: gave goods worth %d and %d gold, got goods worth %d and %d gold; "
        .. "%s (strength %d)%s, %d gold, %d attack troops", p, t.gave, t.gaveGold, t.got, t.gotGold,
        feeling, strength(p), nervous(p) and ", threatened" or "", gold(p), rd32(player(p) + P.ATTACK_TROOPS))
    end
  end
  tally = {}
end

---------------------------------------------------------------------------------------
-- 3: AI allies come to help each other
---------------------------------------------------------------------------------------

local function canBeHelped(r, h)
  return allies(h, r) and isAI(r) and lordAlive(r) and rd32(player(r) + P.HAS_KEEP) ~= 0
end

local function needsHelp(r, h) return canBeHelped(r, h) and nervous(r) end

local function strong(r) return rd32(player(r) + P.STRENGTH_FEELING) == STRONG end

-- The game's own "ready to attack" test (aiShouldAttackOrWaitForTeamCoordination): attack troops
-- without engineers reach AttForceBase plus this wave's random extra.
local function armyFull(h)
  local base = player(h)
  return rd32(base + P.ATTACK_TROOPS) - rd32(base + P.ATTACK_ENGINEERS)
    >= aic(h, AIC.ATTACK_FORCE) + rd32(base + P.WAVE_EXTRA)
end

local function answerHelp(h)
  local base = player(h)
  local state = rd32(base + P.REQUEST_STATE)
  if state == REQUEST_HELP then
    -- An AI asker can only be one this module set up (a human only asks for themselves).
    local asker = rd32(base + P.ASKER)
    if asker >= 1 and asker <= 8 and isAI(asker) then
      local since = helpSince[h]
      if since == nil or since.asker ~= asker then
        since = { asker = asker, month = months() }    -- after a load the stay starts again
        helpSince[h] = since
      end
      -- Stay the minimum stay, and longer while the ally is still in danger - unless, by the
      -- setting, the ally feels strong again or the helper's own attack army is full: that
      -- calls them home at once. (The game re-checks "in danger" once a month, and a weak lord
      -- can stay in danger for good, so it must not hold up the early recall.)
      local stayed = months() - since.month
      local early = (O.recall == "army" and armyFull(h)) or (O.recall ~= "army" and strong(asker))
      if not canBeHelped(asker, h) or early or (stayed >= O.stayMonths and not nervous(asker)) then
        wr32(base + P.REQUEST_STATE, 0)
        helpSince[h] = nil
        pause[h] = months()
        diag("player %d stops helping player %d after %d months (%s)", h, asker, stayed,
          early and (O.recall == "army" and "its army is ready" or "the ally is strong") or "stay over")
      end
    end
    return
  end
  helpSince[h] = nil
  if rd32(base + P.AI_STATE) ~= 0 then pause[h] = nil end     -- it has set out to attack
  if pause[h] ~= nil and months() - pause[h] < HELP_PAUSE_MONTHS then return end
  if state ~= 0 or rd32(base + P.AI_STATE) ~= 0 or nervous(h) then return end
  if rd32(base + P.ATTACK_TROOPS) < aic(h, AIC.SUPPORT_THRESHOLD) then return end
  for r = 1, 8 do
    if needsHelp(r, h) then
      wr32(base + P.ASKER, r)
      wr32(base + P.REQUEST_STATE, REQUEST_HELP)
      helpSince[h] = { asker = r, month = months() }
      diag("player %d comes to help player %d", h, r)
      return
    end
  end
end

---------------------------------------------------------------------------------------
-- 4: only a share of the attack army goes to help, the rest stays home
---------------------------------------------------------------------------------------

local function tribeAlive(k)
  return k ~= nil and k.id > 0 and rd16(tribe(k.id) + T.STATE) == 2 and rd32(tribe(k.id) + T.UID) == k.uid
end

-- Every troop the AI has registered, by tribe id.
local function registeredTribes(h)
  local list = {}
  local base = player(h)
  for slot = 0, 199 do
    local id = rd16(base + P.TRIBE_IDS + slot * 2)
    if id > 0 and rd32(tribe(id) + T.UID) == rd32(base + P.TRIBE_UIDS + slot * 4) then
      list[id] = true
    end
  end
  return list
end

-- Calls fn(index, unitAddress, behaviour) for every living attack army unit of h.
local function eachAttackUnit(h, fn)
  local count = rd32(G.unitsThis)
  for index = 1, count - 1 do
    local u = unit(index)
    if rd16(u + U.OWNER) == h and rd16(u + U.STATE) == 2 and rd16(u + U.DYING) == 0 then
      local b = rd16(u + U.BEHAVIOUR)
      if b >= ATTACK_FIRST and b <= ATTACK_LAST then fn(index, u, b) end
    end
  end
end

local function giveBack(index, from, behaviour)
  if from > 0 then F.removeFromTribe(G.tribes, index, from) end
  F.addToItsTribe(G.aiState, index, behaviour)
end

-- After a load the module knows nothing of the troops it kept home. The AI keeps every attack
-- unit in a troop it registered, so attack units in an unregistered troop go back to the AI.
local function sweep(h)
  local registered = registeredTribes(h)
  local moved = 0
  eachAttackUnit(h, function(index, u, b)
    local id = rd16(u + U.TRIBE)
    if id > 0 and not registered[id] then
      giveBack(index, id, b)
      moved = moved + 1
    end
  end)
  if moved > 0 then diag("player %d: %d units back in the AI's own troops after loading", h, moved) end
end

local function release(h)
  local k = kept[h]
  kept[h] = nil
  if not tribeAlive(k) then return end
  local moved = 0
  eachAttackUnit(h, function(index, u, b)
    if rd16(u + U.TRIBE) == k.id then
      giveBack(index, k.id, b)
      moved = moved + 1
    end
  end)
  diag("player %d: %d kept troops back in its army", h, moved)
end

local function keepHome(h)
  local base = player(h)
  local asker = rd32(base + P.ASKER)
  if rd32(base + P.REQUEST_STATE) ~= REQUEST_HELP or asker < 1 or asker > 8
      or not allies(h, asker) or not lordAlive(asker)
      or (O.wholeForPlayer and not isAI(asker)) then
    release(h)
    return
  end

  local k = kept[h]
  if not tribeAlive(k) then k = nil end
  local registered = registeredTribes(h)
  local total, home, jobs, fighters = 0, 0, {}, {}
  eachAttackUnit(h, function(index, u, b)
    total = total + 1
    local id = rd16(u + U.TRIBE)
    if k ~= nil and id == k.id then
      home = home + 1
    elseif id > 0 and registered[id] then
      table.insert(STAY_FIRST[rd16(u + U.TYPE)] and jobs or fighters, { index = index, tribe = id })
    end
  end)

  local need = total - (total * O.armyShare + 99) // 100 - home
  if need <= 0 then return end
  if k == nil then
    local id = F.createTribe(G.tribes, h)
    if id == nil or id <= 0 then return end
    k = { id = id, uid = rd32(tribe(id) + T.UID) }
    kept[h] = k
  end
  local moved = 0
  for _, list in ipairs({ jobs, fighters }) do
    for _, entry in ipairs(list) do
      if moved >= need then break end
      F.removeFromTribe(G.tribes, entry.index, entry.tribe)
      F.addToTribe(G.tribes, entry.index, k.id)
      moved = moved + 1
    end
  end
  F.move(G.tribes, k.id, rd32(base + P.CAMP_X), rd32(base + P.CAMP_Y), 0, 0, 0)
  diag("player %d helps player %d: attack army %d, %d more kept home (%d in all)", h, asker, total,
    moved, home + moved)
end

---------------------------------------------------------------------------------------
-- 5: the helped castle opens its gate for the relief
---------------------------------------------------------------------------------------

-- The castle h is helping right now, or nil.
local function helping(h)
  local base = player(h)
  local asker = rd32(base + P.ASKER)
  if rd32(base + P.REQUEST_STATE) == REQUEST_HELP and asker >= 1 and asker <= 8 and allies(h, asker)
      and lordAlive(asker) then
    return asker
  end
  return nil
end

local function keepArea(a) return area(rd32(player(a) + P.KEEP_TILE)) end

-- On the helped lord's keep: its footprint (the roof is not in the keep's ground area).
local function onKeep(u, a)
  local id = rd32(player(a) + P.KEEP)
  if id <= 0 or id >= B.MAX then return false end
  local b = building(id)
  local size = rd32(b + B.SIZE)
  local x, y = rd16(u + U.X) - rd16(b + B.X), rd16(u + U.Y) - rd16(b + B.Y)
  return x >= 0 and y >= 0 and x < size and y < size
end

local function inside(u, a) return area(rd32(u + U.TILE)) == keepArea(a) or onKeep(u, a) end


-- Where relief troops go once inside: the helped lord's camp if it lies within the keep's walls,
-- else the keep's own tile.
local function insideSpot(a)
  local base = player(a)
  local x, y = rd32(base + P.CAMP_X), rd32(base + P.CAMP_Y)
  if x > 0 and y > 0 and x < 400 and y < 400 and area(rd32(G.rows + y * 12) + x) == keepArea(a) then
    return x, y
  end
  return tileXY(rd32(base + P.KEEP_TILE))
end

-- Sends a relief troop to where it helps best once it can get in: onto the helped lord's keep
-- with the game's own sendUnitsToKeep (what an AI does with its own archers when nervous), so
-- archers and crossbowmen shoot from up there - or, with that setting off, to the lord's camp.
local function sendIn(t, a)
  if O.onKeep and rd32(player(a) + P.KEEP) > 0 then
    F.toKeep(G.aiState, t, a)
  else
    local x, y = insideSpot(a)
    F.move(G.tribes, t, x, y, 0, 0, 0)
  end
end

local function watch(a, on)
  if on then
    local count = math.min(rd32(G.buildings), B.MAX)
    for id = 1, count - 1 do
      local b = building(id)
      if gates[id] == nil and rd16(b + B.OWNER) == a and GATEHOUSE[rd16(b + B.TYPE)] then
        gates[id] = { owner = a, next = 0, hold = false }
        wr8(G.gateFlags + id, 1)
      end
    end
  else
    for id, g in pairs(gates) do
      if g.owner == a then
        gates[id] = nil
        wr8(G.gateFlags + id, 0)
      end
    end
  end
end

-- Per AI cycle: which castles' gates h's troops may use, and which of its troops those are.
local function watchGates(h)
  local a = helping(h)
  if a ~= nil and keepArea(a) ~= 0 then
    local k = kept[h]
    local units = {}
    eachAttackUnit(h, function(index, u)
      if k == nil or rd16(u + U.TRIBE) ~= k.id then units[#units + 1] = index end
    end)
    visitorUnits[h] = units
    visitors[a] = visitors[a] or {}
    visitors[a][h] = true
    watch(a, true)
    -- The game sends the relief to the gate again every cycle; troops already in stay in.
    local done = {}
    for _, index in ipairs(units) do
      local u = unit(index)
      local t = rd16(u + U.TRIBE)
      if t > 0 and not done[t] and inside(u, a) then
        done[t] = true
        sendIn(t, a)
      end
    end
  end
  -- Castles h no longer helps stay watched while its troops are still inside, so they can leave.
  for v, helpers in pairs(visitors) do
    if helpers[h] and v ~= a then
      local still = false
      if keepArea(v) ~= 0 and allies(h, v) then
        local units = {}
        eachAttackUnit(h, function(index, u)
          units[#units + 1] = index
          if inside(u, v) then still = true end
        end)
        if a == nil then visitorUnits[h] = units end
      end
      if not still then
        helpers[h] = nil
        if next(helpers) == nil then
          visitors[v] = nil
          watch(v, false)
        end
      end
    end
  end
end

-- Per watched gatehouse per tick, from the game's gate logic: 1 = hold it open and skip the
-- game's own open / close check.
local function gateCheck(id)
  local g = gates[id]
  if g == nil then
    wr8(G.gateFlags + id, 0)
    return 0
  end
  local tick = rd32(G.ticks)
  if tick >= g.next or g.next - tick > GATE_CHECK_TICKS then
    g.next = tick + GATE_CHECK_TICKS
    g.hold = false
    local a = g.owner
    local b = building(id)
    local size = rd32(b + B.SIZE)
    local gx, gy = rd16(b + B.X) + size // 2, rd16(b + B.Y) + size // 2
    local reach = size // 2 + GATE_RANGE
    for h in pairs(visitors[a] or {}) do
      local now = helping(h) == a
      for _, index in ipairs(visitorUnits[h] or {}) do
        local u = unit(index)
        if rd16(u + U.OWNER) == h and rd16(u + U.STATE) == 2 and rd16(u + U.DYING) == 0
            and math.abs(rd16(u + U.X) - gx) <= reach and math.abs(rd16(u + U.Y) - gy) <= reach then
          local isIn = inside(u, a)
          if now and not isIn then
            -- Waiting outside: open up and send their troop in.
            g.hold = true
            local t = rd16(u + U.TRIBE)
            local last = ordered[t]
            if t > 0 and (last == nil or tick - last >= ORDER_TICKS or last > tick) then
              sendIn(t, a)
              ordered[t] = tick
            end
          elseif not now and isIn then
            -- The help is over and they are on their way out.
            g.hold = true
          end
        end
      end
    end
  end
  if not g.hold then return 0 end
  local b = building(id)
  if (rd8(b + B.LINK) & 0xFF) == GATE_CLOSED then
    wr8(b + B.STATE, GATE_OPENING)
    F.apply(G.buildings, id, 1, 0)
    diag("gate %d of player %d opens for allied troops", id, g.owner)
  end
  return 1
end

---------------------------------------------------------------------------------------
-- Per AI player, once per AI cycle
---------------------------------------------------------------------------------------

local function checkLoad()
  local tick = rd32(G.ticks)
  if lastTick == nil or tick < lastTick or tick - lastTick > LOAD_GAP then
    kept, swept, visitors, visitorUnits, gates, ordered, helpSince = {}, {}, {}, {}, {}, {}, {}
    pause, wasHelping, retry, gifts, received, tally = {}, {}, {}, {}, {}, {}
    lastMonth = nil
    keySeen, keyNow, keyTick = {}, {}, nil
    if G.gateFlags ~= nil then
      for id = 0, B.MAX - 1 do wr8(G.gateFlags + id, 0) end
    end
  end
  lastTick = tick
end

local function update(h)
  checkLoad()
  if h < 1 or h > 8 or not isAI(h) or not lordAlive(h) then return end
  -- What the player's gold request answer (GOLD_STUB) reads: has this AI finished its castle?
  if G.castleDone ~= nil then wr8(G.castleDone + h, castleDone(h) and 1 or 0) end
  if O.army and not swept[h] then
    swept[h] = true
    sweep(h)
  end
  -- Every AI ally answers (or denies) what it was asked on any AI's cycle, not just its own, so
  -- a request it can't fill frees the asker's slot at once.
  if O.goods or O.gold or O.goldAsk then
    for p = 1, 8 do
      if isAI(p) and lordAlive(p) then answerRequests(p) end
    end
  end
  if O.rebuild and O.goods then
    local tick = rd32(G.ticks)
    if keyTick == nil or tick < keyTick or tick - keyTick >= KEY_COUNT_TICKS then
      keyTick = tick
      countKeyBuildings()
    end
  end
  if O.goods or O.goldAsk then askAllies(h) end
  if O.goldRecruit then recruitGold(h) end
  local month = months()
  if lastMonth ~= nil and month ~= lastMonth and O.log then monthlySummary() end
  if month ~= lastMonth then
    if not O.log then tally = {} end
    lastMonth = month
  end
  if O.help then answerHelp(h) end
  if O.army then keepHome(h) end
  if O.gates then watchGates(h) end
  -- The game leaves the troops where they are when a help ends (also when the player calls it
  -- off); send them home the way it sends them to an ally's keep.
  local state = rd32(player(h) + P.REQUEST_STATE)
  if wasHelping[h] and state == 0 then
    F.send(G.aiState, h, h)
    diag("player %d's troops go home", h)
  end
  if O.log and state == REQUEST_HELP and not wasHelping[h] and not isAI(rd32(player(h) + P.ASKER)) then
    diag("player %d helps player %d on request, %d attack troops", h, rd32(player(h) + P.ASKER),
      rd32(player(h) + P.ATTACK_TROOPS))
  end
  wasHelping[h] = state == REQUEST_HELP
end

-- The player asks an AI ally for gold: yes when the AI keeps at least its gold line (gold.keep)
-- after sending it. In place of `cmp esi,15 / jne <goods>`, with esi the resource and the
-- function's own esi pushed: [esp+8] the AI, [esp+0x10] the amount.
local GOLD_STUB = [[
cmp esi,GOLD
jne goods
mov eax,[esp+8]
cmp eax,8
ja gold_no
cmp byte [CASTLE_DONE+eax],0
je gold_no
imul eax,eax,PLAYER_DWORDS
mov eax,[eax*4+GOLD_ADDRESS]
sub eax,[esp+0x10]
xor edx,edx
cmp eax,KEEP
setge dl
mov eax,edx
pop esi
ret 0xC
gold_no:
xor eax,eax
pop esi
ret 0xC
goods:
jmp GOODS
]]

local GATE_STUB = [[
cmp ebx,MAX_BUILDINGS
jae original
cmp byte [FLAGS+ebx],0
je original
pushad
mov [CURRENT],ebx
call PAD
popad
cmp dword [HOLD],0
jne skip
original:
movzx eax,word [edi+TIMER]
jmp RESUME
skip:
jmp GATE_END
]]

-- Replaces the help's call of sendUnitsToPlayerIDsKeepIfPossible (thiscall, 2 args).
local HELP_STUB = [[
mov byte [FLAG],1
push dword [esp+8]
push dword [esp+8]
call SEND
mov byte [FLAG],0
ret 8
]]

-- Replaces a call of giveTribeMoveInstruction(tribe, x, y, rallyBool, storeAsRoute, speed).
local ROUTE_STUB = [[
cmp byte [FLAG],0
je go
mov dword [esp+0x10],0xFFFFFFFF
mov dword [esp+0x14],1
go:
jmp MOVE
]]

local STUB = [[
mov eax,[esp+4]
mov [PLAYER],eax
mov [THIS],ecx
call PAD
jmp ORIGINAL_TARGET
]]

---------------------------------------------------------------------------------------
-- Enable
---------------------------------------------------------------------------------------

local function resolve()
  local calls = scan(AOB_CALLS, "the AI's per player update")
  G.site = calls + CALL_HOOK
  G.original = readCallTarget(calls, CALL_HOOK, "the AI's food purchase plan call")

  local its = scan(AOB_ADD_TO_ITS_TRIBE, "where the AI puts a unit in its troop")
  G.units = readOperand(its, ITS_UNIT_OWNER, "the unit array") - U.OWNER
  G.unitsThis = G.units - U.STATE_OFFSET
  G.players = readOperand(its, ITS_AI_TYPE, "the player array") - P.AI_TYPE
  G.tribes = readOperand(its, ITS_TRIBES, "the troop array")
  local remove = scan(AOB_REMOVE_FROM_TRIBE, "removeUnitFromTribe")
  G.tribeStride = readOperand(remove, REMOVE_STRIDE, "the troop size")

  local gift = scan(AOB_GIFT, "how an AI ally sends goods")
  G.buildings = readOperand(gift, GIFT_BUILDINGS, "the buildings state")
  local gain = readCallTarget(gift, GIFT_GAIN, "processResourceGain")
  local loss = readCallTarget(gift, GIFT_LOSS, "processResourceLoss")
  G.gameState = readOperand(gift, GIFT_GAME_STATE, "the game state")
  local sellPrice = readCallTarget(gift, GIFT_SELL_PRICE, "getSellPrice")
  G.goodsReceived = readOperand(gift, GIFT_RECEIVED, "the goods statistics")
  G.aivState = rd32(scan(AIV.AOB, "the AI castle plans") + AIV.OPERAND)
  G.castleDone = core.allocate(16, true)
  G.goodsSent = readOperand(gift, GIFT_SENT, "the goods statistics")
  local enough = scan(AOB_ENOUGH, "the AI's trade minimum test")

  local send = scan(AOB_SEND, "how an AI answers a call for help")
  if readOperand(send, SEND_STATE, "the help request") ~= G.players + P.REQUEST_STATE
      or readOperand(send, SEND_ASKER, "the help request") ~= G.players + P.ASKER then
    error(MODULE_NAME .. ": the player array is not laid out as the module expects")
  end
  local sendTroops = readCallTarget(send, SEND_TROOPS, "sendUnitsToPlayerIDsKeepIfPossible")
  F.send = core.exposeCode(sendTroops, 3, 1)
  local toKeep = readCallTarget(sendTroops, SEND_TO_KEEP, "sendUnitsToKeep")
  F.toKeep = core.exposeCode(toKeep, 3, 1)
  G.helpCall, G.sendTroops = send + SEND_TROOPS, sendTroops
  G.routeCalls = { sendTroops + SEND_MOVE, readCallTarget(toKeep, KEEP_COMMAND, "commandUnitsToLocation") + COMMAND_MOVE }
  if readOperand(sendTroops, CAMP_X, "the helper's camp") ~= G.players + P.CAMP_X
      or readOperand(sendTroops, CAMP_Y, "the helper's camp") ~= G.players + P.CAMP_Y then
    error(MODULE_NAME .. ": the player array is not laid out as the module expects")
  end

  local gate = scan(AOB_GATE, "the gate open / close logic") + GATE_SITE
  G.gateSite = gate
  G.gateTimer = readOperand(gate, GATE_TIMER, "the gate timer")
  G.buildingArray = G.gateTimer - B.TIMER
  if G.buildingArray ~= G.buildings + B.ARRAY
      or readOperand(gate, GATE_LINK, "the gate state") ~= G.buildingArray + B.LINK
      or readOperand(gate, GATE_STATE, "the gate state") ~= G.buildingArray + B.STATE then
    error(MODULE_NAME .. ": the building array is not laid out as the module expects")
  end
  expectBytes(gate + GATE_DONE[1], GATE_DONE[2], "the end of the gate logic")
  G.gateEnd = gate + GATE_DONE[1] + 6 + rd32(gate + GATE_DONE[1] + 2)
  local apply = readCallTarget(gate, GATE_APPLY, "applyGateOrDrawbridgeOpenCloseChange")

  local k2k = scan(AOB_KEEP_TO_KEEP, "the keep to keep test")
  G.area = readOperand(k2k, K2K_AREA, "the area map")
  local tileMap = rd32(scan(AOB_TILE_FLAGS, "the tile flags") + TILE_FLAGS_OPERAND) - MAP.FLAGS
  G.rows = tileMap + MAP.ROWS
  G.yOfTile = tileMap + MAP.Y_OF_TILE
  if G.area ~= tileMap + MAP.AREA then
    error(MODULE_NAME .. ": the map layers are not laid out as the module expects")
  end

  G.teams = rd32(scan(AOB_TEAMS, "the team table") + TEAMS_OPERAND)
  G.ticks = rd32(scan(AOB_TICKS, "the game tick counter") + TICKS_OPERAND)
  local date = scan(AOB_DATE, "the game date")
  G.year, G.month = rd32(date + DATE_YEAR), rd32(date + DATE_MONTH)

  F.enough = core.exposeCode(enough, 4, 1)
  G.enough = enough
  F.gain = core.exposeCode(gain, 4, 1)
  F.loss = core.exposeCode(loss, 5, 1)
  F.sellPrice = core.exposeCode(sellPrice, 4, 1)
  F.buyPrice = core.exposeCode(readCallTarget(scan(AOB_BUY, "the AI's purchase"), BUY_PRICE, "getBuyPrice"), 4, 1)
  F.requestGoods = core.exposeCode(scan(AOB_REQUEST_GOODS, "requestGoods"), 4, 1)
  G.requestHandler = scan(ENOUGH_GOLD.request, "the ally request command")
  -- The AI's "goods sent" speech (it plays only when the receiver is the player at this PC).
  -- (exposeCode counts the thiscall's this as an argument: this, sender, receiver)
  F.sentSpeech = core.exposeCode(readCallTarget(G.requestHandler, ENOUGH_GOLD.sentSpeech, "the goods sent speech"), 3, 1)
  if readOperand(scan(AOB_ACQUIRE, "the AI's wish list"), ACQUIRE_LIST, "the AI's wish list")
      ~= G.players + P.TO_ACQUIRE then
    error(MODULE_NAME .. ": the player array is not laid out as the module expects")
  end
  F.removeFromTribe = core.exposeCode(remove, 3, 1)
  F.addToItsTribe = core.exposeCode(its, 3, 1)
  F.addToTribe = core.exposeCode(readCallTarget(its, ITS_ADD_TO_TRIBE, "addUnitToTribe"), 3, 1)
  F.createTribe = core.exposeCode(scan(AOB_CREATE_TRIBE, "createTribeForPlayer"), 2, 1)
  G.move = scan(AOB_MOVE, "giveTribeMoveInstruction")
  F.move = core.exposeCode(G.move, 7, 1)
  for _, call in ipairs(G.routeCalls) do
    if readCallTarget(call, 0, "giveTribeMoveInstruction") ~= G.move then
      error(MODULE_NAME .. ": the help's move orders are not the code this module knows")
    end
  end
  F.apply = core.exposeCode(apply, 4, 1)
end

local function enable(self, config)
  config = config or {}
  O.goods = setting(config, "goods", "enabled") == true
  O.goodsWeak = setting(config, "goods", "weak") == true
  O.noPingPong = setting(config, "goods", "no_pingpong") == true
  O.useful = setting(config, "goods", "useful") == true
  O.protect = setting(config, "goods", "protect") == true
  O.giveShare = number(setting(config, "goods", "give_share"), 1, 100)
  O.rebuild = setting(config, "goods", "rebuild") == true
  O.gold = setting(config, "gold", "enabled") == true
  O.goldKeep = number(setting(config, "gold", "keep"), 0, 100000)
  O.goldShare = number(setting(config, "gold", "share"), 0, 100)
  O.goldAsk = setting(config, "gold", "ask") == true
  O.goldRecruit = setting(config, "gold", "recruit") == true
  O.goldPlayer = setting(config, "gold", "player") == true
  O.goldAfterCastle = setting(config, "gold", "after_castle") == true
  O.recruitBuffer = number(setting(config, "gold", "recruit_buffer"), 0, 5000)
  if O.goldShare == 0 then O.gold = false end
  O.help = setting(config, "help", "enabled") == true
  O.attackMove = setting(config, "help", "attack_move") == true
  O.stayMonths = number(setting(config, "help", "months"), 0, 120)
  O.recall = setting(config, "help", "recall") == "army" and "army" or "strong"
  O.army = setting(config, "army", "enabled") == true
  O.wholeForPlayer = setting(config, "army", "whole_for_player") == true
  O.armyShare = number(setting(config, "army", "share"), 0, 100)
  if O.armyShare == 0 then O.army = false end
  O.gates = setting(config, "gates", "enabled") == true
  O.onKeep = setting(config, "gates", "keep") == true
  O.log = setting(config, "diagnostics", "log") == true
  if not (O.goods or O.gold or O.goldAsk or O.goldRecruit or O.goldPlayer or O.help or O.army or O.gates or O.attackMove) then
    log(INFO, MODULE_NAME .. ": every part is off")
    return
  end

  local ok, problem = pcall(resolve)
  if not ok then
    log(WARNING, tostring(problem))
    return
  end

  local slots = core.allocate(8, true)
  local pad = core.allocateCode({ 0x90, 0x90, 0x90, 0x90, 0x90, 0xC3 })
  core.detourCode(function(registers)
    if not broken then
      G.aiState = rd32(slots + 4)
      local done, problem = pcall(update, rd32(slots))
      if not done then
        broken = true
        log(WARNING, MODULE_NAME .. ": stopped after an error: " .. tostring(problem))
      end
    end
    return registers
  end, pad, 5)
  local stub = core.allocateAssembly(STUB, {
    PLAYER = slots, THIS = slots + 4, PAD = pad, ORIGINAL_TARGET = G.original,
  })
  self.saved = { { address = G.site, bytes = core.readBytes(G.site, 5) } }
  core.writeCode(G.site, { 0xE8, core.itob(core.getRelativeAddress(G.site, stub, -5)) })

  if O.gates then
    G.gateFlags = core.allocate(B.MAX, true)
    local current = core.allocate(8, true)
    local gatePad = core.allocateCode({ 0x90, 0x90, 0x90, 0x90, 0x90, 0xC3 })
    core.detourCode(function(registers)
      local hold = 0
      if not broken then
        local done, result = pcall(function()
          checkLoad()
          return gateCheck(rd32(current))
        end)
        if done then
          hold = result
        else
          broken = true
          log(WARNING, MODULE_NAME .. ": stopped after an error: " .. tostring(result))
        end
      end
      wr32(current + 4, hold)
      return registers
    end, gatePad, 5)
    local gateStub = core.allocateAssembly(GATE_STUB, {
      MAX_BUILDINGS = B.MAX, FLAGS = G.gateFlags, CURRENT = current, HOLD = current + 4, PAD = gatePad,
      TIMER = G.gateTimer, RESUME = G.gateSite + GATE_SITE_SIZE, GATE_END = G.gateEnd,
    })
    table.insert(self.saved, { address = G.gateSite, bytes = core.readBytes(G.gateSite, GATE_SITE_SIZE) })
    core.writeCode(G.gateSite, { 0xE9, core.itob(core.getRelativeAddress(G.gateSite, gateStub, -5)), 0x90, 0x90 })
  end
  if O.attackMove then
    local flag = core.allocate(4, true)
    local helpStub = core.allocateAssembly(HELP_STUB, { FLAG = flag, SEND = G.sendTroops })
    local routeStub = core.allocateAssembly(ROUTE_STUB, { FLAG = flag, MOVE = G.move })
    local patches = { { G.helpCall, helpStub } }
    for _, call in ipairs(G.routeCalls) do table.insert(patches, { call, routeStub }) end
    for _, patch in ipairs(patches) do
      table.insert(self.saved, { address = patch[1], bytes = core.readBytes(patch[1], 5) })
      core.writeCode(patch[1], { 0xE8, core.itob(core.getRelativeAddress(patch[1], patch[2], -5)) })
    end
  end
  if O.goldPlayer then
    local site = G.enough + ENOUGH_GOLD.site
    for i, byte in ipairs(ENOUGH_GOLD.bytes) do
      if (core.readByte(site + i - 1) & 0xFF) ~= byte then
        error(MODULE_NAME .. ": the AI's gold refusal is not the code this module knows")
      end
    end
    local stride = readOperand(G.enough, ENOUGH_GOLD.stride, "the AI's trade minimum test")
    local resources = readOperand(G.enough, ENOUGH_GOLD.resources, "the AI's trade minimum test")
    local goldStub = core.allocateAssembly(GOLD_STUB, {
      GOLD = GOLD, PLAYER_DWORDS = stride, GOLD_ADDRESS = resources + GOLD * 4, KEEP = O.goldKeep,
      CASTLE_DONE = G.castleDone,
      GOODS = G.enough + ENOUGH_GOLD.goods,
    })
    table.insert(self.saved, { address = site, bytes = core.readBytes(site, ENOUGH_GOLD.size) })
    core.writeCode(site, { 0xE9, core.itob(core.getRelativeAddress(site, goldStub, -5)) })
    -- ...and the AI then really sends it, with its "goods sent" speech.
    local handler = G.requestHandler
    table.insert(self.saved, { address = handler, bytes = core.readBytes(handler, ENOUGH_GOLD.requestSize) })
    local original
    original = core.hookCode(function(sender, resource, amount, receiver)
      if resource + 1 == GOLD and isAI(sender) and castleDone(sender) then
        local ok, problem = pcall(function()
          local send = math.min(amount, gold(sender))
          if send <= 0 then return end
          sendGold(sender, receiver, send)     -- with the AI's "goods sent" message
          diag("player %d sends player %d %d gold", sender, receiver, send)
        end)
        if not ok then log(WARNING, MODULE_NAME .. ": " .. tostring(problem)) end
        return 0
      end
      return original(sender, resource, amount, receiver)
    end, handler, 4, 0, ENOUGH_GOLD.requestSize)
  end
  log(INFO, string.format("%s: on (goods %s, gold %s, help %s, attack-move %s, army %s%%, gates %s); hooked 0x%X",
    MODULE_NAME, O.goods and "on" or "off", O.gold and "on" or "off", O.help and "on" or "off",
    O.attackMove and "on" or "off", O.army and O.armyShare or 100, O.gates and "on" or "off", G.site))
end

local function disable(self, config)
  if self.saved ~= nil then
    for _, saved in ipairs(self.saved) do core.writeCode(saved.address, saved.bytes) end
    self.saved = nil
  end
end

return {
  enable = enable,
  disable = disable,
}
