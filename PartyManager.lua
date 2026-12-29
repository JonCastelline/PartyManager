--[[
Copyright 2026 Frodobald

Redistribution and use in source and binary forms, with or without modification, are permitted provided that the following conditions are met:

1. Redistributions of source code must retain the above copyright notice, this list of conditions and the following disclaimer.

2. Redistributions in binary form must reproduce the above copyright notice, this list of conditions and the following disclaimer in the documentation and/or other materials provided with the distribution.

3. Neither the name of the copyright holder nor the names of its contributors may be used to endorse or promote products derived from this software without specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS “AS IS” AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
]]

-- PartyManager Addon for Windower 4
-- Automates invites, trust management, and leveling coordination.

_addon.name = 'PartyManager'
_addon.author = 'Frodobald + BGP'
_addon.version = '1.4.0'
_addon.commands = {'partymanager', 'pm'}

require('luau')
local config = require('config')
local packets = require('packets')
local res = require('resources')
local pm_ui = require('partymanager_ui')

-- Default settings - Using strings for trust lists to ensure 100% reliability in persistence
local defaults = {}
defaults.enabled = true
defaults.whitelist = S{}
defaults.password = nil
defaults.max_carries = 5
defaults.max_healers = 2
defaults.max_dps = 3
defaults.puller = {
    name = nil,
    stop_cmd = '//trust stop',
    start_cmd = '//trust start'
}
defaults.trust_lists = {
    p1 = "", -- 1 PC (solo)
    p2 = "", -- 2 PCs
    p3 = "", -- 3 PCs
    p4 = "", -- 4 PCs
    p5 = ""  -- 5 PCs
}
defaults.sync_mode = 'sender' -- 'sender', 'fixed', 'lowest', or 'none'
defaults.sync_target = nil -- Fixed target name for 'fixed' mode
defaults.reply_msg = "Wait a moment, preparing for invite..."
defaults.auto_level_sync = false
defaults.auto_trust_resummon = false 
defaults.debug_mode = false
defaults.pessimistic_mode = false
defaults.relay_enabled = false

-- Dynamic Trust Settings
defaults.use_dynamic_trusts = true
defaults.trust_priority = {
    "Koru-Moru", "Sylvie (UC)", "Qultada", "Monberaux", "Ulmia"
}
-- Store roles as a list of objects to be XML-safe
defaults.trust_roles = {
    {name = "Koru-Moru", role = "RDM"},
    {name = "Sylvie (UC)", role = "GEO"},
    {name = "Qultada", role = "COR"},
    {name = "Monberaux", role = "HEALER"},
    {name = "Ulmia", role = "BRD"},
}
defaults.job_roles = {
    [1]  = "DPS",     -- WAR
    [2]  = "DPS",     -- MNK
    [3]  = "HEALER",  -- WHM
    [4]  = "DPS",     -- BLM
    [5]  = "RDM",     -- RDM
    [6]  = "DPS",     -- THF
    [7]  = "TANK",    -- PLD
    [8]  = "DPS",     -- DRK
    [9]  = "DPS",     -- BST
    [10] = "BRD",     -- BRD
    [11] = "DPS",     -- RNG
    [12] = "DPS",     -- SAM
    [13] = "DPS",     -- NIN
    [14] = "DPS",     -- DRG
    [15] = "DPS",     -- SMN
    [16] = "DPS",     -- BLU
    [17] = "COR",     -- COR
    [18] = "DPS",     -- PUP
    [19] = "DPS",     -- DNC
    [20] = "DPS",     -- SCH
    [21] = "GEO",     -- GEO
    [22] = "TANK",    -- RUN
}

local settings = config.load(defaults)

-- State Machine Variables
local states = {
    IDLE = 0,
    REPLYING = 1,
    STOPPING_PULLER = 2,
    WAITING_FOR_COMBAT = 3,
    DISMISSING_TRUSTS = 4,
    INVITING = 5,
    WAITING_FOR_JOIN = 6,
    TARGETING_FOR_SYNC = 7,
    WAITING_FOR_SYNC_OFF = 8,
    SYNCING = 9,
    SUMMONING_TRUSTS = 10,
    STARTING_PULLER = 11
}

local current_state = states.IDLE
local state_names = {}
for k, v in pairs(states) do state_names[v] = k end

local target_player = nil
local last_action_time = 0
local trust_summon_initial = true
local trust_summon_index = 1
local last_status = 0
local initial_pc_count = 1
local invite_time = 0
local trust_summon_attempt_time = 0
local last_pc_count = 1
local sync_off_time = 0
local last_msg_time = 0 -- For periodic messages
local active_sync_target = nil

-- Party member data tracking
local party_data = {}
local pending_departures = {}
local last_self_memory_jp = nil

----------------------------------------------------------------------
-- HELPERS
----------------------------------------------------------------------

local function clean(s)
    if not s then return '' end
    return s:gsub('%z', ''):trim()
end

local function normalize(name)
    local cleaned = clean(name)
    if not cleaned or cleaned == '' then return nil end
    return cleaned:lower():ucfirst()
end

local function is_town_zone(zone_id)
    if not zone_id or zone_id == 0 then return false end
    local z = res.zones and res.zones[zone_id]
    return not (z and z.can_pet)
end

local function is_in_town()
    local info = windower.ffxi.get_info()
    if not info or not info.logged_in then return true end
    if info.mog_house then return true end
    return is_town_zone(info.zone)
end

-- Build trust name set from resources for 100% reliable identification
local trust_names = {}
if res and res.spells then
    for _, spell in pairs(res.spells) do
        if spell.type == 'Trust' then
            if spell.party_name then
                trust_names[spell.party_name:lower()] = true
            end
            if spell.en then
                trust_names[spell.en:lower()] = true
            end
        end
    end
end

local function is_trust(name)
    if not name then return false end
    local clean_name = name:lower()
    if trust_names[clean_name] then return true end
    local base_name = clean_name:gsub(' %(.+%)$', ''):gsub(' ii$', ''):gsub(' iii$', '')
    return trust_names[base_name] == true
end

local function is_pc(m)
    if not m or not m.name or m.name == '' then return false end
    if is_trust(m.name) then return false end
    if m.mob and m.mob.is_npc then return false end
    return true
end

local function is_party_member(name)
    local party = windower.ffxi.get_party()
    if not party then return false end
    local name_norm = normalize(name)
    for i = 0, 5 do
        local m = party['p' .. i]
        if m and m.name and normalize(m.name) == name_norm then
            return true
        end
    end
    return false
end

local function log_packet(text)
    local f = io.open(windower.addon_path .. 'packet_debug.log', 'a')
    if f then
        f:write(os.date('%Y-%m-%d %H:%M:%S') .. ' | ' .. text .. '\n')
        f:close()
    end
end

local function dump_packet_fields(p)
    local fields = {}
    for k, v in pairs(p) do
        fields[#fields+1] = tostring(k) .. ': ' .. tostring(v)
    end
    table.sort(fields)
    return table.concat(fields, ', ')
end

local function update_self_job_points(player)
    if not player or not player.name then return false end
    local my_name = normalize(player.name)
    if not my_name then return false end

    party_data[my_name] = party_data[my_name] or {}
    local entry = party_data[my_name]
    local changed = false

    local new_job = player.main_job_id
    local job_changed = false
    if new_job and entry.main_job ~= new_job then
        if entry.main_job ~= nil then
            entry.master_level = player.master_level or 0
            entry.job_points = nil
            entry.is_master = nil
            last_self_memory_jp = nil
            job_changed = true
        end
        entry.main_job = new_job
        changed = true
    end

    local my_ml = player.master_level or 0
    if entry.master_level == nil or my_ml > entry.master_level then
        entry.master_level = my_ml
        changed = true
    end

    local jp_val = entry.job_points
    local is_master = (entry.master_level or 0) > 0

    if player.job_points and player.main_job then
        local job_data = player.job_points[player.main_job:lower()]
        if job_data then
            local mem_jp = job_data.jp
            if job_changed or entry.job_points == nil or mem_jp ~= last_self_memory_jp then
                jp_val = mem_jp
            end
            last_self_memory_jp = mem_jp
            if (job_data.jp_spent or 0) >= 2100 then
                is_master = true
            end
        end
    end

    if entry.job_points ~= jp_val or entry.is_master ~= is_master then
        entry.job_points = jp_val
        entry.is_master = is_master
        changed = true
    end

    return changed
end

local function populate_initial_party_data()
    local player = windower.ffxi.get_player()
    if player then
        local my_name = normalize(player.name)
        party_data[my_name] = party_data[my_name] or {}
        
        local old_job = party_data[my_name].main_job
        local new_job = player.main_job_id
        local job_changed = (old_job ~= nil and old_job ~= new_job)
        
        party_data[my_name].main_job = new_job
        party_data[my_name].main_level = player.main_job_level
        party_data[my_name].sub_job = player.sub_job_id
        party_data[my_name].sub_level = player.sub_job_level
        
        local my_ml = player.master_level or 0
        local cached_my_ml = party_data[my_name].master_level or 0
        if job_changed or party_data[my_name].master_level == nil or my_ml > cached_my_ml then
            party_data[my_name].master_level = my_ml
        end
        if job_changed then
            party_data[my_name].job_points = nil
            party_data[my_name].is_master = nil
        end
        update_self_job_points(player)
    end

    local party = windower.ffxi.get_party()
    if not party then return end

    local targets_to_check = {}

    for i = 1, 5 do
        local m = party['p' .. i]
        if is_pc(m) then
            local name = normalize(m.name)
            party_data[name] = party_data[name] or {}
            if m.job then
                local old_job = party_data[name].main_job
                if old_job ~= m.job then
                    if old_job ~= nil then
                        party_data[name].master_level = nil
                        party_data[name].job_points = nil
                        party_data[name].is_master = nil
                    end
                    party_data[name].main_job = m.job
                end
            end
            
            if m.id and m.id ~= 0 then
                local mob = windower.ffxi.get_mob_by_id(m.id)
                local idx = mob and mob.index or 0
                targets_to_check[#targets_to_check + 1] = {id = m.id, index = idx}
            end
        end
    end
    pm_ui.update()

    -- Trigger silent checks with a delay between each check to prevent packet spam
    -- Only run packet query if relay output is enabled to avoid unnecessary server traffic
    if settings.relay_enabled and #targets_to_check > 0 then
        coroutine.schedule(function()
            for _, t in ipairs(targets_to_check) do
                -- Double check target is still in party
                local current_party = windower.ffxi.get_party()
                local is_still_in_party = false
                if current_party then
                    for i = 1, 5 do
                        local m = current_party['p' .. i]
                        if m and m.id == t.id then
                            is_still_in_party = true
                            break
                        end
                    end
                end
                
                if is_still_in_party then
                    local p = packets.new('outgoing', 0x0DD, {
                        ['Target'] = t.id,
                        ['Target Index'] = t.index,
                        ['Check Type'] = 0,
                    })
                    packets.inject(p)
                end
                coroutine.sleep(2.0)
            end
        end, 1.0)
    end
end

local function get_pc_count()
    local party = windower.ffxi.get_party()
    if not party then return 0 end
    local count = 0
    for i = 0, 5 do
        local m = party['p' .. i]
        if is_pc(m) then
            count = count + 1
        end
    end
    return count
end

local function move_table_item(t, name, new_pos)
    local old_pos = nil
    for i, v in ipairs(t) do
        if v:lower() == name:lower() then
            old_pos = i
            break
        end
    end
    if not old_pos then return false end
    
    local item = table.remove(t, old_pos)
    new_pos = math.max(1, math.min(#t + 1, new_pos))
    table.insert(t, new_pos, item)
    return true
end

local function get_carry_count()
    local party = windower.ffxi.get_party()
    if not party then return 0 end
    local count = 0
    for i = 0, 5 do
        local m = party['p' .. i]
        if is_pc(m) then
            local data = party_data[normalize(m.name)]
            if data and data.is_carry then
                count = count + 1
            end
        end
    end
    return count
end

local function get_role_for_job(job_id)
    if not job_id or job_id == 0 then return nil end
    return settings.job_roles[job_id] or settings.job_roles[tostring(job_id)]
end

local function get_role_count(role_name)
    local party = windower.ffxi.get_party()
    if not party then return 0 end
    local count = 0
    
    -- Check Self
    local player = windower.ffxi.get_player()
    if player then
        local my_name = normalize(player.name)
        local data = party_data[my_name]
        local my_role = nil
        if data and data.is_carry then
            -- Carry does not count toward role coverage
        else
            if data and data.requested_role then
                my_role = data.requested_role
            else
                my_role = get_role_for_job(player.main_job_id)
            end
        end
        if my_role == role_name then
            count = count + 1
        end
    end

    -- Check other PCs
    for i = 1, 5 do
        local m = party['p' .. i]
        if is_pc(m) then
            local name = normalize(m.name)
            local data = party_data[name]
            
            if not (data and data.is_carry) then
                local role = nil
                if data and data.requested_role then
                    role = data.requested_role
                else
                    role = get_role_for_job(m.job)
                    if not role and data and data.main_job then
                        role = get_role_for_job(data.main_job)
                    end
                end
                
                if role == role_name then
                    count = count + 1
                end
            end
        end
    end
    return count
end

local function is_party_in_combat()
    local party = windower.ffxi.get_party()
    if not party then return false end
    
    local party_ids = {}
    for i = 0, 5 do
        local m = party['p' .. i]
        if m and m.id and m.id ~= 0 then
            party_ids[m.id] = m.name
            -- Check if anyone is actively engaged (weapons out)
            if m.mob and m.mob.status == 1 then
                return true
            end
        end
    end
    
    local mob_array = windower.ffxi.get_mob_array()
    for _, mob in pairs(mob_array) do
        -- Only count as combat if mob is alive and claimed by our party
        if mob.hpp > 0 and mob.claim_id ~= 0 and party_ids[mob.claim_id] then
            return true
        end
    end
    return false
end

-- Supports semicolon-chained commands (e.g. "trust set AutoPullMode Auto;wait 1;input /autotarget on").
-- For remote pullers, each command is sent individually while wait segments stay local.
local function send_puller_cmd(cmd)
    if not cmd or cmd == '' then return end
    local player = windower.ffxi.get_player()
    if not player then return end
    
    local player_name = player.name:lower()
    local puller_name = settings.puller.name and settings.puller.name:lower() or player_name
    
    local clean_cmd = cmd:gsub('^/+', '')
    if puller_name == player_name then
        windower.send_command(clean_cmd)
    else
        local parts = {}
        for part in clean_cmd:gmatch('[^;]+') do
            local trimmed = part:match('^%s*(.-)%s*$'):gsub('^/+', '')
            if trimmed ~= '' then
                if trimmed:lower():match('^wait%s+') then
                    table.insert(parts, trimmed)
                else
                    table.insert(parts, 'input /console send ' .. settings.puller.name .. ' ' .. trimmed)
                end
            end
        end
        if #parts > 0 then
            windower.send_command(table.concat(parts, ';'))
        end
    end
end

local function are_trusts_out()
    local party = windower.ffxi.get_party()
    if not party then return false end
    for i = 1, 5 do
        local m = party['p' .. i]
        if m and m.name and m.name ~= '' and (is_trust(m.name) or (m.mob and m.mob.is_npc)) then
            return true
        end
    end
    return false
end

local function cleanup_party_data()
    local party = windower.ffxi.get_party()
    if not party then return end
    
    local current_members = {}
    for i = 0, 5 do
        local m = party['p' .. i]
        if is_pc(m) then
            current_members[normalize(m.name)] = true
        end
    end
    
    for name, _ in pairs(party_data) do
        if not current_members[name] or is_trust(name) then
            party_data[name] = nil
        end
    end
end

local function is_trust_in_party(name)
    local party = windower.ffxi.get_party()
    if not party then return false end
    local base_name = name:gsub(' %(.+%)$', ''):gsub(' II$', ''):gsub(' III$', ''):lower()
    for i = 1, 5 do
        local m = party['p' .. i]
        if m and m.name then
            local party_member_name = m.name:lower()
            if party_member_name == base_name or party_member_name == name:lower() then
                return true
            end
        end
    end
    return false
end

local function get_trust_list(pc_count)
    local key = 'p' .. tostring(pc_count)
    local str = settings.trust_lists[key]
    if not str or str == "" then return {} end
    
    local list = str:split(',')
    local clean_list = {}
    for _, n in ipairs(list) do
        local name = n:trim()
        if name ~= "" then
            table.insert(clean_list, name)
        end
    end
    return clean_list
end

local function get_lowest_ml_pc()
    local party = windower.ffxi.get_party()
    if not party then return nil end
    
    local lowest_ml = 999
    local lowest_name = nil
    
    for i = 0, 5 do
        local m = party['p' .. i]
        if is_pc(m) then
            local data = party_data[normalize(m.name)]
            if data and data.master_level and data.master_level >= 0 then
                if data.master_level < lowest_ml then
                    lowest_ml = data.master_level
                    lowest_name = normalize(m.name)
                end
            end
        end
    end
    
    return lowest_name
end

local function get_current_sync_target()
    -- Check if player has the Level Sync buff (269)
    local player = windower.ffxi.get_player()
    if not player or not player.buffs then
        active_sync_target = nil
        return nil
    end
    
    local has_sync_buff = false
    for _, buff_id in ipairs(player.buffs) do
        if buff_id == 269 then
            has_sync_buff = true
            break
        end
    end
    
    if not has_sync_buff then
        active_sync_target = nil
        return nil
    end
    
    -- If we have the buff but active_sync_target is nil (e.g. after a reload),
    -- return a special name "Unknown" to trigger a mismatch and force a desync.
    if not active_sync_target then
        return "Unknown"
    end
    
    return active_sync_target
end


local function get_dynamic_trust_list(force_verbose, override_pc_roles, override_pc_count)
    local pc_count = override_pc_count or get_pc_count()
    local slots_available = 6 - pc_count
    if slots_available <= 0 then return {} end

    local verbose = force_verbose or settings.debug_mode
    local covered_roles = {}
    
    if override_pc_roles then
        for k, v in pairs(override_pc_roles) do
            covered_roles[k] = v
        end
    else
        -- Check Self
        local player = windower.ffxi.get_player()
        if player then
            local my_name = normalize(player.name)
            local data = party_data[my_name]
            local role = nil
            local source = 'get_player()'
            
            if data and data.is_carry then
                if verbose then windower.add_to_chat(200, 'PartyManager: [DEBUG] PC: ' .. my_name .. ' (Self) (Carry) - Skipping role detection.') end
            else
                if data and data.requested_role then
                    role = data.requested_role
                    source = 'Override'
                else
                    role = get_role_for_job(player.main_job_id)
                end
                if verbose then
                    windower.add_to_chat(200, 'PartyManager: [DEBUG] PC: ' .. my_name .. ' (Self) JobID: ' .. tostring(player.main_job_id) .. ' -> Role: ' .. (role or 'None') .. ' (Source: ' .. source .. ')')
                end
                if role then covered_roles[role] = true end
            end
        end

        -- Check other PCs
        local party = windower.ffxi.get_party()
        if party then
            for i = 1, 5 do
                local m = party['p' .. i]
                if is_pc(m) then
                    local name = normalize(m.name)
                    local data = party_data[name]
                    
                    local debug_str = 'PartyManager: [DEBUG] PC: ' .. name
                    
                    if data and data.is_carry then
                        if verbose then windower.add_to_chat(200, debug_str .. ' (Carry) - Skipping role detection.') end
                    else
                        local job_id = m.job
                        local role = get_role_for_job(job_id)
                        local source = 'get_party()'
                        
                        if not role and data and data.main_job then
                            job_id = data.main_job
                            role = get_role_for_job(job_id)
                            source = '0x0DD'
                        end
                        
                        if data and data.requested_role then
                            role = data.requested_role
                            source = 'Flag'
                        end
                        
                        if verbose then
                            windower.add_to_chat(200, debug_str .. ' JobID: ' .. tostring(job_id or 0) .. ' -> Role: ' .. (role or 'None') .. ' (Source: ' .. source .. ')')
                        end
                        
                        if role then covered_roles[role] = true end
                    end
                end
            end
        end
    end

    -- Identify missing core roles that we MUST fill
    local needs_healer = not covered_roles["HEALER"]
    local needs_dps = not covered_roles["DPS"]
    local needs_support = not (covered_roles["BRD"] or covered_roles["GEO"] or covered_roles["COR"] or covered_roles["RDM"] or covered_roles["SUPPORT"])
    
    local list = {}
    local selected_roles = {}
    
    -- Helper to get a trust's role
    local function get_trust_role(trust_name)
        for _, entry in ipairs(settings.trust_roles) do
            if entry.name == trust_name then return entry.role end
        end
        return nil
    end

    -- Phase 1: Try to fill required/missing core roles first
    -- Only do this if we actually have unfilled core roles and trust slots available
    if (needs_healer or needs_dps or needs_support) and slots_available > 0 then
        for _, trust_name in ipairs(settings.trust_priority) do
            if #list >= slots_available then break end
            
            local role = get_trust_role(trust_name)
            local is_needed = false
            
            if role == "HEALER" and needs_healer then
                is_needed = true
                needs_healer = false
            elseif role == "DPS" and needs_dps then
                is_needed = true
                needs_dps = false
            elseif (role == "BRD" or role == "GEO" or role == "COR" or role == "RDM" or role == "SUPPORT") and needs_support then
                is_needed = true
                needs_support = false
            end
            
            if is_needed then
                table.insert(list, trust_name)
                if role and role ~= 'None' then
                    selected_roles[role] = true
                end
            end
        end
    end

    -- Phase 2: Fill remaining slots using standard priority
    for _, trust_name in ipairs(settings.trust_priority) do
        if #list >= slots_available then break end
        
        -- Check if already added in Phase 1
        local already_selected = false
        for _, name in ipairs(list) do
            if name == trust_name then already_selected = true break end
        end
        
        if not already_selected then
            local role = get_trust_role(trust_name)
            
            -- If the role is not covered by PCs OR by already selected trusts, or if it's 'None'
            local role_covered = false
            if role and role ~= 'None' then
                role_covered = covered_roles[role] or selected_roles[role]
            end
            
            if not role or role == 'None' or not role_covered then
                table.insert(list, trust_name)
                if role and role ~= 'None' then
                    selected_roles[role] = true
                end
            end
        end
    end
    
    return list
end

local function validate_composition(new_player_role, is_carry)
    local current_pc_count = get_pc_count()
    local next_pc_count = current_pc_count + 1
    
    if next_pc_count > 6 then return false, "Party is full." end
    
    -- Roles covered by human PCs after join
    local covered_by_pcs = {}
    
    -- Add self
    local player = windower.ffxi.get_player()
    if player then
        local my_name = normalize(player.name)
        local data = party_data[my_name]
        local self_role = nil
        if data and data.is_carry then
            -- Carry
        else
            if data and data.requested_role then
                self_role = data.requested_role
            else
                self_role = get_role_for_job(player.main_job_id)
            end
        end
        if self_role then covered_by_pcs[self_role] = true end
    end
    
    -- Add existing other PCs
    local party = windower.ffxi.get_party()
    for i = 1, 5 do
        local m = party['p' .. i]
        if is_pc(m) then
            local name = normalize(m.name)
            local data = party_data[name]
            if not (data and data.is_carry) then
                local role = nil
                if data and data.requested_role then
                    role = data.requested_role
                else
                    role = get_role_for_job(m.job)
                    if not role and data and data.main_job then
                        role = get_role_for_job(data.main_job)
                    end
                end
                if role then covered_by_pcs[role] = true end
            end
        end
    end
    
    -- Add the new player (if not carry)
    if not is_carry and new_player_role then
        covered_by_pcs[new_player_role] = true
    end
    
    -- Now simulate trust selection
    local simulated_trusts = {}
    local slots = 6 - next_pc_count
    
    if settings.use_dynamic_trusts then
        simulated_trusts = get_dynamic_trust_list(false, covered_by_pcs, next_pc_count)
    else
        local fixed_list = get_trust_list(next_pc_count)
        for _, n in ipairs(fixed_list) do table.insert(simulated_trusts, n) end
    end
    
    -- Combine PC roles and Trust roles for final check
    local final_coverage = {}
    for k,v in pairs(covered_by_pcs) do final_coverage[k] = v end
    
    for _, tname in ipairs(simulated_trusts) do
        for _, entry in ipairs(settings.trust_roles) do
            if entry.name == tname then
                if entry.role and entry.role ~= 'None' then
                    final_coverage[entry.role] = true
                end
                break
            end
        end
    end
    
    -- Check minimums
    local has_healer = final_coverage["HEALER"]
    local has_dps = final_coverage["DPS"]
    local has_support = final_coverage["BRD"] or final_coverage["GEO"] or final_coverage["COR"] or final_coverage["RDM"] or final_coverage["SUPPORT"]
    
    if not has_healer then return false, "This would leave the party without a healer." end
    if not has_support then return false, "This would leave the party without support." end
    if not has_dps then return false, "This would leave the party without a damage dealer." end
    
    return true
end

-- UI INITIALIZATION
----------------------------------------------------------------------
pm_ui.init(
    settings,
    function()
        return {
            name = state_names[current_state] or 'UNKNOWN',
            target = target_player,
        }
    end,
    get_pc_count,
    function() return windower.ffxi.get_party() end,
    party_data
)

local write_state_json

----------------------------------------------------------------------
-- COMMAND HANDLER
----------------------------------------------------------------------

windower.register_event('addon command', function(command, ...)
    command = command and command:lower() or 'status'
    local args = {...}

    if command == 'on' then
        settings.enabled = true
        settings:save()
        windower.add_to_chat(200, 'PartyManager: Enabled.')
        pm_ui.update()
    elseif command == 'off' then
        settings.enabled = false
        settings:save()
        windower.add_to_chat(200, 'PartyManager: Disabled.')
        pm_ui.update()
    elseif command == 'whitelist' then
        local sub = args[1] and args[1]:lower()
        local name = normalize(args[2])
        if sub == 'add' and name then
            settings.whitelist:add(name)
            settings:save()
            windower.add_to_chat(200, 'PartyManager: Added ' .. name .. ' to whitelist.')
            pm_ui.update()
        elseif sub == 'rm' and name then
            settings.whitelist:remove(name)
            settings:save()
            windower.add_to_chat(200, 'PartyManager: Removed ' .. name .. ' from whitelist.')
            pm_ui.update()
        end
    elseif command == 'puller' then
        local sub = args[1] and args[1]:lower()
        local val = args[2]
        if sub == 'name' then
            settings.puller.name = val
            settings:save()
            windower.add_to_chat(200, 'PartyManager: Puller set to ' .. (val or 'Self') .. '.')
            pm_ui.update()
        elseif sub == 'stop' then
            settings.puller.stop_cmd = val
            settings:save()
            windower.add_to_chat(200, 'PartyManager: Puller stop command set to ' .. val .. '.')
            pm_ui.update()
        elseif sub == 'start' then
            settings.puller.start_cmd = val
            settings:save()
            windower.add_to_chat(200, 'PartyManager: Puller start command set to ' .. val .. '.')
            pm_ui.update()
        end
    elseif command == 'sync' then
        local sub = args[1] and args[1]:lower()
        if sub == 'mode' then
            local mode = args[2] and args[2]:lower()
            if mode == 'sender' or mode == 'fixed' or mode == 'lowest' or mode == 'none' then
                settings.sync_mode = mode
                settings:save()
                windower.add_to_chat(200, 'PartyManager: Sync mode set to ' .. mode .. '.')
                pm_ui.update()
            else
                windower.add_to_chat(200, 'PartyManager: Invalid sync mode. Use sender, fixed, lowest, or none.')
            end
        elseif sub == 'target' then
            local target = normalize(args[2])
            if target then
                settings.sync_target = target
                settings:save()
                windower.add_to_chat(200, 'PartyManager: Sync target set to ' .. target .. '.')
                pm_ui.update()
            else
                windower.add_to_chat(200, 'PartyManager: Please specify a sync target name.')
            end
        end
    elseif command == 'carrylimit' then
        local val = tonumber(args[1])
        if val and val >= 0 and val <= 5 then
            settings.max_carries = val
            settings:save()
            windower.add_to_chat(200, 'PartyManager: Max Carry PCs set to ' .. val .. '.')
            pm_ui.update()
        else
            windower.add_to_chat(200, 'PartyManager: Invalid limit. Use 0-5.')
        end
    elseif command == 'healerlimit' then
        local val = tonumber(args[1])
        if val and val >= 0 and val <= 5 then
            settings.max_healers = val
            settings:save()
            windower.add_to_chat(200, 'PartyManager: Max Healer PCs set to ' .. val .. '.')
            pm_ui.update()
        else
            windower.add_to_chat(200, 'PartyManager: Invalid limit. Use 0-5.')
        end
    elseif command == 'dpslimit' then
        local val = tonumber(args[1])
        if val and val >= 0 and val <= 5 then
            settings.max_dps = val
            settings:save()
            windower.add_to_chat(200, 'PartyManager: Max DPS PCs set to ' .. val .. '.')
            pm_ui.update()
        else
            windower.add_to_chat(200, 'PartyManager: Invalid limit. Use 0-5.')
        end
    elseif command == 'password' then
        local val = args[1]
        settings.password = val
        settings:save()
        windower.add_to_chat(200, 'PartyManager: Password set to ' .. (val or '(none)') .. '.')
        pm_ui.update()
    elseif command == 'relay' then
        local sub = args[1] and args[1]:lower()
        if sub == 'on' then
            settings.relay_enabled = true
            settings:save()
            windower.add_to_chat(200, 'PartyManager: Relay output enabled.')
            populate_initial_party_data()
            write_state_json('STATUS_SNAPSHOT', 'Relay output enabled.')
        elseif sub == 'off' then
            settings.relay_enabled = false
            settings:save()
            windower.add_to_chat(200, 'PartyManager: Relay output disabled.')
        else
            windower.add_to_chat(200, 'PartyManager: Relay output is ' .. (settings.relay_enabled and 'ON' or 'OFF') .. '. Use: //pm relay on/off')
        end
    elseif command == 'trust' then
        local pc_count_num = tonumber(args[1])
        local sub = args[2] and args[2]:lower()
        local name = args[3]
        
        if pc_count_num then
            local key = 'p' .. tostring(pc_count_num)
            local list = get_trust_list(pc_count_num)
            
            if sub == 'add' and name then
                if pc_count_num + #list < 6 then
                    table.insert(list, name)
                    settings.trust_lists[key] = table.concat(list, ',')
                    settings:save()
                    windower.add_to_chat(200, 'PartyManager: Added ' .. name .. ' to trust set for ' .. pc_count_num .. ' PCs.')
                    pm_ui.update()
                else
                    windower.add_to_chat(200, 'PartyManager: Error - Limit reached (Max ' .. (6 - pc_count_num) .. ').')
                end
            elseif sub == 'clear' then
                settings.trust_lists[key] = ""
                settings:save()
                windower.add_to_chat(200, 'PartyManager: Cleared trust set for ' .. pc_count_num .. ' PCs.')
                pm_ui.update()
            elseif sub == 'list' then
                if #list > 0 then
                    windower.add_to_chat(200, 'PartyManager: Trusts for ' .. pc_count_num .. ' PCs: ' .. table.concat(list, ", "))
                else
                    windower.add_to_chat(200, 'PartyManager: No trusts defined for ' .. pc_count_num .. ' PCs.')
                end
            end
        elseif not args[1] or args[1]:lower() == 'list' then
            windower.add_to_chat(200, 'PartyManager: Current Trust Sets:')
            for i = 1, 5 do
                local list = get_trust_list(i)
                if #list > 0 then
                    windower.add_to_chat(200, '  ' .. i .. ' PCs: ' .. table.concat(list, ", "))
                end
            end
        end
    elseif command == 'resummon' then
        local val = args[1] and args[1]:lower()
        if val == 'on' then
            settings.auto_trust_resummon = true
        elseif val == 'off' then
            settings.auto_trust_resummon = false
        end
        settings:save()
        windower.add_to_chat(200, 'PartyManager: Auto Trust Resummon: ' .. (settings.auto_trust_resummon and 'ON' or 'OFF'))
    elseif command == 'dynamic' then
        local val = args[1] and args[1]:lower()
        if val == 'on' then
            settings.use_dynamic_trusts = true
        elseif val == 'off' then
            settings.use_dynamic_trusts = false
        end
        settings:save()
        windower.add_to_chat(200, 'PartyManager: Use Dynamic Trusts: ' .. (settings.use_dynamic_trusts and 'ON' or 'OFF'))
    elseif command == 'debug' then
        local val = args[1] and args[1]:lower()
        if val == 'on' then
            settings.debug_mode = true
        elseif val == 'off' then
            settings.debug_mode = false
        end
        settings:save()
        windower.add_to_chat(200, 'PartyManager: Debug Mode: ' .. (settings.debug_mode and 'ON' or 'OFF'))
    elseif command == 'debug' then
        local val = args[1] and args[1]:lower()
        if val == 'on' then
            settings.debug_mode = true
        elseif val == 'off' then
            settings.debug_mode = false
        end
        settings:save()
        windower.add_to_chat(200, 'PartyManager: Debug Mode: ' .. (settings.debug_mode and 'ON' or 'OFF'))
    elseif command == 'pessimistic' then
        local val = args[1] and args[1]:lower()
        if val == 'on' then
            settings.pessimistic_mode = true
        elseif val == 'off' then
            settings.pessimistic_mode = false
        end
        settings:save()
        windower.add_to_chat(200, 'PartyManager: Pessimistic Mode: ' .. (settings.pessimistic_mode and 'ON' or 'OFF'))
    elseif command == 'priority' then
        local sub = args[1] and args[1]:lower()
        local val = args[2]
        if sub == 'add' and val then
            table.insert(settings.trust_priority, val)
            settings:save()
            windower.add_to_chat(200, 'PartyManager: Added ' .. val .. ' to dynamic priority list.')
            pm_ui.update()
        elseif sub == 'rm' and val then
            for i, v in ipairs(settings.trust_priority) do
                if v:lower() == val:lower() then
                    table.remove(settings.trust_priority, i)
                    settings:save()
                    windower.add_to_chat(200, 'PartyManager: Removed ' .. val .. ' from dynamic priority list.')
                    pm_ui.update()
                    break
                end
            end
        elseif sub == 'move' and val and tonumber(args[3]) then
            if move_table_item(settings.trust_priority, val, tonumber(args[3])) then
                settings:save()
                windower.add_to_chat(200, 'PartyManager: Moved ' .. val .. ' to position ' .. args[3] .. '.')
                pm_ui.update()
            end
        elseif sub == 'list' then
            windower.add_to_chat(200, 'PartyManager: Dynamic Trust Priority:')
            for i, v in ipairs(settings.trust_priority) do
                local role = 'None'
                for _, entry in ipairs(settings.trust_roles) do
                    if entry.name == v then
                        role = entry.role
                        break
                    end
                end
                windower.add_to_chat(200, '  ' .. i .. '. ' .. v .. ' [' .. role .. ']')
            end
        elseif sub == 'reset' then
            settings.trust_priority = {}
            for i, v in ipairs(defaults.trust_priority) do settings.trust_priority[i] = v end
            settings.trust_roles = {}
            for k, v in pairs(defaults.trust_roles) do settings.trust_roles[k] = v end
            settings:save()
            windower.add_to_chat(200, 'PartyManager: Dynamic trust settings reset to defaults.')
            pm_ui.update()
        end
    elseif command == 'setrole' then
        local target_name = args[1]
        local player = windower.ffxi.get_player()
        if target_name and target_name:lower() == 'self' and player then
            target_name = player.name
        end
        local name = normalize(target_name)
        local role = args[2] and args[2]:lower()
        if not name then
            windower.add_to_chat(200, 'PartyManager: Usage - //pm setrole <name|self> <dps|healer|support|carry|none>')
            return
        end
        
        -- Check if player is in party
        local is_in_party = false
        local party = windower.ffxi.get_party()
        if party then
            for i = 0, 5 do
                local m = party['p' .. i]
                if m and m.name and normalize(m.name) == name then
                    is_in_party = true
                    break
                end
            end
        end
        
        if not is_in_party then
            windower.add_to_chat(200, 'PartyManager: ' .. name .. ' is not in the party.')
            return
        end
        
        if not role then
            windower.add_to_chat(200, 'PartyManager: Please specify a role: dps, healer, support, carry, none')
            return
        end
        
        party_data[name] = party_data[name] or {}
        local role_changed = false
        
        if role == 'none' or role == 'clear' then
            if party_data[name].is_carry or party_data[name].requested_role ~= nil then
                party_data[name].is_carry = false
                party_data[name].requested_role = nil
                role_changed = true
            end
            windower.add_to_chat(200, 'PartyManager: Role override cleared for ' .. name .. '.')
        elseif role == 'carry' then
            if not party_data[name].is_carry or party_data[name].requested_role ~= nil then
                party_data[name].is_carry = true
                party_data[name].requested_role = nil
                role_changed = true
            end
            windower.add_to_chat(200, 'PartyManager: Role for ' .. name .. ' set to CARRY.')
        elseif role == 'dps' then
            if party_data[name].is_carry or party_data[name].requested_role ~= 'DPS' then
                party_data[name].is_carry = false
                party_data[name].requested_role = 'DPS'
                role_changed = true
            end
            windower.add_to_chat(200, 'PartyManager: Role for ' .. name .. ' set to DPS.')
        elseif role == 'healer' then
            if party_data[name].is_carry or party_data[name].requested_role ~= 'HEALER' then
                party_data[name].is_carry = false
                party_data[name].requested_role = 'HEALER'
                role_changed = true
            end
            windower.add_to_chat(200, 'PartyManager: Role for ' .. name .. ' set to HEALER.')
        elseif role == 'support' then
            if party_data[name].is_carry or party_data[name].requested_role ~= 'SUPPORT' then
                party_data[name].is_carry = false
                party_data[name].requested_role = 'SUPPORT'
                role_changed = true
            end
            windower.add_to_chat(200, 'PartyManager: Role for ' .. name .. ' set to SUPPORT.')
        else
            windower.add_to_chat(200, 'PartyManager: Invalid role. Use: dps, healer, support, carry, none')
            return
        end
        
        pm_ui.update()
        write_state_json('STATUS_SNAPSHOT', 'Role updated.')
    elseif command == 'role' then
        local sub = args[1] and args[1]:lower()
        local trust = args[2]
        local role = args[3] and args[3]:upper()
        if sub == 'set' and trust and role then
            local found = false
            for _, entry in ipairs(settings.trust_roles) do
                if entry.name:lower() == trust:lower() then
                    entry.role = role
                    found = true
                    break
                end
            end
            if not found then
                table.insert(settings.trust_roles, {name = trust, role = role})
            end
            settings:save()
            windower.add_to_chat(200, 'PartyManager: Set role for ' .. trust .. ' to ' .. role .. '.')
            pm_ui.update()
        elseif sub == 'rm' and trust then
            for i, entry in ipairs(settings.trust_roles) do
                if entry.name:lower() == trust:lower() then
                    table.remove(settings.trust_roles, i)
                    break
                end
            end
            settings:save()
            windower.add_to_chat(200, 'PartyManager: Cleared role for ' .. trust .. '.')
            pm_ui.update()
        elseif sub == 'list' then
            windower.add_to_chat(200, 'PartyManager: Trust Role Mappings:')
            for _, entry in ipairs(settings.trust_roles) do
                windower.add_to_chat(200, '  ' .. entry.name .. ': ' .. entry.role)
            end
        end
    elseif command == 'reset' then
        current_state = states.IDLE
        target_player = nil
        active_sync_target = nil
        trust_summon_initial = true
        windower.add_to_chat(200, 'PartyManager: Reset to IDLE.')
    elseif command == 'status' then
        windower.add_to_chat(200, 'PartyManager Status: ' .. (settings.enabled and 'Enabled' or 'Disabled'))
        windower.add_to_chat(200, 'Current State: ' .. (state_names[current_state] or 'UNKNOWN'))
        windower.add_to_chat(200, 'Puller Name: ' .. tostring(settings.puller.name))
        windower.add_to_chat(200, 'Start Cmd: ' .. tostring(settings.puller.start_cmd))
        windower.add_to_chat(200, 'Stop Cmd: ' .. tostring(settings.puller.stop_cmd))
    elseif command == 'ui' then
        pm_ui.toggle('main')
    elseif command == 'ui_refresh' then
        pm_ui.request_refresh()
    elseif command == 'puller_stop_now' then
        send_puller_cmd(settings.puller.stop_cmd)
        windower.add_to_chat(200, 'PartyManager: Puller stop sent.')
    elseif command == 'puller_start_now' then
        send_puller_cmd(settings.puller.start_cmd)
        windower.add_to_chat(200, 'PartyManager: Puller start sent.')
    else
        windower.add_to_chat(200, 'PartyManager: Unknown command. Options: on, off, whitelist add/rm, password, puller name/stop/start, dynamic on/off, status, reset, trust <pc> add/clear/list.')
    end
end)

local function send_level_sync_packet(target_name, action)
    action = action or 0x06
    -- Use raw injection for 0x077 (Party Settings/Level Sync). 0x06 for sync off
    -- 1-2: Header Placeholder (will be overwritten by inject_outgoing)
    -- 3-4: Filler/Sequence (matches 1B 30 from successful capture)
    local payload = string.char(0, 0, 0x1B, 0x30)
    
    -- 5-20: Name (16 bytes)
    local name_part = target_name:sub(1, 16)
    payload = payload .. name_part .. string.char(0):rep(16 - #name_part)
    
    -- 21-24: Command Tail (Action at offset 22)
    payload = payload .. string.char(0, action, 0, 0)
    
    windower.packets.inject_outgoing(0x077, payload)
    return true
end

local last_json_write_time = 0

local function to_json(val)
    local t = type(val)
    if t == 'string' then
        return '"' .. val:gsub('\\', '\\\\'):gsub('"', '\\"'):gsub('\n', '\\n'):gsub('\r', '\\r') .. '"'
    elseif t == 'number' or t == 'boolean' then
        return tostring(val)
    elseif t == 'nil' then
        return 'null'
    elseif t == 'table' then
        local is_array = true
        local max_idx = 0
        local count = 0
        for k, v in pairs(val) do
            count = count + 1
            if type(k) == 'number' and k > 0 and math.floor(k) == k then
                if k > max_idx then max_idx = k end
            else
                is_array = false
            end
        end
        if is_array and max_idx == count then
            local parts = {}
            for i = 1, max_idx do
                table.insert(parts, to_json(val[i]))
            end
            return '[' .. table.concat(parts, ',') .. ']'
        else
            local parts = {}
            for k, v in pairs(val) do
                table.insert(parts, '"' .. tostring(k) .. '":' .. to_json(v))
            end
            return '{' .. table.concat(parts, ',') .. '}'
        end
    else
        return '"' .. tostring(val) .. '"'
    end
end

write_state_json = function(event_type, event_msg)
    if not settings.relay_enabled then return end
    local info = windower.ffxi.get_info()
    local zone_id = info and info.zone or 0
    local zone_name = zone_id and res.zones[zone_id] and res.zones[zone_id].english or 'Unknown'
    
    local party = windower.ffxi.get_party()
    local party_count = party and party.party1_count or 0
    local pc_count = get_pc_count()
    
    local resolved_roles = {}
    if party then
        -- Self
        local player = windower.ffxi.get_player()
        if player then
            local my_name = normalize(player.name)
            local data = party_data[my_name]
            local role = nil
            if data and data.is_carry then
                role = 'Carry'
            elseif data and data.requested_role then
                role = data.requested_role
            else
                role = get_role_for_job(player.main_job_id)
            end
            if role then
                resolved_roles[my_name] = role
            end
        end
        
        -- Other PCs
        for i = 1, 5 do
            local m = party['p' .. i]
            if is_pc(m) then
                local name = normalize(m.name)
                local data = party_data[name]
                local role = nil
                if data and data.is_carry then
                    role = 'Carry'
                elseif data and data.requested_role then
                    role = data.requested_role
                else
                    role = get_role_for_job(m.job)
                    if not role and data and data.main_job then
                        role = get_role_for_job(data.main_job)
                    end
                end
                if role then
                    resolved_roles[name] = role
                end
            end
        end
    end

    local state_data = {
        last_updated = os.time(),
        zone = zone_name,
        current_state = state_names[current_state] or 'IDLE',
        sync_mode = settings.sync_mode or 'none',
        sync_target = active_sync_target or settings.sync_target or '',
        party_count = party_count,
        last_pc_count = pc_count,
        roles = resolved_roles,
    }
    
    if event_type then
        state_data.event_trigger = {
            source = 'PARTY_MANAGER',
            type = event_type,
            message = event_msg or ''
        }
    end
    
    local json_str = to_json(state_data)
    
    local dir_path = windower.addon_path .. '../Heartbeat/data/'
    windower.create_dir(dir_path)
    
    local tmp_path = dir_path .. 'partymanager_state.json.tmp'
    local dest_path = dir_path .. 'partymanager_state.json'
    
    local f = io.open(tmp_path, 'w')
    if f then
        f:write(json_str)
        f:close()
        os.remove(dest_path)
        os.rename(tmp_path, dest_path)
    end
    last_json_write_time = os.clock()
end


----------------------------------------------------------------------
-- STATE MACHINE
----------------------------------------------------------------------

windower.register_event('incoming chunk', function(id, data)
    -- Packet 0x00D: PC Update (contains another player's DC status)
    if id == 0x00D then
        local p = packets.parse('incoming', data)
        if p and p['Player'] then
            local mob = windower.ffxi.get_mob_by_id(p['Player'])
            if mob and mob.name then
                local name = normalize(mob.name)
                if name and is_party_member(name) and not is_trust(name) then
                    party_data[name] = party_data[name] or {}
                    
                    local is_dc = (bit.band(data:byte(35), 0x04) ~= 0)
                    local old_dc = party_data[name].disconnected or false
                    if old_dc ~= is_dc then
                        party_data[name].disconnected = is_dc
                        pm_ui.update()
                    end
                end
            end
        end
    -- Packet 0x037: Player Update (contains local player's DC status)
    elseif id == 0x037 then
        local p = packets.parse('incoming', data)
        if p and p['Player'] then
            local player = windower.ffxi.get_player()
            if player and p['Player'] == player.id then
                local my_name = normalize(player.name)
                if my_name then
                    party_data[my_name] = party_data[my_name] or {}
                    
                    local is_dc = (bit.band(data:byte(44), 0x04) ~= 0)
                    local old_dc = party_data[my_name].disconnected or false
                    if old_dc ~= is_dc then
                        party_data[my_name].disconnected = is_dc
                        pm_ui.update()
                    end
                end
            end
        end
    -- Packet 0x0DD: Party Member Update (contains Master Level)
    elseif id == 0x0DD then
        local p = packets.parse('incoming', data)
        if p and p.Name then
            local name = normalize(p.Name)
            if name and not is_trust(name) then
                party_data[name] = party_data[name] or {}
                
                local old_job = party_data[name].main_job
                local new_job = p['Main job']
                local job_changed = (old_job ~= nil and new_job ~= nil and old_job ~= new_job)

                local old_zone = party_data[name].zone
                local new_zone = p['Zone']
                local zone_changed = (old_zone ~= nil and new_zone ~= nil and new_zone ~= 0 and old_zone ~= new_zone)
                if new_zone and new_zone ~= 0 then
                    party_data[name].zone = new_zone
                end
                
                local new_ml = p['Master Level'] or 0
                local cached_ml = party_data[name].master_level or 0
                if job_changed or party_data[name].master_level == nil or new_ml > cached_ml then
                    party_data[name].master_level = new_ml
                end
                if job_changed then
                    party_data[name].job_points = nil
                    party_data[name].is_master = nil
                elseif zone_changed then
                    local player = windower.ffxi.get_player()
                    if not player or name ~= normalize(player.name) then
                        party_data[name].job_points = nil
                    end
                end
                if party_data[name].master_level and party_data[name].master_level > 0 then
                    party_data[name].is_master = true
                end
                party_data[name].main_level = p['Main job level']
                party_data[name].main_job = new_job
                pm_ui.update() -- Refresh UI with new data
                -- log_packet('INCOMING 0x0DD from ' .. name .. ': ' .. dump_packet_fields(p))
            end
        end
    end

    -- Packet 0x0C9: Check response (contains subjob metadata)
    if id == 0x0C9 then
        local p = packets.parse('incoming', data)
        if p then
            -- log_packet('INCOMING 0x0C9 Target ID ' .. tostring(p['Target ID']) .. ': ' .. dump_packet_fields(p))
            if p['Target ID'] then
                local party = windower.ffxi.get_party()
                if party then
                    for i = 1, 5 do
                        local m = party['p' .. i]
                        if m and m.id == p['Target ID'] and is_pc(m) then
                            local name = normalize(m.name)
                            if name and not is_trust(name) then
                                party_data[name] = party_data[name] or {}
                                party_data[name].sub_job = p['Sub job'] or p['Sub Job']
                                party_data[name].sub_level = p['Sub job level'] or p['Sub Job Level']
                                
                                local old_job = party_data[name].main_job
                                local new_job = p['Main job'] or p['Main Job']
                                local job_changed = (old_job ~= nil and new_job ~= nil and old_job ~= new_job)
                                
                                local new_ml = p['Master Level'] or p['Master level'] or 0
                                local cached_ml = party_data[name].master_level or 0
                                if job_changed or party_data[name].master_level == nil or new_ml > cached_ml then
                                    party_data[name].master_level = new_ml
                                end
                                if job_changed then
                                    party_data[name].job_points = nil
                                    party_data[name].is_master = nil
                                end
                                if party_data[name].master_level and party_data[name].master_level > 0 then
                                    party_data[name].is_master = true
                                end
                                party_data[name].main_level = p['Main job level'] or p['Main Job Level'] or party_data[name].main_level
                                party_data[name].main_job = new_job or party_data[name].main_job
                                pm_ui.update()
                                break
                            end
                        end
                    end
                end
            end
        end
    end

    if id == 0x017 and settings.enabled and current_state == states.IDLE then
        local p = packets.parse('incoming', data)
        local mode = p['Mode'] or p['mode']
        if mode == 3 then
            local sender = normalize(clean(p['Sender Name'] or p['sender_name']))
            local msg = clean(p['Message'] or p['message'])
            if settings.whitelist:contains(sender) then
                local has_password = settings.password and settings.password ~= ''
                local msg_lower = msg:lower()
                local password_match = not has_password or msg_lower:contains(settings.password:lower())
                if password_match then
                    local party = windower.ffxi.get_party()
                    local already_in_party = false
                    if party then
                        for i = 1, 5 do
                            local m = party['p' .. i]
                            if m and normalize(m.name) == sender then already_in_party = true break end
                        end
                    end
                    if already_in_party then
                        windower.send_command('input /t ' .. sender .. ' You are already in the party.')
                    elseif get_pc_count() < 6 then
                        local is_carry_req = msg_lower:contains('--carry')
                        local requested_role = nil
                        
                        -- 1. Check for explicit role flags
                        if msg_lower:contains('--dps') then
                            requested_role = 'DPS'
                        elseif msg_lower:contains('--healer') then
                            requested_role = 'HEALER'
                        elseif msg_lower:contains('--support') then
                            requested_role = 'SUPPORT'
                        end

                        -- 2. Apply Default Assumption if no flags were provided
                        if not requested_role and not is_carry_req then
                            if settings.pessimistic_mode then
                                is_carry_req = true -- Default to Carry
                            else
                                requested_role = 'DPS' -- Default to DPS
                            end
                        end

                        -- 3. Enforce Limits
                        if is_carry_req and get_carry_count() >= settings.max_carries then
                            windower.send_command('input /t ' .. sender .. ' Sorry, the carry slots are full.')
                        elseif requested_role == 'HEALER' and get_role_count('HEALER') >= settings.max_healers then
                            windower.send_command('input /t ' .. sender .. ' Sorry, the healer slots are full.')
                        elseif requested_role == 'DPS' and get_role_count('DPS') >= settings.max_dps then
                            windower.send_command('input /t ' .. sender .. ' Sorry, the DPS slots are full.')
                        else
                            -- 4. Check Composition Protection (Future Vision)
                            local ok, err = validate_composition(requested_role, is_carry_req)
                            if not ok then
                                windower.add_to_chat(200, 'PartyManager: Rejected ' .. sender .. ' - ' .. err)
                                windower.send_command('input /t ' .. sender .. ' Sorry, ' .. err:lower():gsub('%.', '') .. '.')
                            else
                                target_player = sender
                                initial_pc_count = get_pc_count()
                                
                                -- Save state for this player
                                party_data[sender] = party_data[sender] or {}
                                party_data[sender].is_carry = is_carry_req
                                party_data[sender].requested_role = requested_role
                                
                                current_state = states.REPLYING
                            end
                        end
                    else
                        windower.send_command('input /t ' .. sender .. ' Sorry, the party is full.')
                    end
                end
            end
        end
    end
end)

windower.register_event('incoming text', function(original, modified, mode, modified_mode, blocked)
    if blocked or not modified then return end
    local clean_lower = modified:strip_colors():lower()

    local gainer, verb, count, total = clean_lower:match("([%w%-]+) (%w+) (%w+) job points?%!? %(total: (%d+)%)")
    if not gainer then
        gainer, verb, count = clean_lower:match("([%w%-]+) (%w+) (%w+) job points?")
    end
    if not gainer then return end
    if verb ~= 'earn' and verb ~= 'earns' and verb ~= 'obtain' and verb ~= 'obtains' and verb ~= 'gain' and verb ~= 'gains' then
        return
    end

    local player = windower.ffxi.get_player()
    if gainer == 'you' then
        if not player or not player.name then return end
        gainer = player.name
    end

    local gainer_norm = normalize(gainer)
    if not gainer_norm or is_trust(gainer_norm) or not is_party_member(gainer_norm) then
        return
    end

    party_data[gainer_norm] = party_data[gainer_norm] or {}
    local entry = party_data[gainer_norm]
    local new_jp = nil
    if total then
        new_jp = tonumber(total)
    elseif entry.job_points ~= nil then
        new_jp = entry.job_points + (tonumber(count) or 1)
    else
        return
    end

    if entry.job_points ~= new_jp then
        entry.job_points = new_jp
        pm_ui.update()
    end
end)

windower.register_event('prerender', function()
    pm_ui.tick()
    
    local now = os.clock()
    if now - last_json_write_time >= 10 then
        write_state_json('STATUS_SNAPSHOT', 'Status snapshot.')
    end
    local party = windower.ffxi.get_party()
    local player = windower.ffxi.get_player()
    if player and update_self_job_points(player) then
        pm_ui.update()
    end
    
    -- Background monitoring for PC departures with 20-second debounce (suspended in towns)
    if settings.enabled and party and player then
        local player_status = player.status
        if player_status == 4 or is_in_town() then
            -- Local player is zoning or in a town, cancel departure checks
            pending_departures = {}
            last_pc_count = get_pc_count()
        else
            local current_pc_count = get_pc_count()
            local current_members = {}
            for i = 0, 5 do
                local m = party['p' .. i]
                if is_pc(m) then
                    current_members[normalize(m.name)] = true
                end
            end
            
            -- If PC count dropped, queue missing members for departure confirmation
            if current_pc_count < last_pc_count then
                local my_name = normalize(player.name)
                for name, _ in pairs(party_data) do
                    if name ~= my_name and not current_members[name] and not is_trust(name) then
                        if not pending_departures[name] then
                            pending_departures[name] = {
                                time = now,
                                name = name
                            }
                        end
                    end
                end
            end
            
            -- Process pending departures (cancel if back in party, confirm if missing 20s)
            for name, pending in pairs(pending_departures) do
                if current_members[name] or is_trust(name) then
                    -- Reappeared in party (was just zoning/warping) or is a trust
                    pending_departures[name] = nil
                elseif (now - pending.time) >= 20.0 then
                    local left_name = pending.name
                    pending_departures[name] = nil
                    
                    if not is_trust(left_name) then
                        write_state_json('MEMBER_LEFT', left_name .. ' left the party.')
                        cleanup_party_data()
                        if settings.auto_trust_resummon and current_state == states.IDLE then
                            windower.add_to_chat(200, 'PartyManager: ' .. left_name .. ' left the party. Initiating reconfiguration.')
                            target_player = nil -- Ensure we know it's a resummon
                            current_state = states.STOPPING_PULLER
                            last_action_time = now
                            invite_time = os.time() - 120
                        end
                    end
                end
            end
            
            -- Keep last_pc_count in sync
            last_pc_count = current_pc_count
        end
    end

    if not settings.enabled or current_state == states.IDLE then return end
    if is_in_town() then
        current_state = states.IDLE
        target_player = nil
        return
    end
    if now - last_action_time < 2 then return end
    local player = windower.ffxi.get_player()
    if not player then return end

    if current_state == states.REPLYING then
        if not settings.puller.name or settings.puller.name == '' then
            windower.add_to_chat(200, 'PartyManager: Error - Puller name not set. Resetting.')
            current_state = states.IDLE
            target_player = nil
            return
        end
        windower.add_to_chat(200, 'PartyManager: Replying to ' .. target_player .. '.')
        windower.send_command('input /t ' .. target_player .. ' ' .. settings.reply_msg)
        current_state = states.STOPPING_PULLER
        last_action_time = now

    elseif current_state == states.STOPPING_PULLER then
        windower.add_to_chat(200, 'PartyManager: Stopping puller.')
        send_puller_cmd(settings.puller.stop_cmd)
        current_state = states.WAITING_FOR_COMBAT
        last_action_time = now

    elseif current_state == states.WAITING_FOR_COMBAT then
        windower.add_to_chat(200, 'PartyManager: Waiting for combat..')
        if not is_party_in_combat() then
            windower.add_to_chat(200, 'Not in combat.')
            current_state = states.DISMISSING_TRUSTS
            last_action_time = now
        end

    elseif current_state == states.DISMISSING_TRUSTS then
        if are_trusts_out() then
            windower.add_to_chat(200, 'PartyManager: Dismissing trusts.')
            windower.send_command('input /returntrust all')
            last_action_time = now + 3
        else
            if target_player then
                current_state = states.INVITING
            else
                -- If target_player is nil, it's a resummon from a departure.
                -- Check if we should re-sync.
                if settings.auto_level_sync then
                    current_state = states.TARGETING_FOR_SYNC
                else
                    current_state = states.SUMMONING_TRUSTS
                    windower.add_to_chat(200, 'PartyManager: Summoning trusts.')
                    trust_summon_index = 1
                    trust_summon_attempt_time = 0
                    trust_summon_initial = false
                end
            end
            last_action_time = now
        end

    elseif current_state == states.INVITING then
        windower.add_to_chat(200, 'PartyManager: Sending invite to ' .. target_player .. '.')
        windower.send_command('input /pcmd add ' .. target_player)
        invite_time = os.time()
        current_state = states.WAITING_FOR_JOIN
        last_action_time = now
        write_state_json('INVITE_SENT', 'Invite sent to ' .. target_player)

    elseif current_state == states.WAITING_FOR_JOIN then
        local party = windower.ffxi.get_party()
        local in_party = false
        local in_range = false
        
        for i = 1, 5 do
            local m = party['p' .. i]
            if m and normalize(m.name) == target_player then
                in_party = true
                pm_ui.update()
                if m.mob then
                    in_range = true
                end
                break
            end
        end

        if in_range then
            windower.add_to_chat(200, 'PartyManager: '.. target_player .. ' has joined and is in range.')
            write_state_json('INVITE_ACCEPTED', target_player .. ' has joined and is in range.')
            if settings.auto_level_sync then
                current_state = states.TARGETING_FOR_SYNC
                pm_ui.update()
            else
                current_state = states.SUMMONING_TRUSTS
                windower.add_to_chat(200, 'PartyManager: Auto-sync disabled. Skipping to trusts.')
            end
            last_msg_time = 0 -- Reset timer for next state
            last_action_time = now
        else
            local elapsed = os.time() - invite_time
            
            -- Scenario 1: Not in party after 3 minutes
            if not in_party and elapsed > 180 then
                windower.add_to_chat(200, 'PartyManager: ' .. target_player .. ' failed to accept invite within 3 minutes. Giving up.')
                write_state_json('INVITE_TIMED_OUT', target_player .. ' failed to accept invite within 3 minutes.')
                target_player = nil
                current_state = states.SUMMONING_TRUSTS
                last_msg_time = 0
                last_action_time = now
            
            -- Scenario 2: In party but not in range after 10 minutes
            elseif in_party and elapsed > 600 then
                windower.add_to_chat(200, 'PartyManager: ' .. target_player .. ' failed to arrive within 10 minutes. Kicking and resuming.')
                windower.send_command('input /pcmd kick ' .. target_player)
                write_state_json('INVITE_TIMED_OUT', target_player .. ' failed to arrive within 10 minutes.')
                target_player = nil
                current_state = states.SUMMONING_TRUSTS
                last_msg_time = 0
                last_action_time = now + 2
                pm_ui.update()
                
            -- Periodic status updates (Every 60s)
            elseif (now - last_msg_time >= 60) and elapsed > 0 then
                local reason = in_party and "arrive" or "accept invite"
                local limit = in_party and 600 or 180
                local remaining = limit - elapsed
                if remaining >= 0 then
                    windower.add_to_chat(200, 'PartyManager: Still waiting for ' .. target_player .. ' to ' .. reason .. ' (' .. remaining .. 's remaining).')
                    last_msg_time = now
                end
            end
        end

    elseif current_state == states.TARGETING_FOR_SYNC then
        local sync_target_name = nil
        if settings.sync_mode == 'sender' then
            sync_target_name = target_player
        elseif settings.sync_mode == 'fixed' then
            sync_target_name = settings.sync_target
        elseif settings.sync_mode == 'lowest' then
            sync_target_name = get_lowest_ml_pc()
        end

        if sync_target_name then
            local current_sync = get_current_sync_target()
            if current_sync and current_sync:lower() == sync_target_name:lower() then
                windower.add_to_chat(200, 'PartyManager: Already synced to ' .. sync_target_name .. '. Skipping reset.')
                current_state = states.SUMMONING_TRUSTS
                windower.add_to_chat(200, 'PartyManager: Summoning trusts.')
                trust_summon_index = 1
                trust_summon_attempt_time = 0
                last_msg_time = 0
                last_action_time = now
            elseif not current_sync then
                -- Optimization: No one is synced, skip deactivation wait
                windower.add_to_chat(200, 'PartyManager: No sync active. Proceeding directly to sync.')
                current_state = states.SYNCING
                last_msg_time = 0
                last_action_time = now
            else
                windower.add_to_chat(200, 'PartyManager: Deactivating Level Sync (Cooldown: 30s).')
                send_level_sync_packet(player.name, 0x07)
                active_sync_target = nil
                current_state = states.WAITING_FOR_SYNC_OFF
                sync_off_time = os.time()
                last_msg_time = 0
                last_action_time = now
                write_state_json('STATUS_SNAPSHOT', 'Deactivating Level Sync.')
            end
        else
            windower.add_to_chat(200, 'PartyManager: Sync mode set to none or no valid target found. Skipping sync.')
            current_state = states.SUMMONING_TRUSTS
            last_msg_time = 0
            last_action_time = now
        end

    elseif current_state == states.WAITING_FOR_SYNC_OFF then
        local elapsed = os.time() - sync_off_time
        if elapsed >= 30 then
            windower.add_to_chat(200, 'PartyManager: Level Sync cooldown complete.')
            current_state = states.SYNCING
            last_msg_time = 0
            last_action_time = now
        elseif (now - last_msg_time >= 10) and elapsed > 0 then
            windower.add_to_chat(200, 'PartyManager: Waiting for Level Sync cooldown (' .. (30 - elapsed) .. 's remaining).')
            last_msg_time = now
            last_action_time = now + 1
        end

    elseif current_state == states.SYNCING then
        local sync_target_name = nil
        if settings.sync_mode == 'sender' then
            sync_target_name = target_player
        elseif settings.sync_mode == 'fixed' then
            sync_target_name = settings.sync_target
        elseif settings.sync_mode == 'lowest' then
            sync_target_name = get_lowest_ml_pc()
        end

        if sync_target_name then
            windower.add_to_chat(200, 'PartyManager: Targeting ' .. sync_target_name .. ' for level sync.')
            windower.send_command('input /target ' .. sync_target_name)
            
            -- We use a small delay for targeting to settle
            coroutine.schedule(function()
                windower.add_to_chat(200, 'PartyManager: Injecting Level Sync packet (0x077) for ' .. sync_target_name .. '.')
                send_level_sync_packet(sync_target_name, 0x06)
                active_sync_target = normalize(sync_target_name)
                write_state_json('STATUS_SNAPSHOT', 'Level sync requested for ' .. sync_target_name)
                -- Syncing resets the trust cooldown timer!
                invite_time = os.time()
                current_state = states.SUMMONING_TRUSTS
                windower.add_to_chat(200, 'PartyManager: Summoning trusts.')
                trust_summon_index = 1
                trust_summon_attempt_time = 0
                last_action_time = os.clock()
                pm_ui.update()
            end, 1.5)
            
            -- Prevent state machine from acting while coroutine is running
            last_action_time = now + 5
        else
            windower.add_to_chat(200, 'PartyManager: Sync mode set to none or no valid target found. Skipping sync.')
            current_state = states.SUMMONING_TRUSTS
            last_action_time = now
        end

    elseif current_state == states.SUMMONING_TRUSTS then
        pm_ui.update()
        if player.status == 4 then last_status = 4 return end
        if last_status == 4 then last_status = 0 last_action_time = now + 4 return end

        if trust_summon_initial then
            local trust_list = settings.use_dynamic_trusts and get_dynamic_trust_list() or get_trust_list(get_pc_count())
            windower.add_to_chat(200, 'PartyManager: Planning to summon: ' .. (#trust_list > 0 and table.concat(trust_list, ", ") or "None"))
            windower.add_to_chat(200, 'PartyManager: There is a 2 minute cooldown for Trusts after party changes. Starting timer.')
            trust_summon_initial = false
            last_msg_time = now
            write_state_json('STATUS_SNAPSHOT', 'Started summoning trusts.')
        end
        local elapsed = os.time() - invite_time
        if elapsed < 120 then
            if (now - last_msg_time >= 30) then
                windower.add_to_chat(200, 'PartyManager: Waiting for trust cooldown (' .. (120 - elapsed) .. 's remaining).')
                last_msg_time = now
            end
            last_action_time = now + 5
            return
        end

        local pc_count = get_pc_count()
        local trust_list = settings.use_dynamic_trusts and get_dynamic_trust_list() or get_trust_list(pc_count)
        local slots_available = 6 - pc_count
        
        local current_trusts = 0
        local party = windower.ffxi.get_party()
        for i = 1, 5 do
            local m = party['p' .. i]
            if m and m.name and m.name ~= '' and (is_trust(m.name) or (m.mob and m.mob.is_npc)) then
                current_trusts = current_trusts + 1
            end
        end

        if trust_summon_index <= #trust_list and current_trusts < slots_available then
            local trust_name = trust_list[trust_summon_index]
            if is_trust_in_party(trust_name) then
                trust_summon_index = trust_summon_index + 1
                trust_summon_attempt_time = 0
                last_action_time = now
                return
            end
            if trust_summon_attempt_time == 0 or (os.time() - trust_summon_attempt_time > 8) then
                windower.add_to_chat(200, 'PartyManager: Attempting to summon ' .. trust_name .. ' (PC Count: ' .. pc_count .. ').')
                windower.send_command('input /ma "' .. trust_name .. '" <me>')
                trust_summon_attempt_time = os.time()
                last_action_time = now
            end
        else
            if #trust_list == 0 then windower.add_to_chat(200, 'PartyManager: Warning - No trusts defined or available for PC count ' .. pc_count .. '.') end
            windower.add_to_chat(200, 'PartyManager: Trust summoning complete.')
            current_state = states.STARTING_PULLER
            trust_summon_initial = true
            last_action_time = now
            write_state_json('STATUS_SNAPSHOT', 'Trust summoning complete.')
        end

    elseif current_state == states.STARTING_PULLER then
        windower.add_to_chat(200, 'PartyManager: Starting puller.')
        send_puller_cmd(settings.puller.start_cmd)
        current_state = states.IDLE
        target_player = nil
        active_sync_target = nil
        last_action_time = now
        windower.add_to_chat(200, 'PartyManager: Process complete.')
        write_state_json('PARTY_RESUMED', 'Party manager process complete. Puller started, party resumed.')
    end
end)

-- Addon Load and Login Initialization
-- log_packet('--- PartyManager Log Initialized ---')
populate_initial_party_data()

windower.register_event('zone change', function(new_zone, old_zone)
    pending_departures = {}
    last_pc_count = get_pc_count()
end)

windower.register_event('login', function()
    populate_initial_party_data()
end)

windower.register_event('unload', function()
    pm_ui.shutdown()
end)
