--[[
    Buff tracking for trusts and alliance members.
    Part of Linktri's XivParty fork, based on XivParty by Tylas (see README.md for license).

    The server never sends buff lists for trusts or alliance members, so this module
    pieces them together from the battle messages the client receives:

        0x028 (action)         - who gained or lost what, and from which spell / ability
        0x029 (action message) - effects wearing off, KOs

    This is an estimate. It only knows what happened in range while the addon was loaded.
    It never sends anything to the server.
]]

local res = require('resources')

local tracker = {}
tracker.__index = tracker

local function set(...)
    local ret = {}
    for _, v in ipairs({...}) do ret[v] = true end
    return ret
end

-- message IDs, see windower/res/action_messages.lua --------------------------------------------

-- the action's param is the ID of the status gained by the target
local msgGain = set(82, 127, 141, 186, 194, 205, 203, 230, 236, 237, 242, 243, 266, 267, 268, 269, 270, 271, 272,
    277, 278, 279, 280, 319, 320, 375, 412, 645, 754, 755, 804)

-- the action's param is the ID of the status lost by the target
local msgLoss = set(64, 83, 123, 159, 204, 206, 321, 322, 341, 342, 343, 344, 350, 378, 531, 647, 805, 806)

-- subset of the above: natural expiration, as opposed to being removed by someone
local msgWearOff = set(64, 204, 206, 350, 531)

-- "actor uses ability" type messages, param is not a status. status is looked up from the ability instead
local msgAbility = set(100, 115, 116, 117, 118, 120, 121, 126, 131, 134, 143, 148, 150, 420, 421, 424, 441, 527,
    602, 667, 668, 669, 670, 671, 738)

local msgBust = 426 -- the corsair busts
local msgBustOther = 427 -- others losing the roll

-- target takes damage, param is the amount
local msgDamage = set(1, 2, 67, 77, 110, 157, 185, 197, 252, 264, 265, 317, 352, 353, 379, 413, 576, 577, 747)
local msgMeleeHit = set(1, 67)
local msgSpellDamage = set(2, 252, 264, 265)

local msgSteal = 453 -- actor steals the target's status

local msgKO = set(6, 20, 97, 113, 406, 605, 646)

-- additional effects (added to melee / ranged / weapon skill hits)
local msgAddGain = set(160, 164) -- target gains
local msgAddActorGain = 166
local msgAddLoss = 168 -- target loses
local msgSpikeGain = 374 -- actor gains

-- action categories which are the completion of an action (not the start)
local catFinish = set(1, 2, 3, 4, 5, 6, 11, 13, 14, 15)
local catAbility = set(6, 14, 15)

-- status IDs, see windower/res/buffs.lua --------------------------------------------------------

local statusBust = 309
local statusSilence = 6
local statusAmnesia = 16
local statusSleep = set(2, 19, 193) -- broken by damage
local statusCantAct = set(2, 7, 10, 19, 28, 193) -- whoever completes an action can't have these
local statusShadows = set(66, 444, 445, 446)

-- groups of statuses of which only one can be active at a time
local exclusiveGroups = {
    { 33, 13, 265, 581, 565 }, -- haste / slow / flurry
    { 134, 135 }, -- dia / bio
    { 100, 101, 102, 103, 104, 105 }, -- bar-element
    { 106, 107, 108, 109, 110, 111, 112, 286 }, -- bar-status
    { 94, 95, 96, 97, 98, 99, 277, 278, 279, 280, 281, 282 }, -- enspells
    { 34, 35, 38, 173 }, -- spikes
    { 119, 120, 121, 122, 123, 124, 125 }, -- boost / gain
    { 178, 179, 180, 181, 182, 183, 184, 185, 589, 590, 591, 592, 593, 594, 595, 596 }, -- storms
    { 66, 444, 445, 446 }, -- shadows
    { 358, 359, 401, 402 }, -- arts
    { 353, 354 }, -- hasso / seigan
    { 417, 418 }, -- afflatus
    { 420, 421 }, -- yonin / innin
    { 410, 411 }, -- saber / fan dance
    { 368, 369, 370 }, -- sambas
    { 187, 188 }, -- sublimation
    { 531, 535 } -- vallation / valiance
}

local statusGroup = {}
for index, group in ipairs(exclusiveGroups) do
    for _, status in ipairs(group) do statusGroup[status] = index end
end

-- runes are used up by these abilities: true = all, number = that many
local runeSpenders = { [344] = 1, [368] = true, [372] = true, [375] = true } -- swipe, lunge, gambit, rayke

-- limits ----------------------------------------------------------------------------------------

local maxSongsTrust = 2 -- songs per bard on the same target
local maxSongsPlayer = 5
local maxRolls = 2 -- rolls per corsair on the same target, a bust occupies a slot
local maxRunes = 3

-- Timeouts are only a safety net for wear off messages we never received, so they are generous.
-- Resources contain base durations, gear and job abilities can extend these a lot.
local durationFactorTrust = 2
local durationFactors = { song = 5.5, roll = 2.2, rune = 1.5, ability = 1.5, magic = 4 }
local durationGrace = 10 -- seconds
local unknownDebuffDuration = 180
local unknownBuffDuration = 900

-- Trusts with an aura. The game sends no messages for auras, so these are based on distance instead.
-- The aura affects the whole party including trusts. Names are spelled like in the party list, values are status IDs.
local auraTrusts = {
    ['Brygid'] = 548, -- CHR Boost
    ['Cornelia'] = 580, -- Haste
    ['Kupofried'] = 249, -- Dedication
    ['KuyinHathdenna'] = 553, -- Accuracy Boost
    ['Moogle'] = 541, -- Refresh
    ['Sakura'] = 539, -- Regen
    ['StarSibyl'] = 551 -- Magic Atk. Boost
}
local statusColureActive = 612 -- only shown on the trust with the aura
local auraRange = 12.5 -- yalms, 12 plus a bit for the size of the target
local auraRangeLeave = 13 -- slightly larger, prevents flickering at the edge

local memberTimeout = 120 -- forget members not seen for this long
local sharedDelay = 3 -- seconds our own buffs must be missing a shared song before it is removed from others

local function isDebuff(status)
    return status <= 31 or (status >= 128 and status <= 149) or status == 156 or status == 186 or
           (status >= 192 and status <= 194) or (status >= 565 and status <= 567)
end

local function isHostile(resource)
    local targets = resource and resource.targets
    if type(targets) == 'table' then -- the resources library converts the flags to a set of names
        return (targets['Enemy'] or false) and not (targets['Self'] or false)
    end
    if type(targets) == 'number' then
        return math.floor(targets / 32) % 2 == 1 and targets % 2 == 0
    end
    return false
end

-- construction ----------------------------------------------------------------------------------

function tracker.new()
    return setmetatable({
        members = {}, -- key: ID, value: { isTrust, entries, version, lastSeen, missing }
        selfId = nil,
        sequence = 0, -- running number, orders entries that arrive within the same second
        lastTick = 0,
        logFunc = nil -- optional function(text), for debugging
    }, tracker)
end

function tracker:clear()
    self.members = {}
end

-- trusts despawn when zoning, players keep their buffs
function tracker:zone()
    for id, member in pairs(self.members) do
        if member.isTrust then
            self.members[id] = nil
        end
    end
    self:unshare()
end

-- starts (or continues) tracking a trust or alliance member
function tracker:setMember(id, name, isTrust, now)
    local member = self.members[id]
    if not member then
        self.sequence = self.sequence + 1
        member = { entries = {}, version = self.sequence, missing = {} }
        self.members[id] = member
    end
    member.name = name
    member.isTrust = isTrust or false
    member.lastSeen = now
    return member
end

function tracker:removeMember(id)
    self.members[id] = nil
end

-- returns the list of status IDs and a version number which changes whenever the list does
function tracker:getBuffs(id)
    local member = self.members[id]
    if not member then return nil end

    local buffs = {}
    for _, entry in ipairs(member.entries) do
        buffs[#buffs + 1] = entry.status
    end
    return buffs, member.version
end

function tracker:getVersion(id)
    local member = self.members[id]
    return member and member.version
end

-- entry handling --------------------------------------------------------------------------------

function tracker:touch(member)
    self.sequence = self.sequence + 1
    member.version = self.sequence
end

function tracker:log(member, sign, status, info)
    if not self.logFunc then return end
    local buff = res.buffs[status]
    self.logFunc(string.format('%s %s %s (%d) %s', member.name or '?', sign, buff and buff.en or 'unknown', status, info or ''))
end

function tracker:removeAt(member, index, info)
    local entry = table.remove(member.entries, index)
    self:touch(member)
    self:log(member, '-', entry.status, info)
end

-- removes all entries for which func returns true
function tracker:removeWhere(member, func, info)
    for i = #member.entries, 1, -1 do
        if func(member.entries[i]) then
            self:removeAt(member, i, info)
        end
    end
end

-- removes the oldest entry for which func returns true. entries are always ordered by age
function tracker:removeOldest(member, func, info)
    for i, entry in ipairs(member.entries) do
        if func(entry) then
            self:removeAt(member, i, info)
            return true
        end
    end
    return false
end

-- removes the oldest entries until no more than max are left
function tracker:limit(member, max, func, info)
    local count = 0
    for _, entry in ipairs(member.entries) do
        if func(entry) then count = count + 1 end
    end
    while count > max do
        self:removeOldest(member, func, info)
        count = count - 1
    end
end

-- @param source table: kind, sourceId, actorId, duration, shared
function tracker:gain(member, status, source, now, info)
    if not status or status <= 0 or status == 255 or not res.buffs[status] then return end

    local kind = source.kind
    local key
    if kind == 'song' or kind == 'roll' then
        key = kind .. source.sourceId -- different songs can share the same status, recasting the same one overwrites it
    elseif kind == 'rune' then
        key = nil -- the same rune stacks
    else
        key = 'status' .. status
    end

    -- replace whatever this overwrites
    local group = statusGroup[status]
    self:removeWhere(member, function(entry)
        if key and entry.key == key then return true end
        return group and entry.group == group
    end, 'overwritten')

    -- estimate when to give up on this one
    local duration = source.duration
    if duration and duration > 0 then
        local factor = durationFactors[kind] or durationFactors.magic
        if source.fromTrust then factor = math.min(factor, durationFactorTrust) end
        duration = duration * factor + durationGrace
    elseif isDebuff(status) then
        duration = unknownDebuffDuration
    else
        duration = unknownBuffDuration
    end

    member.entries[#member.entries + 1] = {
        key = key,
        group = group,
        status = status,
        kind = kind,
        actorId = source.actorId,
        shared = source.shared, -- we received the same song or roll from the same action
        expires = now + duration
    }
    self:touch(member)
    self:log(member, '+', status, info)

    if kind == 'song' then
        self:limit(member, source.fromTrust and maxSongsTrust or maxSongsPlayer, function(entry)
            return entry.kind == 'song' and entry.actorId == source.actorId
        end, 'song limit')
    elseif kind == 'roll' then
        self:limit(member, maxRolls, function(entry)
            return entry.kind == 'roll' and entry.actorId == source.actorId
        end, 'roll limit')
    elseif kind == 'rune' then
        self:limit(member, maxRunes, function(entry) return entry.kind == 'rune' end, 'rune limit')
    end
end

function tracker:lose(member, status, info)
    if self:removeOldest(member, function(entry) return entry.status == status end, info) then return end

    -- the icon of shadows changes with their number, wear off can name a different one
    if statusShadows[status] then
        self:removeWhere(member, function(entry) return statusShadows[entry.status] end, info)
    end
end

function tracker:removeStatuses(member, statuses, info)
    self:removeWhere(member, function(entry) return statuses[entry.status] end, info)
end

function tracker:knockOut(member)
    self:removeWhere(member, function() return true end, 'KO')
end

-- stop comparing songs and rolls to our own. (optional) status limits this to a single status
function tracker:unshare(status)
    for _, member in pairs(self.members) do
        for _, entry in ipairs(member.entries) do
            if not status or entry.status == status then
                entry.shared = false
            end
        end
    end
end

-- packets ---------------------------------------------------------------------------------------

-- describes what a finished action applies, based on resources
local function getSource(act, isTrustActor)
    local source = { kind = 'magic', sourceId = act.param, actorId = act.actor_id, fromTrust = isTrustActor }

    if act.category == 4 then
        local spell = res.spells[act.param]
        if spell then
            source.resource = spell
            source.hostile = isHostile(spell)
            if spell.type == 'BardSong' and not source.hostile then
                source.kind = 'song'
            end
        end
    elseif catAbility[act.category] or act.category == 13 then
        local ability = res.job_abilities[act.param]
        if ability then
            source.resource = ability
            source.hostile = isHostile(ability)
            if ability.type == 'CorsairRoll' then
                source.kind = 'roll'
            elseif ability.type == 'Rune' then
                source.kind = 'rune'
            else
                source.kind = 'ability'
            end
        end
    end

    return source
end

-- @param act the action, as returned by windower.packets.parse_action
function tracker:handleAction(act, now)
    if not act or not catFinish[act.category] or not next(self.members) then return end

    local actor = self.members[act.actor_id]
    local info = string.format('[cat %d, id %d]', act.category, act.param or 0)

    -- whoever acts is not asleep, casters are not silenced, etc.
    if actor then
        self:removeStatuses(actor, statusCantAct, 'acted')
        if act.category == 4 then
            self:removeStatuses(actor, { [statusSilence] = true }, 'cast a spell')
        elseif act.category == 3 or act.category == 6 then
            self:removeStatuses(actor, { [statusAmnesia] = true }, 'used an ability')
        end

        local spend = act.category ~= 4 and catAbility[act.category] and runeSpenders[act.param]
        if spend == true then
            self:removeWhere(actor, function(entry) return entry.kind == 'rune' end, 'spent')
        elseif spend then
            for _ = 1, spend do
                self:removeOldest(actor, function(entry) return entry.kind == 'rune' end, 'spent')
            end
        end
    end

    local source = getSource(act, actor and actor.isTrust)

    -- did we receive this song or roll as well?
    if source.kind == 'song' or source.kind == 'roll' then
        for _, target in pairs(act.targets) do
            if target.id == self.selfId then
                for _, action in pairs(target.actions) do
                    if msgGain[action.message] or msgAbility[action.message] then source.shared = true end
                end
            end
        end
    end

    for _, target in pairs(act.targets) do
        local member = self.members[target.id]

        for _, action in pairs(target.actions) do
            local message, param = action.message, action.param

            if member then
                self:handleResult(member, message, param, act, source, now, info .. ' msg ' .. tostring(message))
            elseif target.id == self.selfId and msgLoss[message] and not msgWearOff[message] then
                self:unshare(param) -- ours was removed early, this says nothing about the others
            end

            if message == msgSteal and actor then
                self:gain(actor, param, { kind = 'ability', actorId = act.actor_id }, now, info)
            end

            -- additional effects and spikes
            local addMessage, addParam = action.add_effect_message, action.add_effect_param
            if action.has_add_effect and addMessage then
                local addSource = { kind = 'effect', actorId = act.actor_id }
                if member and msgAddGain[addMessage] then
                    self:gain(member, addParam, addSource, now, info .. ' add ' .. addMessage)
                elseif member and addMessage == msgAddLoss then
                    self:lose(member, addParam, info .. ' add ' .. addMessage)
                elseif actor and addMessage == msgAddActorGain then
                    self:gain(actor, addParam, addSource, now, info .. ' add ' .. addMessage)
                end
            end
            if action.has_spike_effect and actor and action.spike_effect_message == msgSpikeGain then
                self:gain(actor, action.spike_effect_param, { kind = 'effect', actorId = target.id }, now, info .. ' spikes')
            end
        end
    end
end

function tracker:handleResult(member, message, param, act, source, now, info)
    local resource = source.resource

    if msgDamage[message] and param and param > 0 then
        self:removeStatuses(member, statusSleep, 'took damage')
        if msgMeleeHit[message] then
            self:removeStatuses(member, statusShadows, 'was hit')
        end
    end

    if msgGain[message] then
        -- only trust the duration when the status is really the one from the spell or ability
        if resource and resource.status == param then
            source.duration = resource.duration
        else
            source.duration = nil
        end
        self:gain(member, param, source, now, info)

    elseif msgLoss[message] then
        self:lose(member, param, info)

    elseif message == msgSteal then
        self:lose(member, param, info)

    elseif msgAbility[message] then
        if catAbility[act.category] and resource and resource.status and not source.hostile then
            source.duration = resource.duration
            self:gain(member, resource.status, source, now, info)
        end

    elseif message == msgBust or message == msgBustOther then
        if source.kind == 'roll' then
            self:removeWhere(member, function(entry) return entry.key == 'roll' .. source.sourceId end, info)
            if message == msgBust then
                self:gain(member, statusBust, { kind = 'roll', sourceId = 'bust', actorId = act.actor_id, duration = 300 }, now, info)
            end
        end

    elseif msgSpellDamage[message] and source.hostile and act.category == 4 and resource.status then -- dia, bio, helix, etc.
        source.duration = resource.duration
        self:gain(member, resource.status, source, now, info)

    elseif msgKO[message] then
        self:knockOut(member)
    end
end

function tracker:handleMessage(targetId, message, param, now)
    if targetId == self.selfId then
        if msgLoss[message] and not msgWearOff[message] then self:unshare(param) end
        return
    end

    local member = self.members[targetId]
    if not member then return end

    local info = '[0x029] msg ' .. tostring(message)
    if msgKO[message] then
        self:knockOut(member)
    elseif msgLoss[message] then
        self:lose(member, param, info)
    elseif msgGain[message] and message ~= 203 then -- 203 is also used when a command fails because of a status
        self:gain(member, param, { kind = 'effect' }, now, info)
    end
end

-- auras -----------------------------------------------------------------------------------------

function tracker:setAura(member, key, status, active, info)
    for i, entry in ipairs(member.entries) do
        if entry.key == key then
            if not active then self:removeAt(member, i, info) end
            return
        end
    end

    if active then
        member.entries[#member.entries + 1] = { key = key, status = status, kind = 'aura', expires = math.huge }
        self:touch(member)
        self:log(member, '+', status, info)
    end
end

-- @param positions table of main party members, key: ID, value: { name, x, y, alive }
function tracker:updateAuras(positions)
    for auraName, auraStatus in pairs(auraTrusts) do
        local source
        for id, position in pairs(positions) do
            local member = self.members[id]
            if position.name == auraName and position.alive and member and member.isTrust then
                source = position
            end
        end

        local key = 'aura' .. auraName
        for id, member in pairs(self.members) do
            local position = positions[id]
            local active = false

            if source and position and position.alive then
                local dx, dy = position.x - source.x, position.y - source.y
                local distance = math.sqrt(dx * dx + dy * dy)

                active = distance <= auraRange
                if not active and distance <= auraRangeLeave then -- keep it if we already have it
                    for _, entry in ipairs(member.entries) do
                        if entry.key == key then active = true end
                    end
                end
            end

            self:setAura(member, key, auraStatus, active, '[aura]')
            self:setAura(member, key .. 'own', statusColureActive, source ~= nil and position == source, '[aura]')
        end
    end
end

-- regular updates -------------------------------------------------------------------------------

-- @param selfBuffs list of our own status IDs
-- @param selfAlive false when we are KO'd
function tracker:update(selfId, selfBuffs, selfAlive, now)
    self.selfId = selfId
    if not selfAlive then self:unshare() end

    if now - self.lastTick < 1 and now >= self.lastTick then return end
    self.lastTick = now

    local selfCounts = {}
    for _, status in pairs(selfBuffs or {}) do
        selfCounts[status] = (selfCounts[status] or 0) + 1
    end

    for id, member in pairs(self.members) do
        if now - member.lastSeen > memberTimeout then
            self.members[id] = nil
        else
            self:removeWhere(member, function(entry) return now >= entry.expires end, 'timed out')
            self:compareShared(member, selfCounts, now)
        end
    end
end

-- Songs overwriting other songs don't produce a message. But we do know our own buffs, so when a song or roll
-- that we received together disappears from us, it is gone for the others as well.
function tracker:compareShared(member, selfCounts, now)
    local shared = {}
    for _, entry in ipairs(member.entries) do
        if entry.shared then
            shared[entry.status] = (shared[entry.status] or 0) + 1
        end
    end

    for status in pairs(member.missing) do
        if not shared[status] then member.missing[status] = nil end
    end

    for status, count in pairs(shared) do
        if count > (selfCounts[status] or 0) then
            member.missing[status] = member.missing[status] or now
            if now - member.missing[status] >= sharedDelay then
                for _ = 1, count - (selfCounts[status] or 0) do
                    self:removeOldest(member, function(entry) return entry.shared and entry.status == status end, 'gone from self')
                end
                member.missing[status] = nil
            end
        else
            member.missing[status] = nil
        end
    end
end

return tracker
