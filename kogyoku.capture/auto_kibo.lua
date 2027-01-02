local actions = require("kibo_actions")
local session = require("kibo_session")
local placement = require("grind_move")
local targets = require("grind_targets")
local world = require("grind_world")
local rounds = require("grind_round")
local M = {}

local direct_move_range = placement.direct_move_range
local normal_standoff, boss_standoff, catch_standoff = 7, 4.5, 6
local normal_load_range, arrival_grace = normal_standoff + 4, 0.5
local normal_close_range, attack_retry_grace, min_approach_gain = 8, 0.3, 3
local local_load_timeout, far_move_load_timeout, transfer_load_timeout, sibling_load_timeout = 4, 5, 7, 2.5
local model_load_timeout, min_load_polls = 15, 45
local terrain_timeout, terrain_ready_grace, terrain_water_grace = 4, 0.2, 0.35
local transfer_timeout, arrival_range = 15, 4
local catch_req_timeout, catch_perform_timeout = 4, 12
local catch_settle_grace, catch_confirm_timeout = 0.6, 5.0
local no_damage_timeout, phase_lock_timeout = 3, actions.boss_wait_timeout
local phase_probe_interval, death_sync_grace = 0.25, 0.5
local rescan_interval = 4
local rescan_every_groups = 12
local nearby_sweep_interval = 0.25
local catch_defense_grace = 1.5
local wait_load_nearby_delay = 1.8
-- Periodically route a normal hop through the official ClientTransferStartFlow so the game
-- runs Resources.UnloadUnusedAssets() and resets PrefabStreaming/ColliderLoader2 instead of
-- chaining hundreds of raw SetPositionAndRotation moves for 40+ minutes without cleanup.
-- Require both a minimum elapsed window and move count so fast Kibo clearing does not trigger
-- loading screens every 35 seconds.
local maintenance_transfer_moves = 180
local maintenance_transfer_hard_moves = 260
local maintenance_transfer_min_moves = 30
local maintenance_transfer_min_interval = 180
local maintenance_transfer_hard_interval = 120
local maintenance_transfer_interval = 240
local maintenance_transfer_max_interval = 300
local maintenance_transfer_min_dist = 40
local fail_cooldown, hard_cooldown, unconfirmed_empty_cooldown, no_card_cooldown = 20, 35, 180, 60
local max_consecutive_load_stalls = 10
local airborne_stuck_delay, airborne_recovery_cooldown, max_airborne_retries = 2.5, 10, 2
local diff_req_timeout, diff_settle_sec = 10, 1.5
local diff_transit_out_timeout, diff_transit_out_settle = 35, 0.8
local diff_transit_back_retry, diff_transit_back_timeout, diff_transit_back_settle = 18, 40, 1.2
local diff_fail_cooldown, diff_restore_retry_cooldown = 120, 30
local diff_map_names = { [100] = "新芽山谷", [101] = "弗利斯城邦", [200] = "夏露露村" }
local revive_check_interval = 0.35
local revive_out_timeout, revive_heal_timeout = 25, 12
local revive_out_settle = 1.5
local revive_back_retry, revive_back_timeout, revive_back_settle = 12, 30, 1.5
local revive_cooldown_sec = 8
local max_special_display = 12
local kept_status = "未星结（已保留）"

local function release_terrain(state)
    local terrain = state.terrain
    state.terrain = nil
    if terrain and terrain.release then pcall(terrain.release) end
end

local function format_special_entry(rec)
    return ("【%s】（%s）%s"):format(
        rec.name or "奇波",
        targets.kibo_special_label(rec.special_type),
        rec.status or "未星结")
end

local function format_special_lines(state)
    local order = state.special_order
    if not order or #order == 0 then return nil end
    local lines = {}
    local start_idx = math.max(1, #order - max_special_display + 1)
    for i = start_idx, #order do
        local rec = state.special_records[order[i]]
        if rec then lines[#lines + 1] = format_special_entry(rec) end
    end
    if start_idx > 1 then
        lines[#lines + 1] = ("…等共 %d 只特殊奇波"):format(#order)
    end
    return table.concat(lines, "\r\n")
end

local function is_actively_catching(state, id, slot)
    local cur = state.current
    if not cur or cur.id ~= id then return false end
    if cur.phase ~= "catch_req" and cur.phase ~= "catch_wait" then return false end
    return cur.catch_slot == slot
end

local function record_special(state, id, slot, name, special_type, status, preserve_active)
    if not special_type or special_type <= 0 then return nil end
    state.special_records = state.special_records or {}
    state.special_order = state.special_order or {}
    local key = tostring(id) .. ":" .. tostring(slot or 0)
    local rec = state.special_records[key]
    if rec then
        if preserve_active and (rec.status == "已星结" or rec.status == "未星结（已击杀）"
            or (rec.status == "星结中" and is_actively_catching(state, id, slot))) then
            return rec
        end
        if name and name ~= "" and name ~= "奇波" then rec.name = name end
        rec.special_type = special_type
        if rec.status == kept_status then state.kept = state.kept - 1 end
        rec.status = status
    else
        rec = {
            key = key,
            id = id,
            slot = slot or 0,
            name = (name and name ~= "") and name or "奇波",
            special_type = special_type,
            status = status
        }
        state.special_records[key] = rec
        state.special_order[#state.special_order + 1] = key
    end
    if status == kept_status then state.kept = state.kept + 1 end
    return rec
end

local function format_summary(state, title)
    local head = ("%s · 已击杀 %d · 已抓捕 %d · 已保留 %d"):format(title, state.killed, state.caught, state.kept)
    local sp = format_special_lines(state)
    state.message = sp and (head .. "\r\n" .. sp) or head
end

local function active_options(state)
    return state.hybrid_fallback and state.element_options or state.options
end

local function format_progress(state, text)
    state.last_status_text = text
    format_summary(state, "一键刷怪 · " .. (state.hybrid_fallback and "等待指定刷新，元素模式 · " or "") .. text)
end

local function credit_kill(state, scene, pid)
    local srv_due
    local respawn = state.options and state.options.respawn
    if pid and respawn and scene and actions.read_point_next_refresh then
        local now = (state.grind_round and state.grind_round.now) or (respawn.now and respawn.now()) or 0
        srv_due = actions.read_point_next_refresh(scene, pid, now)
    end
    rounds.kill(state, pid, srv_due)
end

local function query_catch_state(scene, handle, entity_id)
    if actions.catch_state then
        local st, busy = actions.catch_state(scene, handle, entity_id)
        return st, busy == true
    end
    local performing = actions.is_catching(scene, handle)
    return performing and "performing" or "idle", performing
end

local function clear_catch_fields(cur, keep_last)
    if not cur then return end
    cur.catch_slot = nil
    cur.catch_card = nil
    cur.catch_name = nil
    cur.catch_special_type = nil
    cur.catch_entity_id = nil
    cur.catch_deadline = nil
    cur.catch_wait_deadline = nil
    cur.catch_idle_since = nil
    cur.catch_confirmed_since = nil
    if not keep_last then cur.last_catch = nil end
end

local function credit_catch(state, ctx, id, lc, cur)
    state.caught = state.caught + 1
    rounds.credit(state, id, false)
    state.consecutive_load_stalls = 0
    local rec = record_special(state, id, lc.slot, lc.name, lc.special_type, "已星结")
    if rec and ctx and ctx.log then
        ctx.log("一键刷怪 · " .. format_special_entry(rec))
    end
    if state.options and type(state.options.on_caught) == "function" then
        pcall(state.options.on_caught, lc, cur or {id = id})
    end
    return rec
end

local function record_caught(state, ctx, cur, scene)
    local lc = cur.last_catch
    if not lc or not lc.confirmed then return end
    local rec = credit_catch(state, ctx, cur.id, lc, cur)
    cur.skip_slots[lc.slot] = true
    if scene and world.note_special_caught then
        pcall(world.note_special_caught, scene, cur.id, lc.slot, lc.entity_id)
    end
    clear_catch_fields(cur, false)
    return rec
end

local function reset_pending_special_status(state, ctx, cur, status_text, log_it)
    if not cur or not state.special_records then return end
    for _, rec in pairs(state.special_records) do
        if rec.id == cur.id and (rec.status == "星结中" or rec.status == "压血中") then
            rec.status = status_text
            if log_it and ctx and ctx.log then
                ctx.log(("一键刷怪 · %s · 点位 %s"):format(format_special_entry(rec), tostring(cur.id)))
            end
        end
    end
end

local function find_member_by_slot(info, slot)
    if not info or not info.catch_members then return nil end
    for _, m in ipairs(info.catch_members) do
        if m.slot == slot then return m end
    end
    return nil
end

local function find_unloaded_by_slot(info, slot)
    if not info or not info.unloaded_members then return nil end
    for _, m in ipairs(info.unloaded_members) do
        if m.slot == slot then return m end
    end
    return nil
end

local function slot_loading(info, slot)
    return info and info.loading_slots and info.loading_slots[slot] == true
end

local function is_last_catch_confirmed(scene, lc, cstate)
    if not lc then return false end
    if lc.confirmed then return true end
    cstate = cstate or query_catch_state(scene, lc.handle, lc.entity_id)
    if cstate ~= "failed" then lc.cached_failure = false end
    if cstate == "failed" and not lc.cached_failure then return false end
    local pet_now = not lc.overlapping and lc.pet_count_before and actions.pet_count and actions.pet_count(scene)
    if cstate == "succeeded" or (pet_now and pet_now > lc.pet_count_before) then
        lc.confirmed = true
        return true
    end
    return false
end

-- Once the server removes a slot and the throw is no longer busy, only its
-- receipt is outstanding. Never keep the old model handle or block travel.
local function poll_late_catches(state, ctx, scene, popup)
    if not state.late_catches then return end
    for lc, id in pairs(state.late_catches) do
        if state.clock > lc.deadline then
            state.late_catches[lc] = nil
        else
            local result = query_catch_state(scene, nil, lc.entity_id)
            if (popup and not lc.overlapping) or is_last_catch_confirmed(scene, lc, result) then
                credit_catch(state, ctx, id, lc)
                state.late_catches[lc] = nil
                format_progress(state, state.last_status_text or "继续刷怪")
            elseif result == "failed" and not lc.cached_failure then
                record_special(state, id, lc.slot, lc.name, lc.special_type, "星结失败（目标已消失）")
                state.late_catches[lc] = nil
                format_progress(state, state.last_status_text or "继续刷怪")
            end
        end
    end
    if not next(state.late_catches) then state.late_catches = nil end
end

local function reconcile_last_catch(state, ctx, scene, cur, gstatus, info)
    if not cur or not cur.last_catch then return false, nil end
    local lc = cur.last_catch
    local cstate, busy = query_catch_state(scene, lc.handle, lc.entity_id)
    local confirmed = is_last_catch_confirmed(scene, lc, cstate)
    local member_present = gstatus == "ready"
        and (find_member_by_slot(info, lc.slot) ~= nil or find_unloaded_by_slot(info, lc.slot) ~= nil
            or slot_loading(info, lc.slot))
    local gone = gstatus == "completed" or gstatus == "excluded"
        or (info and info.visible_slots and not info.visible_slots[lc.slot])
        or (gstatus == "ready" and not member_present)

    if confirmed and (not busy or gone or gstatus == nil or lc.popup) then
        record_caught(state, ctx, cur, scene)
        return true, "caught"
    end
    -- A delayed despawn can arrive after the breakout grace period. Restore the
    -- accepted throw and wait for its result instead of treating despawn as success.
    if gone or (confirmed and gstatus == "ready") then
        cur.phase = "catch_wait"
        cur.catch_slot = lc.slot
        cur.catch_name = lc.name
        cur.catch_special_type = lc.special_type
        cur.catch_entity_id = lc.entity_id
        cur.catch_confirmed_since = confirmed and state.clock or nil
        lc.gone_since = gone and state.clock or nil
        cur.catch_wait_deadline = state.clock + catch_confirm_timeout
        cur.catch_idle_since = nil
        record_special(state, cur.id, lc.slot, lc.name, lc.special_type, "星结中")
        format_progress(state, confirmed and "星结成功，等待奇波入箱同步" or "等待星结结果确认")
        return true, "waiting_sync"
    end
    return false, nil
end

function M.stop(state, message, scene, stop_opts)
    local respawn = state.options and state.options.respawn
    if respawn and respawn.flush then pcall(respawn.flush, true) end
    session.finish(state, scene)
    local was_running = state.running
    local cur = state.current
    if cur then
        if scene and cur.last_catch then
            reconcile_last_catch(state, nil, scene, cur, nil, nil)
        end
        reset_pending_special_status(state, nil, cur, "未星结（已停止）", false)
    end
    state.running = false
    state.current = nil
    state.late_deaths = nil
    state.late_catches = nil
    state.waiting_respawn = false
    state.waiting_since = nil
    state.waiting_text_sec = nil
    state.waiting_base_text = nil
    state.element_options, state.hybrid_fallback, state.hybrid_check_at, state.hybrid_checking = nil, nil, nil, nil
    state.paused_by_ui = nil
    state.airborne_elapsed = nil
    state.airborne_recovery = nil
    state.airborne_recovery_until = nil
    state.no_purple_logged = nil
    state.box_full_logged = nil
    local restore_suffix = ""
    state.dual_switch = nil
    state.party_revive = nil
    if state.diff_switch then
        state.diff_switch = nil
        if scene and actions.clear_world_difficulty then
            pcall(actions.clear_world_difficulty, scene)
        end
    end
    if state.diff_boosted and state.diff_origin and scene and scene.map_id == state.map_id then
        if stop_opts and stop_opts.preserve_scene then
            restore_suffix = ("（保留现场未切回原难度 Lv.%d）"):format(state.diff_origin)
        else
            local in_combat = false
            if actions.in_battle then
                local ok_b, b = pcall(actions.in_battle, scene)
                in_combat = ok_b and b == true
            end
            if not in_combat and actions.request_world_difficulty then
                local ok_r = pcall(actions.request_world_difficulty, scene, state.map_id, state.diff_origin)
                if ok_r then
                    restore_suffix = ("（已切回原难度 Lv.%d）"):format(state.diff_origin)
                end
            elseif in_combat then
                restore_suffix = ("（战斗中未切回原难度 Lv.%d）"):format(state.diff_origin)
            end
        end
        state.diff_boosted = false
    end
    release_terrain(state)
    if scene then
        scene.kibo_scan = nil
        scene.kibo_nearby = nil
        actions.clear_catch_card(scene)
    end
    if was_running or message then
        format_summary(state, (message or "一键刷怪已停止") .. restore_suffix)
    end
end

function M.start(state, options, scene)
    state.options = options
    state.element_options, state.hybrid_fallback, state.hybrid_check_at, state.hybrid_checking = nil, nil, nil, nil
    if options and options.hybrid and options.pet_ids and options.any_elem then
        state.element_options = {}
        for k, v in pairs(options) do state.element_options[k] = v end
        state.element_options.pet_ids, state.element_options.hybrid = nil, nil
    end
    state.running = true
    state.killed, state.caught, state.kept, state.skipped = 0, 0, 0, 0
    state.groups_done = 0
    state.consecutive_load_stalls = 0
    state.clock = 0
    state.late_deaths = nil
    state.late_catches = nil
    state.direct_moves_since_transfer = 0
    state.last_transfer_clock = 0
    state.map_id = scene.map_id
    session.begin(state, scene)
    state.current = nil
    state.waiting_respawn = false
    state.waiting_since = nil
    state.waiting_text_sec = nil
    state.waiting_base_text = nil
    state.paused_by_ui = nil
    state.airborne_elapsed = 0
    state.airborne_recovery = nil
    state.airborne_recovery_until = 0
    state.cooldowns = {}
    state.hard_cooldowns = {}
    state.special_records = {}
    state.special_order = {}
    state.scan_in = 0
    state.nearby_check_in = 0
    state.reward_in = 0
    state.no_purple_logged = nil
    state.box_full_logged = nil
    state.diff_origin = nil
    state.diff_max = nil
    state.diff_boosted = false
    state.diff_switch = nil
    state.diff_failed_ids = {}
    state.diff_unsupported = false
    state.diff_restore_retry_at = nil
    state.dual_switch = nil
    state.party_revive = nil
    state.revive_check_in = 0
    state.revive_cooldown_until = 0
    rounds.reset(state)
    if options and options.max_diff_on_special and actions.get_world_difficulty_info then
        local ok_d, dinfo = pcall(actions.get_world_difficulty_info, scene, scene.map_id)
        if ok_d and dinfo and dinfo.cur and dinfo.max then
            state.diff_origin = dinfo.cur
            state.diff_max = dinfo.max
        elseif ok_d and dinfo == nil then
            state.diff_unsupported = true
        end
    end
    state.await_scan = scene.kibo_scan_generation or 0
    scene.kibo_scan = nil
    scene.kibo_nearby = nil
    scene.kibo_boss_watch = nil
    release_terrain(state)
    format_progress(state, "正在扫描当前地图奇波")
end

local function player_xyz(scene)
    local pos = world.player(scene)
    if not pos then return nil end
    local g = scene and scene.g
    if not g then
        if type(pos) == "table" and pos.x ~= nil then
            return {x = pos.x, y = pos.y or 0, z = pos.z or 0}
        end
        return nil
    end
    return {x = g.get(pos, "x"), y = g.get(pos, "y"), z = g.get(pos, "z")}
end

local function in_air(scene)
    return actions.airborne and actions.airborne(scene) == true
end

local function is_stuck_air(state)
    return (state.airborne_elapsed or 0) >= airborne_stuck_delay
end

local function dist_sq(a, b)
    local dx, dy, dz = a.x - b.x, a.y - b.y, a.z - b.z
    return dx * dx + dy * dy + dz * dz
end

local function on_cooldown(state, id)
    local h_until = state.hard_cooldowns and state.hard_cooldowns[id]
    if h_until then
        if state.clock >= h_until then
            state.hard_cooldowns[id] = nil
        else
            return true
        end
    end
    local until_t = state.cooldowns[id]
    if not until_t then return false end
    if state.clock >= until_t then
        state.cooldowns[id] = nil
        return false
    end
    return true
end

local function active_hard_cooldowns(state, exclude_id)
    local ignore
    if state.hard_cooldowns then
        for id, until_t in pairs(state.hard_cooldowns) do
            if state.clock >= until_t then
                state.hard_cooldowns[id] = nil
            else
                ignore = ignore or {}
                ignore[id] = true
            end
        end
    end
    if exclude_id then
        ignore = ignore or {}
        ignore[exclude_id] = true
    end
    return ignore
end

local function pick_boss(state, scene)
    if not state.options.kill_boss then return end
    local origin, best, best_d2
    for id, entry in pairs(scene.kibo_targets or {}) do
        if entry.is_boss and entry.has_kill and entry.has_boss_kill ~= false
            and rounds.available(state, id) and not on_cooldown(state, id) then
            origin = origin or player_xyz(scene)
            if not origin then return end
            local d2 = dist_sq(origin, entry)
            if not best or d2 < best_d2 then best, best_d2 = entry, d2 end
        end
    end
    return best
end

local function pick_catch_target(state, scene)
    local list = scene.kibo_targets
    if not list then return nil end
    local origin = player_xyz(scene)
    if not origin then return nil end
    local best, best_d2
    for id, entry in pairs(list) do
        if entry.has_catch and not on_cooldown(state, id) then
            local d2 = dist_sq(origin, entry)
            if not best or d2 < best_d2 then
                best, best_d2 = entry, d2
            end
        end
    end
    return best
end

local function pick_next_target(state, scene, has_purple)
    local list = scene.kibo_targets
    if not list then return nil end
    local origin = player_xyz(scene)
    if not origin then return nil end

    local best_catch, best_catch_d2
    local best_kill, best_kill_d2
    local best_unconfirmed, best_unconfirmed_d2
    for id, entry in pairs(list) do
        if not on_cooldown(state, id) then
            local d2 = dist_sq(origin, entry)
            if entry.has_catch and has_purple then
                if not best_catch or d2 < best_catch_d2 then
                    best_catch, best_catch_d2 = entry, d2
                end
            end
            if entry.has_kill and rounds.available(state, id) then
                if entry.no_server_data then
                    if rounds.allow_static(state, id) and (not best_unconfirmed or d2 < best_unconfirmed_d2) then
                        best_unconfirmed, best_unconfirmed_d2 = entry, d2
                    end
                elseif not best_kill or d2 < best_kill_d2 then
                    best_kill, best_kill_d2 = entry, d2
                end
            end
        end
    end
    return best_catch or best_kill or (best_unconfirmed and rounds.pick(state, scene, on_cooldown, true)) or best_unconfirmed
end

local function abandon_current(state, ctx, reason, cooldown_sec, is_hard, scene)
    local cur = state.current
    if cur then
        if scene and cur.phase == "catch_req" then
            actions.clear_catch_card(scene)
        end
        if scene and cur.last_catch then
            reconcile_last_catch(state, ctx, scene, cur, nil, nil)
        end
        reset_pending_special_status(state, ctx, cur, "未星结（待重试）", false)
        if is_hard then
            state.hard_cooldowns = state.hard_cooldowns or {}
            state.hard_cooldowns[cur.id] = state.clock + (cooldown_sec or hard_cooldown)
        else
            state.cooldowns[cur.id] = state.clock + (cooldown_sec or fail_cooldown)
        end
        if reason then
            ctx.log(("一键刷怪 · %s · 点位 %s"):format(reason, tostring(cur.id)))
            format_progress(state, reason)
        end
    end
    state.current = nil
    release_terrain(state)
end

-- Retain the EnemyUnit while its bar is empty. Live entries disappear
-- from inspect_group during BREAK, but the sync flag can still arrive.
local function track_death(state, cur, m)
    cur.death_checks = cur.death_checks or {}
    cur.death_checks[m.entity_id] = {member = m, since = state.clock}
end

local function resume_slot(cur, m)
    if not cur.death_checks then return end
    for id, check in pairs(cur.death_checks) do
        local old = check.member
        if id == m.entity_id or ((old.wmid or cur.id) == (m.wmid or cur.id) and old.slot == m.slot) then
            cur.death_checks[id] = nil
        end
    end
end

-- Report a sustained wait once, with the live target rather than the attacker's skill.
local function log_boss_wait(state, ctx, cur, m, watch, since, reason)
    if not m.is_boss or not since or watch.logged_since == since
        or state.clock - since < 3 or not ctx.log then return end
    watch.logged_since = since
    ctx.log(("一键刷怪 · 【%s】%s已 %.1f 秒 · 点位 %s · 实体 %s"):format(
        m.name or "世界Boss", reason, state.clock - since, m.wmid or cur.id, m.entity_id))
end

local function poll_deaths(state, ctx, scene, cur)
    if not cur.death_checks then return end
    for id, check in pairs(cur.death_checks) do
        local m = check.member
        if actions.death_confirmed(scene, m) then
            if not m.wmid or m.wmid == cur.id then cur.killed_slots[m.slot] = true end
            if cur.nearby_retry then cur.nearby_retry[id] = math.huge end
            credit_kill(state, scene, m.wmid or cur.id)
            cur.death_checks[id] = nil
        elseif state.clock - check.since >= phase_lock_timeout then
            cur.death_checks[id] = nil
        else
            log_boss_wait(state, ctx, cur, m, check, check.since, "血条耗尽，等待新血条或死亡同步")
        end
    end
end

local function waiting_for_death(state, cur, info)
    if not cur.death_checks then return false end
    for id, check in pairs(cur.death_checks) do
        local m = check.member
        if not m.wmid or m.wmid == cur.id then
            -- A Boss can disappear during BREAK while the point is still active.
            -- An ordinary slot missing from a complete server roster is gone.
            if info and (info.server_complete or info.server_empty
                or (not m.is_boss and info.visible_slots and not info.visible_slots[m.slot])) then
                state.late_deaths = state.late_deaths or {}
                state.late_deaths[id] = {member = m, wmid = cur.id, deadline = state.clock + death_sync_grace}
                cur.death_checks[id] = nil
            else
                format_progress(state, "等待奇波转阶段或确认死亡")
                return true
            end
        end
    end
    return false
end

-- A late death receipt can update the count without holding up travel.
local function poll_late_deaths(state, scene)
    if not state.late_deaths then return end
    for id, check in pairs(state.late_deaths) do
        if state.clock > check.deadline then
            state.late_deaths[id] = nil
        elseif actions.death_confirmed(scene, check.member) then
            credit_kill(state, scene, check.member.wmid or check.wmid)
            state.late_deaths[id] = nil
            format_progress(state, state.last_status_text or "继续刷怪")
        end
    end
    if not next(state.late_deaths) then state.late_deaths = nil end
end

local function finish_current(state, scene, ctx, gstatus, info)
    local cur = state.current
    if cur then
        if gstatus ~= "excluded" and waiting_for_death(state, cur, info) then return false end
        if cur.last_catch then
            local _, outcome = reconcile_last_catch(state, ctx, scene, cur, gstatus, nil)
            if outcome == "waiting_sync" then return false end
        end
        reset_pending_special_status(state, ctx, cur, "未星结（目标已消失）", true)
        rounds.finished(state, cur)
        if scene.kibo_targets then
            scene.kibo_targets[cur.id] = nil
        end
    end
    state.current = nil
    state.groups_done = (state.groups_done or 0) + 1
    if state.groups_done >= rescan_every_groups then
        state.groups_done = 0
        state.await_scan = scene.kibo_scan_generation or 0
    end
    release_terrain(state)
    return true
end

local can_catch_now, has_catch_candidate

local function diff_map_label(map_id)
    return diff_map_names[map_id] or ("地图" .. tostring(map_id or 0))
end

local function diff_feature_enabled(state)
    return state and state.options and state.options.max_diff_on_special == true
end

local function diff_ensure_baseline(state, scene)
    if state.diff_unsupported or not actions.get_world_difficulty_info then return nil end
    local ok, info = pcall(actions.get_world_difficulty_info, scene, state.map_id)
    if not ok or not info or not info.cur or not info.max then
        if ok and info == nil then state.diff_unsupported = true end
        return nil
    end
    if state.diff_origin == nil and not state.diff_boosted then
        state.diff_origin = info.cur
    end
    state.diff_max = info.max
    return info
end

local function should_boost_diff(state, scene, cur_id)
    if not diff_feature_enabled(state) or state.diff_unsupported or state.diff_switch then return false, nil end
    if cur_id and state.diff_failed_ids and (state.diff_failed_ids[cur_id] or 0) > (state.clock or 0) then
        return false, nil
    end
    local info = diff_ensure_baseline(state, scene)
    if not info or info.cur >= info.max then return false, info end
    return true, info
end

local function should_restore_diff(state, scene)
    if not state.diff_boosted or not state.diff_origin or state.diff_switch then return false, nil end
    if state.diff_restore_retry_at and (state.clock or 0) < state.diff_restore_retry_at then
        return false, nil
    end
    if not actions.get_world_difficulty_info then
        state.diff_boosted = false
        return false, nil
    end
    local ok, info = pcall(actions.get_world_difficulty_info, scene, state.map_id)
    if not ok or not info or not info.cur then return false, nil end
    if info.cur == state.diff_origin then
        state.diff_boosted = false
        return false, info
    end
    return true, info
end

local function reset_cur_after_diff_boost(state, cur, used_transit)
    if not cur then return end
    cur.loading_watch = nil
    cur.damaged_slots = {}
    cur.attempts = {}
    cur.boss_watch = nil
    cur.defense_until = nil
    cur.no_damage_since = nil
    cur.retry_at = nil
    cur.attacker_wait = nil
    cur.held_target = nil
    if used_transit then
        cur.phase = "travel"
        cur.force_move = true
        cur.placement = nil
        cur.search = {}
        release_terrain(state)
        format_progress(state, ("已切至最高难度 Lv.%d，正在返回特殊奇波点位"):format(state.diff_max or 0))
    elseif cur.phase == "process" or cur.phase == "wait_load" then
        cur.phase = "wait_load"
        cur.load_started = state.clock
        cur.load_window = transfer_load_timeout
        format_progress(state, ("已切至最高难度 Lv.%d，等待特殊奇波重刷加载"):format(state.diff_max or 0))
    end
end

local function begin_diff_switch(state, ctx, scene, purpose, target_lv, from_lv, cur_id)
    if not target_lv or target_lv <= 0 or not state.map_id then return false end
    state.diff_switch = {
        purpose = purpose,
        origin_map_id = state.map_id,
        target_lv = target_lv,
        from_lv = from_lv or 0,
        cur_id = cur_id,
        used_transit = false,
        transit_map_id = nil,
        stage = "check_battle",
        stage_since = state.clock or 0,
        arrived_at = nil,
        back_arrived_at = nil,
        transit_back_retried = false,
        failed = false,
        fail_reason = nil,
    }
    if ctx and ctx.log then
        local tag = purpose == "boost" and "抓特殊奇波前升至最高难度" or "切回原地图难度"
        ctx.log(("一键刷怪 · 准备%s Lv.%s -> Lv.%d · 地图 %d%s"):format(
            tag, tostring(from_lv or "?"), target_lv, state.map_id,
            cur_id and (" · 点位 " .. tostring(cur_id)) or ""))
    end
    format_progress(state, purpose == "boost"
        and ("发现特殊奇波，准备切至最高难度 Lv.%d"):format(target_lv)
        or ("准备切回原地图难度 Lv.%d"):format(target_lv))
    return true
end

local function finish_diff_switch(state, ctx, scene, sw, ok, err_reason)
    if scene and actions.clear_world_difficulty then
        pcall(actions.clear_world_difficulty, scene)
    end
    state.diff_switch = nil
    if sw.used_transit and scene then
        state.await_scan = scene.kibo_scan_generation or 0
        scene.kibo_scan = nil
        scene.kibo_nearby = nil
        scene.kibo_boss_watch = nil
    end
    if ok then
        if sw.purpose == "boost" then
            state.diff_boosted = true
            if ctx and ctx.log then
                ctx.log(("一键刷怪 · 地图难度已升至最高档 Lv.%d（原 Lv.%s）"):format(
                    sw.target_lv, tostring(sw.from_lv or "?")))
            end
            reset_cur_after_diff_boost(state, state.current, sw.used_transit)
        else
            state.diff_boosted = false
            state.diff_restore_retry_at = nil
            if scene then
                state.await_scan = scene.kibo_scan_generation or 0
                scene.kibo_scan = nil
            end
            if ctx and ctx.log then
                ctx.log(("一键刷怪 · 地图难度已恢复原档 Lv.%d"):format(sw.target_lv))
            end
            format_progress(state, ("已切回原难度 Lv.%d，继续刷怪"):format(sw.target_lv))
        end
    else
        if sw.purpose == "boost" then
            if sw.cur_id then
                state.diff_failed_ids = state.diff_failed_ids or {}
                state.diff_failed_ids[sw.cur_id] = (state.clock or 0) + diff_fail_cooldown
            end
            if ctx and ctx.log then
                ctx.log(("一键刷怪 · 切换最高难度 Lv.%d 失败(%s)，已降级按当前难度继续抓捕"):format(
                    sw.target_lv, tostring(err_reason or "unknown")))
            end
            if state.current and sw.used_transit then
                local cur = state.current
                cur.phase = "travel"
                cur.force_move = true
                cur.placement = nil
                cur.search = {}
                release_terrain(state)
            end
            format_progress(state, "切最高难度失败，按当前难度直接抓捕")
        else
            state.diff_restore_retry_at = (state.clock or 0) + diff_restore_retry_cooldown
            if ctx and ctx.log then
                ctx.log(("一键刷怪 · 切回原难度 Lv.%d 失败(%s)，稍后重试"):format(
                    sw.target_lv, tostring(err_reason or "unknown")))
            end
            format_progress(state, "切回原难度失败，继续刷怪")
        end
    end
end

local function start_transit_out(state, ctx, scene, sw, reason_text)
    local transit_id = actions.pick_safe_transit_map and actions.pick_safe_transit_map(scene, sw.origin_map_id) or nil
    if not transit_id or not actions.transfer_map then
        return false
    end
    local ok_t, err_t = actions.transfer_map(scene, transit_id)
    if not ok_t then
        if ctx and ctx.log then
            ctx.log(("一键刷怪 · 传往%s(%d)脱战失败(%s)"):format(
                diff_map_label(transit_id), transit_id, tostring(err_t or "unknown")))
        end
        return false
    end
    sw.used_transit = true
    sw.transit_map_id = transit_id
    sw.stage = "transit_out"
    sw.stage_since = state.clock or 0
    sw.arrived_at = nil
    if ctx and ctx.log then
        ctx.log(("一键刷怪 · %s，正在传回%s(%d)脱战后再切难度至 Lv.%d"):format(
            reason_text or "当前处于战斗中", diff_map_label(transit_id), transit_id, sw.target_lv))
    end
    format_progress(state, ("战斗中，传回%s脱战后切难度 Lv.%d"):format(diff_map_label(transit_id), sw.target_lv))
    return true
end

local function start_transit_back(state, ctx, scene, sw)
    local ok_b, err_b = false, "no_api"
    if actions.transfer_map then
        ok_b, err_b = actions.transfer_map(scene, sw.origin_map_id)
    end
    sw.stage = "transit_back"
    sw.stage_since = state.clock or 0
    sw.back_arrived_at = nil
    sw.transit_back_retried = false
    if not ok_b and ctx and ctx.log then
        ctx.log(("一键刷怪 · 切难度后返回%s(%d)初次请求失败(%s)，将自动重试"):format(
            diff_map_label(sw.origin_map_id), sw.origin_map_id, tostring(err_b or "unknown")))
    end
    format_progress(state, sw.failed
        and ("切难度失败，正在返回%s直接抓捕"):format(diff_map_label(sw.origin_map_id))
        or ("已切至 Lv.%d，正在返回%s"):format(sw.target_lv, diff_map_label(sw.origin_map_id)))
end

local function step_diff_switch(state, ctx, scene)
    local sw = state.diff_switch
    if not sw then return end
    local now = state.clock or 0

    if sw.stage == "check_battle" then
        local info = actions.get_world_difficulty_info and actions.get_world_difficulty_info(scene, sw.origin_map_id) or nil
        if info and info.cur == sw.target_lv then
            finish_diff_switch(state, ctx, scene, sw, true)
            return
        end
        local in_combat, combat_reason = false, nil
        if actions.in_battle then
            local ok_b, b, r = pcall(actions.in_battle, scene)
            if ok_b and b == true then in_combat, combat_reason = true, r end
        end
        if in_combat and not sw.used_transit then
            if start_transit_out(state, ctx, scene, sw, "检测到战斗中(" .. tostring(combat_reason or "combat") .. ")") then
                return
            end
        end
        sw.stage = "request"
        sw.stage_since = now
    end

    if sw.stage == "transit_out" then
        if scene.map_id == sw.transit_map_id then
            sw.arrived_at = sw.arrived_at or now
            if now - sw.arrived_at < diff_transit_out_settle then
                format_progress(state, ("已抵达%s脱战，准备切难度 Lv.%d"):format(
                    diff_map_label(sw.transit_map_id), sw.target_lv))
                return
            end
            sw.stage = "request"
            sw.stage_since = now
        elseif now - sw.stage_since >= diff_transit_out_timeout then
            finish_diff_switch(state, ctx, scene, sw, false, "transit_out_timeout")
            return
        else
            format_progress(state, ("正在传回%s脱战…"):format(diff_map_label(sw.transit_map_id)))
            return
        end
    end

    if sw.stage == "request" then
        if not actions.request_world_difficulty then
            if sw.used_transit and scene.map_id ~= sw.origin_map_id then
                sw.failed, sw.fail_reason = true, "no_api"
                start_transit_back(state, ctx, scene, sw)
            else
                finish_diff_switch(state, ctx, scene, sw, false, "no_api")
            end
            return
        end
        local ok_req, req_err = actions.request_world_difficulty(scene, sw.origin_map_id, sw.target_lv)
        if not ok_req then
            if sw.used_transit and scene.map_id ~= sw.origin_map_id then
                sw.failed, sw.fail_reason = true, tostring(req_err or "req_failed")
                start_transit_back(state, ctx, scene, sw)
            else
                finish_diff_switch(state, ctx, scene, sw, false, tostring(req_err or "req_failed"))
            end
            return
        end
        sw.stage = "wait_rsp"
        sw.stage_since = now
        format_progress(state, ("正在切换地图难度至 Lv.%d…"):format(sw.target_lv))
        return
    end

    if sw.stage == "wait_rsp" then
        local pstate, pval = actions.poll_world_difficulty(scene, sw.origin_map_id, sw.target_lv)
        if pstate == "done" then
            if actions.clear_world_difficulty then pcall(actions.clear_world_difficulty, scene) end
            if sw.used_transit and scene.map_id ~= sw.origin_map_id then
                start_transit_back(state, ctx, scene, sw)
            else
                sw.stage = "settle"
                sw.stage_since = now
                format_progress(state, ("已切换至 Lv.%d，等待怪物原地刷新"):format(sw.target_lv))
            end
            return
        elseif pstate == "error" or (now - sw.stage_since >= diff_req_timeout) then
            local err_tag = pstate == "error" and ("err=" .. tostring(pval)) or "timeout"
            if actions.clear_world_difficulty then pcall(actions.clear_world_difficulty, scene) end
            if not sw.used_transit and pstate == "error" then
                if start_transit_out(state, ctx, scene, sw, "原地切难度被拒绝(" .. err_tag .. ")") then
                    return
                end
            end
            if sw.used_transit and scene.map_id ~= sw.origin_map_id then
                sw.failed, sw.fail_reason = true, err_tag
                start_transit_back(state, ctx, scene, sw)
            else
                finish_diff_switch(state, ctx, scene, sw, false, err_tag)
            end
            return
        end
        format_progress(state, ("正在等待地图难度切换至 Lv.%d…"):format(sw.target_lv))
        return
    end

    if sw.stage == "settle" then
        if actions.dismiss_pet_reward then pcall(actions.dismiss_pet_reward, scene) end
        if now - sw.stage_since < diff_settle_sec then
            format_progress(state, ("已切换至 Lv.%d，等待怪物原地刷新"):format(sw.target_lv))
            return
        end
        finish_diff_switch(state, ctx, scene, sw, true)
        return
    end

    if sw.stage == "transit_back" then
        if scene.map_id == sw.origin_map_id then
            sw.back_arrived_at = sw.back_arrived_at or now
            if now - sw.back_arrived_at < diff_transit_back_settle then
                format_progress(state, ("已返回%s，等待场景稳定…"):format(diff_map_label(sw.origin_map_id)))
                return
            end
            finish_diff_switch(state, ctx, scene, sw, not sw.failed, sw.fail_reason)
            return
        end
        local elapsed_back = now - sw.stage_since
        if not sw.transit_back_retried and elapsed_back >= diff_transit_back_retry then
            sw.transit_back_retried = true
            if ctx and ctx.log then
                ctx.log(("一键刷怪 · 返回%s(%d)等待较久，重试传送"):format(
                    diff_map_label(sw.origin_map_id), sw.origin_map_id))
            end
            if actions.transfer_map then pcall(actions.transfer_map, scene, sw.origin_map_id) end
        elseif elapsed_back >= diff_transit_back_timeout then
            M.stop(state, ("切难度后返回%s超时，请手动返回原地图"):format(diff_map_label(sw.origin_map_id)), scene)
            return
        end
        format_progress(state, ("正在返回%s…"):format(diff_map_label(sw.origin_map_id)))
    end
end

local function begin_party_revive(state, ctx, scene, health)
    local now = state.clock or 0
    local origin_map_id = state.map_id or (scene and scene.map_id) or 0
    local picker = actions.pick_revive_map or actions.pick_safe_transit_map
    local revive_map_id = (picker and origin_map_id > 0) and picker(scene, origin_map_id) or nil
    if not revive_map_id or not actions.transfer_map then
        M.stop(state, "检测到队伍角色阵亡，但无法自动前往复活点，已自动停止", scene)
        return true
    end
    local cur = state.current
    if cur then
        if cur.phase == "catch_req" then
            pcall(actions.clear_catch_card, scene)
        end
        cur.phase = "travel"
        cur.force_move = true
        cur.placement = nil
        cur.search = {}
        cur.attacker_wait = nil
        cur.retry_at = nil
        cur.no_damage_since = nil
        cur.loading_watch = nil
        cur.catch_deadline = nil
        cur.catch_wait_deadline = nil
        cur.last_catch = nil
    end
    release_terrain(state)
    state.airborne_recovery = nil
    state.airborne_elapsed = 0

    local ok_t, err_t = actions.transfer_map(scene, revive_map_id)
    if not ok_t then
        M.stop(state, ("检测到队伍角色阵亡，前往%s复活失败(%s)，已自动停止"):format(
            diff_map_label(revive_map_id), tostring(err_t or "unknown")), scene)
        return true
    end

    state.party_revive = {
        stage = "transit_out",
        origin_map_id = origin_map_id,
        revive_map_id = revive_map_id,
        same_map = revive_map_id == origin_map_id,
        stage_since = now,
        arrived_at = nil,
        back_arrived_at = nil,
        back_retried = false,
        dead = health and health.dead or 1,
        total = health and health.total or 0,
    }
    if ctx and ctx.log then
        local dest_label = (revive_map_id == origin_map_id)
            and (diff_map_label(revive_map_id) .. "主城传送点")
            or diff_map_label(revive_map_id)
        ctx.log(("一键刷怪 · 检测到队伍角色阵亡(%d/%d)，正在前往%s(%d)复活"):format(
            health and health.dead or 1, health and health.total or 0,
            dest_label, revive_map_id))
    end
    format_progress(state, ("队伍角色阵亡，正在前往%s主城复活…"):format(diff_map_label(revive_map_id)))
    return true
end

local function step_party_revive(state, ctx, scene)
    local rv = state.party_revive
    if not rv then return end
    local now = state.clock or 0

    if rv.stage == "transit_out" then
        local arrived = false
        if rv.same_map then
            local in_tp = actions.transfer_in_progress and actions.transfer_in_progress(scene)
            arrived = (not in_tp) and (now - rv.stage_since >= 1.0)
        else
            arrived = scene.map_id == rv.revive_map_id
        end

        if arrived then
            rv.arrived_at = rv.arrived_at or now
            local h = actions.party_health and actions.party_health(scene) or nil
            if h and h.known and h.dead == 0 and h.alive > 0 then
                if now - rv.arrived_at < revive_out_settle then
                    format_progress(state, ("全队已在%s复活，准备返回%s…"):format(
                        diff_map_label(rv.revive_map_id), diff_map_label(rv.origin_map_id)))
                    return
                end
                if rv.same_map then
                    state.party_revive = nil
                    state.revive_cooldown_until = now + revive_cooldown_sec
                    if ctx and ctx.log then
                        ctx.log(("一键刷怪 · 全队已在%s复活，恢复刷怪"):format(diff_map_label(rv.origin_map_id)))
                    end
                    format_progress(state, "全队已复活，继续刷怪")
                    return
                end
                local ok_b, err_b = actions.transfer_map(scene, rv.origin_map_id)
                rv.stage = "transit_back"
                rv.stage_since = now
                rv.back_arrived_at = nil
                rv.back_retried = false
                if ctx and ctx.log then
                    if ok_b then
                        ctx.log(("一键刷怪 · 全队已在%s复活，正在返回%s继续刷怪"):format(
                            diff_map_label(rv.revive_map_id), diff_map_label(rv.origin_map_id)))
                    else
                        ctx.log(("一键刷怪 · 复活后返回%s(%d)初次请求失败(%s)，将自动重试"):format(
                            diff_map_label(rv.origin_map_id), rv.origin_map_id, tostring(err_b or "unknown")))
                    end
                end
                format_progress(state, ("全队已复活，正在返回%s…"):format(diff_map_label(rv.origin_map_id)))
                return
            end
            if now - rv.arrived_at >= revive_heal_timeout then
                M.stop(state, ("在%s等待复活超时（仍有角色阵亡），已自动停止"):format(
                    diff_map_label(rv.revive_map_id)), scene)
                return
            end
            format_progress(state, ("已抵达%s，等待全队复活回血…"):format(diff_map_label(rv.revive_map_id)))
            return
        end

        if now - rv.stage_since >= revive_out_timeout then
            M.stop(state, ("前往%s复活超时，已自动停止"):format(diff_map_label(rv.revive_map_id)), scene)
            return
        end
        format_progress(state, ("队伍角色阵亡，正在前往%s复活…"):format(diff_map_label(rv.revive_map_id)))
        return
    end

    if rv.stage == "transit_back" then
        if scene.map_id == rv.origin_map_id then
            rv.back_arrived_at = rv.back_arrived_at or now
            if now - rv.back_arrived_at < revive_back_settle then
                format_progress(state, ("已返回%s，等待场景稳定…"):format(diff_map_label(rv.origin_map_id)))
                return
            end
            state.party_revive = nil
            state.revive_cooldown_until = now + revive_cooldown_sec
            if state.current then
                state.current.phase = "travel"
                state.current.force_move = true
                state.current.placement = nil
                state.current.search = {}
            end
            if ctx and ctx.log then
                ctx.log(("一键刷怪 · 已返回%s，恢复刷怪"):format(diff_map_label(rv.origin_map_id)))
            end
            format_progress(state, ("已返回%s，继续刷怪"):format(diff_map_label(rv.origin_map_id)))
            return
        end
        local elapsed_back = now - rv.stage_since
        if not rv.back_retried and elapsed_back >= revive_back_retry then
            rv.back_retried = true
            if ctx and ctx.log then
                ctx.log(("一键刷怪 · 复活后返回%s(%d)等待较久，重试传送"):format(
                    diff_map_label(rv.origin_map_id), rv.origin_map_id))
            end
            if actions.transfer_map then pcall(actions.transfer_map, scene, rv.origin_map_id) end
        elseif elapsed_back >= revive_back_timeout then
            M.stop(state, ("复活后返回%s超时，已自动停止"):format(diff_map_label(rv.origin_map_id)), scene)
            return
        end
        format_progress(state, ("全队已复活，正在返回%s…"):format(diff_map_label(rv.origin_map_id)))
    end
end

local function maybe_trigger_party_revive(state, ctx, scene, dt, force)
    if not actions.party_health then return false end
    if state.party_revive or state.diff_switch or state.dual_switch then return false end
    local now = state.clock or 0
    if not force and now < (state.revive_cooldown_until or 0) then return false end
    local cur = state.current
    local in_tp = (cur and cur.phase == "transfer_wait")
        or (state.airborne_recovery and state.airborne_recovery.transfer_complete ~= nil)
        or (actions.transfer_in_progress and actions.transfer_in_progress(scene) == true)
    if in_tp then return false end
    if not force then
        state.revive_check_in = (state.revive_check_in or 0) - (dt or 0)
        if state.revive_check_in > 0 then return false end
        state.revive_check_in = revive_check_interval
    end
    local ok_h, h = pcall(actions.party_health, scene)
    if ok_h and h and h.known and h.dead > 0 then
        return begin_party_revive(state, ctx, scene, h)
    end
    return false
end

local function start_group(state, scene, entry, ctx)
    session.begin(state, scene)
    local standoff = entry.has_catch and catch_standoff or (entry.is_boss and boss_standoff or normal_standoff)
    state.current = {
        id = entry.id,
        target = entry,
        phase = "travel",
        standoff = standoff,
        search = {},
        elapsed = 0,
        killed_slots = {},
        skip_slots = {},
        damaged_slots = {},
        approached_slots = {},
        catch_rejects = 0,
        req_errors = 0,
        stepped_close = standoff <= boss_standoff + 0.5
    }
    state.waiting_respawn = false
    state.waiting_since = nil
    state.waiting_text_sec = nil
    state.waiting_base_text = nil
    state.paused_by_ui = nil
    if entry.has_catch and diff_feature_enabled(state) then
        local st = (type(entry.special_type) == "number" and entry.special_type > 0) and entry.special_type or nil
        local ok_c = st and can_catch_now(scene, state, false, st)
            or (can_catch_now(scene, state, false, 1) or can_catch_now(scene, state, false, 2))
        if ok_c then
            local need, dinfo = should_boost_diff(state, scene, entry.id)
            if need and dinfo then
                begin_diff_switch(state, ctx, scene, "boost", dinfo.max, dinfo.cur, entry.id)
                return
            end
        end
    end
    format_progress(state, entry.has_catch and "前往特殊奇波抓捕" or (entry.is_boss and "前往世界Boss奇波" or "前往下一波奇波"))
end

local function step_closer(state, cur, member, standoff, reason_text)
    cur.target = {
        id = cur.id, kind = "kibo", slot = member.slot,
        x = member.x, y = member.y, z = member.z,
        has_catch = cur.target.has_catch, has_kill = cur.target.has_kill, is_boss = member.is_boss or cur.target.is_boss
    }
    cur.standoff = standoff
    cur.stepped_close = standoff <= boss_standoff + 0.5
    cur.force_move = true
    cur.placement, cur.arrival_check, cur.arrival_limit = nil, nil, nil
    cur.search = {}
    cur.no_damage_since = nil
    cur.retry_at = nil
    cur.loading_watch = nil
    release_terrain(state)
    cur.phase = "travel"
    format_progress(state, reason_text or "靠近目标触发战斗")
end

local function pick_nearest_unloaded(state, scene, cur, members)
    if not members or #members == 0 then return nil end
    local origin = player_xyz(scene)
    local just_arrived = cur.placement and cur.load_started and state.clock - cur.load_started < arrival_grace
    local best, best_d2, waiting
    for _, m in ipairs(members) do
        if not cur.skip_slots[m.slot] and not cur.killed_slots[m.slot] then
            local d2 = origin and dist_sq(origin, m) or 0
            -- AOI can still report out-of-range after landing. Let nearby ordinary
            -- slots bind before spending an approach or leaving for another member.
            if origin and not m.entity_id and not m.is_boss and not m.has_catch
                and (d2 <= normal_load_range^2 or (just_arrived and d2 <= actions.kill_range^2)) then
                waiting = true
            elseif (cur.approached_slots[m.slot] or 0) < 2 and (not best or d2 < best_d2) then
                best, best_d2 = m, d2
            end
        end
    end
    -- One stale flag must not strand a different reachable sibling for the full model timeout.
    if waiting and (not best or not cur.loading_watch
        or state.clock - cur.loading_watch.since < sibling_load_timeout) then
        return nil, true
    end
    return best
end

local function get_catch_card(scene, state, special_type, pet_id)
    local fn = actions.best_catch_card or actions.best_purple_card
    if not fn then return nil, nil end
    return fn(scene, state and state.options and state.options.card_opts, special_type, pet_id)
end

local function is_box_full(scene, force)
    return actions.pet_box_full ~= nil and actions.pet_box_full(scene, force) == true
end

can_catch_now = function(scene, state, force_box, special_type, pet_id)
    if is_box_full(scene, force_box) then return false, "box_full", nil end
    local card, reason = get_catch_card(scene, state, special_type, pet_id)
    if card then return true, nil, card end
    -- 纯闪光在尚未加载出物种 pet_id 前，若用户配置了自定义纯闪光规则，需允许前往核实种类（命中且缺卡时再就地停手弹窗）
    if special_type == 2 and not pet_id
        and actions.has_custom_shiny_rule
        and actions.has_custom_shiny_rule(state and state.options and state.options.card_opts) then
        return true, "custom_shiny_probe", nil
    end
    return false, reason or "no_card", nil
end

local function sync_scanned_specials(state, scene)
    local list = scene.kibo_specials
    if not list or #list == 0 then return end
    local box_checked, box_full = false, false
    local card_cache = {}
    for _, sp in ipairs(list) do
        local status
        if sp.action == "catch" then
            if not box_checked then
                box_checked = true
                box_full = is_box_full(scene)
            end
            if box_full then
                status = "未星结（奇波小屋已满）"
            else
                local st_key = sp.special_type or 1
                local has_card = card_cache[st_key]
                if has_card == nil then
                    has_card = get_catch_card(scene, state, st_key) ~= nil
                    card_cache[st_key] = has_card
                end
                status = has_card and "待星结" or "未星结（无可用星结卡）"
            end
        elseif sp.action == "keep" then
            status = kept_status
        else
            status = "未星结（待击杀）"
        end
        record_special(state, sp.id, sp.slot, sp.name, sp.special_type, status, true)
    end
    if state.last_status_text then
        format_progress(state, state.last_status_text)
    end
end

local function try_nearby_loaded(state, scene, exclude_id, force, ctx)
    if exclude_id and rounds.replaying(state) then return false end
    if not actions.find_loaded_nearby_group then return false end
    if actions.swimming(scene) or is_stuck_air(state) then return false end
    if not force and (state.nearby_check_in or 0) > 0 then return false end
    state.nearby_check_in = nearby_sweep_interval
    local catch_checked, can_catch = false, false
    local function lazy_can_catch()
        if not catch_checked then
            catch_checked = true
            can_catch = can_catch_now(scene, state, false, 1) or can_catch_now(scene, state, false, 2)
        end
        return can_catch
    end
    local ignore = active_hard_cooldowns(state, exclude_id)
    local entry, info = actions.find_loaded_nearby_group(scene, active_options(state), lazy_can_catch, ignore, actions.kill_range)
    if not entry then return false end
    if not entry.has_catch and not rounds.available(state, entry.id) then return false end
    state.cooldowns[entry.id] = nil
    release_terrain(state)
    start_group(state, scene, entry, ctx)
    state.current.phase = "process"
    if not state.diff_switch then
        format_progress(state, (#info.catch_members > 0 and lazy_can_catch())
            and "发现附近已加载特殊奇波，立即抓捕" or "发现附近已加载奇波，就地击杀")
    end
    return true, info
end

local function needs_maintenance_transfer(state, cur, d2)
    if cur.force_move or (cur.target and cur.target.has_catch) then return false end
    if cur.maintenance_transfer then return true end
    local moves = state.direct_moves_since_transfer or 0
    if moves < maintenance_transfer_min_moves then return false end
    local elapsed = (state.clock or 0) - (state.last_transfer_clock or 0)
    local far_enough = d2 >= maintenance_transfer_min_dist * maintenance_transfer_min_dist
    if (moves >= maintenance_transfer_moves and elapsed >= maintenance_transfer_min_interval and far_enough)
        or (moves >= maintenance_transfer_hard_moves and elapsed >= maintenance_transfer_hard_interval)
        or (elapsed >= maintenance_transfer_interval and far_enough)
        or elapsed >= maintenance_transfer_max_interval then
        cur.maintenance_transfer = true
        return true
    end
    return false
end

local function step_airborne_recovery(state, ctx, scene)
    local rec = state.airborne_recovery
    if not rec then return false end
    if rec.transfer_complete then
        local finished = rec.transfer_complete() == true
        if not finished and state.clock >= (rec.started or 0) + 0.4 then
            local origin = player_xyz(scene)
            local landing = rec.placement and (rec.placement.position or rec.placement.anchor)
            if origin and landing then
                local at_landing = dist_sq(origin, landing) <= arrival_range^2
                local moved_away = rec.origin and dist_sq(origin, rec.origin) >= 1
                local in_progress = actions.transfer_in_progress and actions.transfer_in_progress(scene)
                if at_landing and in_progress ~= true
                    and (moved_away or state.clock >= (rec.started or 0) + 2) then
                    finished = true
                end
            end
        end
        if finished or state.clock >= (rec.deadline or 0) then
            state.airborne_recovery = nil
            state.airborne_elapsed = 0
            state.airborne_recovery_until = state.clock + airborne_recovery_cooldown
        else
            format_progress(state, "角色悬空，等待脱困传送完成")
        end
        return true
    end
    local search = rec.search
    local transfer_complete_fn
    search.on_move = function(plan, transfer_complete)
        rec.placement = plan
        transfer_complete_fn = transfer_complete
    end
    local plan, reason = actions.recover_ground(scene, rec.origin, search)
    if reason == "planning_landing" then
        format_progress(state, "角色悬空，正在寻找脱困落点")
        return true
    end
    state.airborne_recovery_until = state.clock + airborne_recovery_cooldown
    if plan then
        state.airborne_elapsed = 0
        if ctx and ctx.log then ctx.log("一键刷怪 · 检测到角色持续悬空，已发起官方传送脱困") end
        if transfer_complete_fn then
            rec.transfer_complete = transfer_complete_fn
            rec.started = state.clock
            rec.deadline = state.clock + transfer_timeout
            rec.search = nil
            format_progress(state, "角色悬空，等待脱困传送完成")
        else
            state.airborne_recovery = nil
        end
        return true
    end
    state.airborne_recovery = nil
    return false
end

-- 位移后复验真实落点：若偏离计划落点且超出接近范围，在同一波内最多避开旧点重规划一次。
local function retry_arrival(state, ctx, scene, cur, info)
    if not cur.arrival_check or cur.arrival_corrected or cur.last_catch
        or not cur.placement or not cur.placement.position or not cur.travel_origin
        or not info or info.server_confirmed ~= true then return false end
    local actual = player_xyz(scene)
    if not actual then return false end
    local previous = cur.placement.position
    local limit = cur.target.catch_range or math.max(cur.standoff + 4,
        math.sqrt(dist_sq(previous, cur.target)) + 1)
    local distance = dist_sq(actual, cur.target)
    if distance <= limit^2 or dist_sq(actual, previous) < 1 then
        if state.clock - (cur.load_started or 0) >= arrival_grace then cur.arrival_check = nil end
        return false
    end
    if state.clock - (cur.load_started or 0) < arrival_grace then return true end
    if in_air(scene) or actions.swimming(scene)
        or (actions.transfer_in_progress and actions.transfer_in_progress(scene)) then return false end
    cur.arrival_check = nil
    if dist_sq(actual, cur.travel_origin) < 1 or distance > direct_move_range^2 then return false end
    cur.arrival_corrected, cur.arrival_limit = true, limit
    cur.force_move, cur.avoid_position = true, previous
    cur.phase, cur.search, cur.loading_watch = "travel", {}, nil
    release_terrain(state)
    if ctx and ctx.log then
        ctx.log(("一键刷怪 · 实际落点距目标 %.2f 米，距原计划落点 %.2f 米，重新规划一次 · 点位 %s"):format(
            math.sqrt(distance), math.sqrt(dist_sq(actual, previous)), tostring(cur.id)))
    end
    format_progress(state, "复验实际位置，重新寻找安全落点")
    return true
end

local function cancel_arrival_correction(state, cur)
    cur.force_move, cur.avoid_position, cur.arrival_limit = nil, nil, nil
    cur.search, cur.phase, cur.load_started, cur.load_window = {}, "wait_load", state.clock, local_load_timeout
    release_terrain(state)
end

local function step_travel(state, ctx, scene, cur)
    cur.loading_watch = nil
    local origin = player_xyz(scene)
    if not origin then return end
    local swimming = actions.swimming(scene)
    local stuck_air = is_stuck_air(state)
    local escaping = swimming or stuck_air

    -- If not swimming and not forced to reposition, check if members are ALREADY loaded in place!
    -- This lets us instantly kill aquatic/lake or nearby flying Kibos right from dry shore without moving,
    -- and redirects straight to live member coordinates instead of waiting at an empty group midpoint.
    local boss = cur.target.is_boss
    local inspect_here = not escaping and not cur.force_move
    if inspect_here or boss then
        local gstatus, info = actions.inspect_group(scene, cur.id, active_options(state), cur.killed_slots, cur.skip_slots,
            boss and cur.target or nil)
        if gstatus == "map_changed" then
            M.stop(state, "地图已切换，一键刷怪已停止", scene)
            return
        elseif gstatus == "completed" or gstatus == "excluded" then
            finish_current(state, scene, ctx, gstatus, info)
            return
        elseif gstatus == "retarget" then
            release_terrain(state)
            cur.search, cur.force_move, cur.avoid_position, cur.arrival_limit, cur.phase = {}, nil, nil, nil, "process"
            return
        elseif boss and gstatus == "loading" and not (info and info.server_confirmed) then
            cur.refresh_since = cur.refresh_since or state.clock
            if state.clock - cur.refresh_since >= local_load_timeout then
                abandon_current(state, ctx, "无法确认世界Boss刷新，暂不传送", fail_cooldown, false, scene)
            else
                format_progress(state, "正在确认世界Boss刷新状态")
            end
            return
        elseif inspect_here and gstatus == "ready" then
            if #info.catch_members > 0 or #info.kill_members > 0 then
                release_terrain(state)
                cur.search = {}
                cur.phase = "process"
                return
            end
            local sibling, waiting = pick_nearest_unloaded(state, scene, cur, info.unloaded_members)
            if waiting then
                release_terrain(state)
                cur.phase = "process"
                return
            elseif sibling then
                cur.approached_slots[sibling.slot] = (cur.approached_slots[sibling.slot] or 0) + 1
                step_closer(state, cur, sibling, catch_standoff, "前往未加载的奇波成员位置")
                return
            elseif not info.any_loading then
                finish_current(state, scene, ctx, "completed")
                return
            end
        end
        cur.refresh_since = nil
        -- Before departing or while preloading a distant target, sweep any eligible Kibo that just
        -- finished loading right next to the player (never interrupt a special Kibo catch trip).
        if inspect_here and not cur.target.has_catch and not cur.catch_slot and not cur.last_catch then
            local special = pick_catch_target(state, scene)
            if special and special.id ~= cur.id then
                local st = special.special_type
                local ok_c = (st and st > 0 and can_catch_now(scene, state, false, st))
                    or can_catch_now(scene, state, false, 1)
                    or can_catch_now(scene, state, false, 2)
                if ok_c then
                    release_terrain(state)
                    start_group(state, scene, special, ctx)
                    return
                end
            end
            if not boss and try_nearby_loaded(state, scene, cur.id, false, ctx) then return end
        end
    end

    local d2 = dist_sq(origin, cur.target)
    if cur.arrival_limit and (d2 <= cur.arrival_limit^2 or escaping or in_air(scene) or d2 > direct_move_range^2
        or (actions.transfer_in_progress and actions.transfer_in_progress(scene))) then
        cancel_arrival_correction(state, cur)
        return
    end
    if not escaping and not cur.force_move and d2 <= (cur.standoff + 4)^2 then
        release_terrain(state)
        cur.search = {}
        cur.phase = "wait_load"
        cur.load_started = state.clock
        cur.load_window = local_load_timeout
        return
    end

    -- Wait for active terrain preload probe (and PhysX MeshCollider instantiation) BEFORE raycasting.
    -- Never release the probe until move_to succeeds or the target is abandoned!
    local terrain = state.terrain
    if terrain and terrain.ready and not terrain.ready_since then
        terrain.polls = (terrain.polls or 0) + 1
        if terrain.ready() then
            terrain.ready_since = state.clock
            terrain.deadline = math.max(terrain.deadline, state.clock + terrain_water_grace)
        elseif state.clock < terrain.deadline or terrain.polls < min_load_polls then
            format_progress(state, "正在预加载目标区域地形")
            return
        end
    end

    local maintenance = needs_maintenance_transfer(state, cur, d2)
    local use_teleport = placement.should_teleport(d2, swimming, maintenance or stuck_air)
    local search = cur.search
    if not search or search.use_teleport ~= use_teleport then
        local gain = cur.target.is_boss and 0 or min_approach_gain
        search = {use_teleport = use_teleport, avoid_position = cur.avoid_position,
            closer_than = cur.arrival_limit or (cur.avoid_position and not escaping and math.max(0, math.sqrt(d2) - gain) or nil),
            avoid_radius = cur.arrival_limit and 0.5 or nil}
        cur.search = search
    end
    if stuck_air and not search.avoid_position then
        search.avoid_position = origin
    end
    local transfer_complete_fn
    search.on_move = function(_, transfer_complete)
        transfer_complete_fn = transfer_complete
    end

    local plan, reason = actions.move_to(scene, cur.target, cur.standoff, use_teleport, search)
    if plan then
        cur.placement = plan
        release_terrain(state)
        cur.search = {}
        cur.force_move, cur.avoid_position, cur.arrival_limit = nil, nil, nil
        cur.used_teleport = use_teleport
        cur.travel_origin = origin
        cur.arrival_check = not cur.arrival_corrected and true or nil
        if use_teleport then
            if maintenance and ctx and ctx.log then
                ctx.log(("一键刷怪 · 定期触发官方传送清理流式缓存（已连续位移 %d 次，距上次传送 %.0f 秒）"):format(
                    state.direct_moves_since_transfer or 0, (state.clock or 0) - (state.last_transfer_clock or 0)))
            elseif stuck_air and ctx and ctx.log then
                ctx.log(("一键刷怪 · 检测到角色持续悬空，改为官方传送脱困 · 点位 %s"):format(tostring(cur.id)))
            end
            state.direct_moves_since_transfer = 0
            state.last_transfer_clock = state.clock or 0
            state.airborne_elapsed = 0
            cur.maintenance_transfer = nil
        else
            state.direct_moves_since_transfer = (state.direct_moves_since_transfer or 0) + 1
        end
        if use_teleport and transfer_complete_fn then
            cur.phase = "transfer_wait"
            cur.transfer_complete = transfer_complete_fn
            cur.transfer_started = state.clock
            cur.transfer_deadline = state.clock + transfer_timeout
            cur.transfer_polls, cur.saw_transfer, cur.saw_landing = 0, nil, nil
            format_progress(state, "传送中，等待游戏确认完成")
        else
            cur.phase = "wait_load"
            cur.load_started = state.clock
            local load_wait = use_teleport and transfer_load_timeout
                or (d2 > 120^2 and far_move_load_timeout or local_load_timeout)
            cur.load_window = load_wait
            format_progress(state, use_teleport and "已传送，等待奇波加载" or "已位移到位，等待奇波加载")
        end
        return
    end
    if reason == "planning_landing" then
        format_progress(state, "正在寻找安全落点")
        return
    end

    cur.search = {}
    if reason == "unsafe_landing" then
        local has_column = actions.has_terrain_column and actions.has_terrain_column(scene, cur.target)
        if not terrain then
            local release, ready = actions.preload_terrain(scene, cur.target)
            if release then
                terrain = {release = release, ready = ready, deadline = state.clock + terrain_timeout}
                state.terrain = terrain
            elseif has_column == false then
                terrain = {
                    release = function() end,
                    ready = function() return actions.has_terrain_column(scene, cur.target) == true end,
                    deadline = state.clock + 0.6
                }
                state.terrain = terrain
            end
        end
        if terrain and has_column == true then
            terrain.column_since = terrain.column_since or state.clock
        end
        -- Over water, the center column has no ground collider even after surrounding shore terrain loads;
        -- fall back to terrain.ready_since + terrain_water_grace so shore rings get one clean post-load attempt.
        local grace_since = terrain and (terrain.column_since or terrain.ready_since)
        local grace_dur = (terrain and terrain.column_since) and terrain_ready_grace or terrain_water_grace
        if terrain and state.clock < terrain.deadline
            and not (terrain.ready_since and grace_since and state.clock >= grace_since + grace_dur) then
            format_progress(state, "正在预加载目标区域地形")
            return
        end
        if cur.arrival_limit then
            cancel_arrival_correction(state, cur)
            format_progress(state, "没有更近的安全落点，继续等待奇波加载")
            return
        end
        if cur.avoid_position and not escaping then
            -- Already in attack range. A failed closer landing must not cancel the fight.
            release_terrain(state)
            cur.force_move, cur.avoid_position, cur.phase = nil, nil, "process"
            format_progress(state, "没有更近的安全落点，原地继续攻击")
            return
        end
        abandon_current(state, ctx, terrain and "预加载后仍找不到安全落点，跳过该波奇波" or "找不到安全落点，跳过该波奇波", fail_cooldown, false, scene)
        return
    end

    abandon_current(state, ctx, "位移失败(" .. tostring(reason) .. ")，跳过该波奇波", fail_cooldown, false, scene)
end

local function step_transfer_wait(state, ctx, scene, cur)
    cur.transfer_polls = (cur.transfer_polls or 0) + 1
    local finished = cur.transfer_complete and cur.transfer_complete() == true
    if not finished and state.clock >= (cur.transfer_started or 0) + 0.4 then
        local origin = player_xyz(scene)
        local landing = cur.placement and (cur.placement.position or cur.placement.anchor)
        if origin and landing then
            local at_landing = dist_sq(origin, landing) <= arrival_range^2
            local moved_away = cur.travel_origin and dist_sq(origin, cur.travel_origin) >= 1
            local in_progress = actions.transfer_in_progress and actions.transfer_in_progress(scene)
            if (in_progress and not cur.saw_transfer) or (at_landing and not cur.saw_landing) then
                cur.transfer_deadline, cur.transfer_polls = state.clock + transfer_timeout, 0
                cur.saw_transfer = cur.saw_transfer or in_progress
                cur.saw_landing = cur.saw_landing or at_landing
            end
            if at_landing and in_progress ~= true
                and (moved_away or state.clock >= (cur.transfer_started or 0) + 2) then
                finished = true
            end
        end
    end
    if finished then
        cur.transfer_complete, cur.transfer_started, cur.transfer_deadline = nil, nil, nil
        cur.phase = "wait_load"
        cur.load_started = state.clock
        cur.load_window = transfer_load_timeout
        format_progress(state, "已传送到位，等待奇波加载")
        return
    end
    if cur.transfer_polls >= min_load_polls and state.clock >= (cur.transfer_deadline or 0) then
        abandon_current(state, ctx, "传送确认超时，跳过该波奇波", fail_cooldown, false, scene)
        return
    end
    format_progress(state, "传送中，等待游戏确认完成")
end

local function find_unskipped(members, skip_slots)
    if not members then return nil end
    for _, m in ipairs(members) do
        if not skip_slots[m.slot] then return m end
    end
    return nil
end

-- Catch defense includes the current group. Only the default element mode
-- allows it to clear unrelated enemies and ignore the Boss switch.
local function add_nearby(state, scene, cur, list, catch_slot, catch_id, loading_only)
    if not actions.find_loaded_kibos_in_range then return end
    local defending = catch_slot ~= nil
    if state.clock < (cur.sweep_at or 0) and cur.defending == defending then return end
    cur.defending = defending
    cur.sweep_at = state.clock + nearby_sweep_interval
    cur.nearby_retry = cur.nearby_retry or {}
    local options = active_options(state)
    if defending and not (options and options.pet_ids) then options = nil end
    local nearby = actions.find_loaded_kibos_in_range(scene, actions.kill_range, cur.id, options, nil, defending)
    for _, m in ipairs(nearby) do
        local same = m.wmid == cur.id
        local eid = m.entity_id
        local ok_boss = not (loading_only and m.is_boss)
        if m.is_kibo and ok_boss and not m.is_mythical and m.special_type == 0
            and eid and eid ~= catch_id and m.wmid and m.slot ~= nil
            and (not same or (defending and m.slot ~= catch_slot
                and not cur.killed_slots[m.slot] and not cur.skip_slots[m.slot]))
            and (defending or not on_cooldown(state, m.wmid))
            and not (loading_only and state.late_deaths and state.late_deaths[eid])
            and state.clock >= (cur.nearby_retry[eid] or 0) then
            resume_slot(cur, m)
            list[#list + 1] = m
            cur.sweep_at = state.clock
        end
    end
end

local function nearby_result(state, scene, cur, m, res)
    if res == "pending_death" then
        track_death(state, cur, m)
    elseif res == "killed" then
        if m.wmid == cur.id then cur.killed_slots[m.slot] = true end
        cur.nearby_retry[m.entity_id] = math.huge
        credit_kill(state, scene, m.wmid or cur.id)
    elseif res ~= "damaged" and res ~= "probing" and res ~= "waiting_text" then
        cur.nearby_retry[m.entity_id] = state.clock + 1
    end
end

local function pick_loading_neighbor(state, scene, current_id)
    local origin = player_xyz(scene)
    if not origin then return nil end
    for id, entry in pairs(scene.kibo_targets or {}) do
        if id ~= current_id and entry.has_kill and not entry.is_boss and not entry.no_server_data
            and not on_cooldown(state, id) and dist_sq(origin, entry) <= actions.kill_range^2 then
            return entry
        end
    end
    return nil
end

-- 等模型流式加载期间，若快照内已有 50m 范围内可处理的普通怪，原地顺手清理（不移动、不切主目标、不碰特殊/Boss）。
local function sweep_loading_neighbors(state, scene, cur, info)
    if not cur.placement or cur.arrival_check or not info or info.server_confirmed ~= true
        or cur.target.has_catch or cur.target.is_boss or cur.catch_slot or cur.last_catch
        or state.clock < (cur.sweep_at or 0)
        or in_air(scene) or actions.swimming(scene)
        or (actions.transfer_in_progress and actions.transfer_in_progress(scene)) then return end
    if has_catch_candidate(state, scene) then
        cur.sweep_at = state.clock + nearby_sweep_interval
        return
    end
    if not pick_loading_neighbor(state, scene, cur.id) then
        cur.sweep_at = state.clock + nearby_sweep_interval
        return
    end
    local list = {}
    add_nearby(state, scene, cur, list, nil, nil, true)
    cur.sweep_at = state.clock + nearby_sweep_interval
    if #list == 0 then return end
    actions.combat_batch(scene, cur, list, function(m, hits, deadline)
        local res = actions.burst_kill(scene, m, hits, true, false, nil, deadline)
        if res == "map_changed" then
            M.stop(state, "地图已切换，一键刷怪已停止", scene)
            return false
        elseif res == "pending_death" then
            state.late_deaths = state.late_deaths or {}
            local until_time = state.clock + death_sync_grace
            state.late_deaths[m.entity_id] = {member = m, deadline = until_time, loading_neighbor = true}
            cur.nearby_retry[m.entity_id] = until_time
        else
            nearby_result(state, scene, cur, m, res)
        end
    end)
end

local function defend_catch(state, scene, cur, slot, entity_id)
    local list = {}
    add_nearby(state, scene, cur, list, slot, entity_id)
    if #list == 0 then return false end
    actions.combat_batch(scene, cur, list, function(m, hits, deadline)
        local res = actions.burst_kill(scene, m, hits, true, false, nil, deadline)
        if res == "map_changed" then
            M.stop(state, "地图已切换，一键刷怪已停止", scene)
            return false
        end
        nearby_result(state, scene, cur, m, res)
    end)
    return true
end

-- Track high-water marks, so a flickering entity or a repeated network
-- snapshot cannot restart the wait. Long frames alone never count as a stall.
local function load_stalled(state, cur, info)
    local watch = cur.loading_watch or {stage = -1, slots = {}, polls = 0}
    cur.loading_watch = watch
    local stage = info and info.load_stage or 0
    local progress = stage > watch.stage
    watch.stage = math.max(stage, watch.stage)
    if cur.placement or cur.target.is_boss or (info and (info.any_loading or info.load_stage)) then watch.streaming = true end
    for slot in pairs(info and info.loading_slots or {}) do
        local step = info.slot_stages and info.slot_stages[slot] or 0
        if step > (watch.slots[slot] or -1) then
            watch.slots[slot], progress = step, true
        end
    end
    if progress then watch.since, watch.polls = state.clock, 0 end
    watch.polls = watch.polls + 1
    local window = watch.streaming and model_load_timeout or cur.load_window or local_load_timeout
    return watch.polls >= min_load_polls and state.clock - watch.since >= window
end

local function waiting_for_attacker(state, ctx, scene, cur, result)
    if result ~= "no_hero" and result ~= "probing" then
        cur.attacker_wait = nil
        return false
    end
    if result == "no_hero" and maybe_trigger_party_revive(state, ctx, scene, 0, true) then
        return true
    end
    local wait = cur.attacker_wait or {since = state.clock, polls = 0}
    cur.attacker_wait = wait
    wait.polls = wait.polls + 1
    if state.clock - wait.since >= model_load_timeout and wait.polls >= min_load_polls then
        abandon_current(state, ctx, "队伍角色或技能未就绪，稍后重试", fail_cooldown, false, scene)
    else
        format_progress(state, "等待队伍角色和技能就绪")
    end
    return true
end

-- Check the actual landing against the live Boss. A planned 4.5 m standoff
-- can put us on a much farther shore, or point to an obsolete spawn center.
local function approach_boss(state, ctx, scene, cur, m)
    if cur.damaged_slots[m.slot] or cur.boss_watch[m.slot].engaged then return false end
    local origin = player_xyz(scene)
    if not origin or not m.x or not m.y or not m.z then return false end
    local distance = math.sqrt(dist_sq(origin, m))
    local tries = (cur.boss_steps and cur.boss_steps[m.slot]) or 0
    if tries >= 2 or distance <= actions.boss_approach_range then return false end
    cur.boss_steps = cur.boss_steps or {}
    cur.boss_steps[m.slot] = tries + 1
    step_closer(state, cur, m, 3, "按世界Boss实际位置重新靠近")
    cur.avoid_position = origin
    ctx.log(("一键刷怪 · 【%s】未受击，实际距离 %.1f 米，重新靠近 · 点位 %s"):format(
        m.name or "世界Boss", distance, cur.id))
    return true
end

-- A new entity can take over the same spawn slot after BREAK.
local function boss_transition(state, scene, cur, m)
    cur.boss_watch = cur.boss_watch or {}
    local watch = cur.boss_watch[m.slot] or {}
    cur.boss_watch[m.slot] = watch
    return actions.boss_transition(scene, m, watch, state.clock)
end

-- The switch flag belongs to the whole battle. Once this slot has taken
-- damage, a live bar can become actionable before the flag clears. Require
-- a lower HP snapshot on the same entity before returning to full batches.
local function boss_attack_wait(state, ctx, scene, cur, m)
    local hold, resumed = boss_transition(state, scene, cur, m)
    local watch = cur.boss_watch[m.slot]
    if hold and not (watch.phase and watch.phase.active) then
        log_boss_wait(state, ctx, cur, m, watch, watch.switch_since, "全局战斗切换标记持续")
    end
    m.phase_probe = nil
    if not hold or not cur.damaged_slots[m.slot] or not m.hp or m.hp <= 0 then
        watch.phase = nil
        return hold, resumed
    end
    local phase = watch.phase
    if not phase or phase.id ~= m.entity_id then
        phase = {id = m.entity_id, next_probe = state.clock + phase_probe_interval}
        watch.phase = phase
    end
    if phase.hp and m.hp < phase.hp then
        if not phase.active and ctx.log then
            ctx.log(("一键刷怪 · 【%s】切换中已恢复受击，等待 %.2f 秒 · 点位 %s"):format(
                m.name or "世界Boss", state.clock - watch.switch_since, cur.id))
        end
        local first = not phase.active
        phase.active, phase.hp = true, m.hp
        return false, first
    end
    if state.clock < phase.next_probe then return true end
    phase.next_probe, phase.hp = state.clock + phase_probe_interval, m.hp
    m.phase_probe = true
    return false
end

local function step_process(state, ctx, scene, cur, info)
    if info.kept_specials then
        for _, sp in ipairs(info.kept_specials) do
            record_special(state, cur.id, sp.slot, sp.name, sp.special_type, kept_status, true)
        end
    end

    -- Priority 1: Catchable special Kibos.
    local catch_target = find_unskipped(info.catch_members, cur.skip_slots)
    if catch_target then
        resume_slot(cur, catch_target)
        cur.loading_watch = nil
        if catch_target.is_boss then
            local switching, resumed = boss_transition(state, scene, cur, catch_target)
            if switching then
                format_progress(state, "等待特殊Boss出场或转阶段")
                return
            elseif resumed then
                cur.no_damage_since, cur.retry_at, cur.attacker_wait = nil, nil, nil
            end
        end
        if is_box_full(scene, true) then
            cur.skip_slots[catch_target.slot] = true
            if cur.last_catch and cur.last_catch.slot == catch_target.slot then cur.last_catch = nil end
            local rec = record_special(state, cur.id, catch_target.slot, catch_target.name,
                catch_target.special_type, "未星结（奇波小屋已满）")
            if not state.box_full_logged then
                state.box_full_logged = true
                ctx.log("一键刷怪 · 奇波小屋已满，跳过特殊奇波（不杀也不星结） · " .. (rec and format_special_entry(rec) or ""))
            end
            state.cooldowns[cur.id] = state.clock + no_card_cooldown
            format_progress(state, "奇波小屋已满，跳过特殊奇波（不杀也不星结）")
            return
        end
        state.box_full_logged = nil
        if not actions.catch_allowed(scene) then
            cur.skip_slots[catch_target.slot] = true
            if cur.last_catch and cur.last_catch.slot == catch_target.slot then cur.last_catch = nil end
            state.hard_cooldowns = state.hard_cooldowns or {}
            state.hard_cooldowns[cur.id] = state.clock + no_card_cooldown
            local rec = record_special(state, cur.id, catch_target.slot, catch_target.name,
                catch_target.special_type, "未星结（当前场景禁止）")
            ctx.log(("一键刷怪 · %s · 点位 %s"):format(rec and format_special_entry(rec) or "当前场景禁止星结", tostring(cur.id)))
            format_progress(state, "当前场景不可星结，跳过特殊奇波")
            return
        end
        local card, card_reason = get_catch_card(scene, state, catch_target.special_type, catch_target.pet_id)
        if not card then
            if card_reason == "custom_shiny_missing" then
                local pet_name = tostring(catch_target.name or "奇波")
                record_special(state, cur.id, catch_target.slot, pet_name,
                    catch_target.special_type, "未星结（暂无指定星结卡，已就地停手）")
                local stop_msg = ("已发现【%s】纯闪光奇波，暂无指定星结卡，已就地停手"):format(pet_name)
                if ctx and ctx.log then
                    ctx.log(("一键刷怪 · 已发现【%s】纯闪光(pet_id=%d)，暂无指定星结卡，已就地停手保留目标"):format(
                        pet_name, tonumber(catch_target.pet_id) or 0))
                end
                if state.options and type(state.options.on_custom_shiny_no_card) == "function" then
                    pcall(state.options.on_custom_shiny_no_card, {
                        pet_id = catch_target.pet_id,
                        pet_name = pet_name,
                        special_type = catch_target.special_type,
                        map_id = scene and scene.map_id or state.map_id,
                        stop_msg = stop_msg,
                    })
                end
                M.stop(state, stop_msg, scene, { preserve_scene = true })
                return
            end
            if state.options and type(state.options.on_need_card) == "function" then
                pcall(state.options.on_need_card, catch_target.special_type)
            end
            cur.skip_slots[catch_target.slot] = true
            if cur.last_catch and cur.last_catch.slot == catch_target.slot then cur.last_catch = nil end
            local rec = record_special(state, cur.id, catch_target.slot, catch_target.name,
                catch_target.special_type, "未星结（无可用星结卡）")
            if not state.no_purple_logged then
                state.no_purple_logged = true
                ctx.log("一键刷怪 · 背包无可用特殊星结卡，已保留特殊奇波不击杀 · " .. (rec and format_special_entry(rec) or ""))
            end
            state.cooldowns[cur.id] = state.clock + no_card_cooldown
            format_progress(state, "无可用星结卡，保留特殊奇波")
            return
        end
        state.no_purple_logged = nil
        local reject = actions.check_catch_reject(scene, catch_target.data)
        if (reject == actions.catch_reject_none or reject == actions.catch_reject_hp_above)
            and diff_feature_enabled(state) then
            local need, dinfo = should_boost_diff(state, scene, cur.id)
            if need and dinfo then
                if catch_target.x and catch_target.y and catch_target.z then
                    cur.target = {
                        id = cur.id,
                        kind = "kibo",
                        slot = catch_target.slot,
                        x = catch_target.x,
                        y = catch_target.y,
                        z = catch_target.z,
                        has_catch = true,
                        has_kill = cur.target and cur.target.has_kill or false,
                        is_boss = catch_target.is_boss or (cur.target and cur.target.is_boss) or false,
                        special_type = catch_target.special_type,
                    }
                end
                begin_diff_switch(state, ctx, scene, "boost", dinfo.max, dinfo.cur, cur.id)
                return
            end
        end
        if reject == actions.catch_reject_none or reject == actions.catch_reject_hp_above then
            if (not cur.defense_until or state.clock < cur.defense_until)
                and defend_catch(state, scene, cur, catch_target.slot, catch_target.entity_id) then
                if not state.running then return end
                cur.defense_until = cur.defense_until or (state.clock + catch_defense_grace)
                format_progress(state, "星结前清理附近普通奇波")
                return
            end
            cur.defense_until = nil
        end
        if reject == actions.catch_reject_hp_above then
            -- Special Boss above catch HP threshold: gently weaken without ever killing!
            if cur.retry_at and state.clock < cur.retry_at then
                return
            end
            cur.retry_at = nil
            local wres = actions.weaken_for_catch(scene, catch_target)
            if waiting_for_attacker(state, ctx, scene, cur, wres) then return end
            if wres == "map_changed" then
                M.stop(state, "地图已切换，一键刷怪已停止", scene)
                return
            elseif wres == "unsafe" then
                -- Give the game one more update to confirm eligibility, but
                -- never attack again while the target is at the safety limit.
                if cur.held_target ~= catch_target.entity_id then
                    cur.held_target = catch_target.entity_id
                    cur.retry_at = state.clock + 0.5
                    format_progress(state, "已停手，等待星结血量确认")
                    return
                end
                cur.skip_slots[catch_target.slot] = true
                cur.held_target = nil
                state.cooldowns[cur.id] = state.clock + fail_cooldown
                record_special(state, cur.id, catch_target.slot, catch_target.name,
                    catch_target.special_type, "未星结（防止误杀，已停手）")
                format_progress(state, "无法确认安全压血，保留特殊奇波")
                return
            elseif wres == "waiting_text" then
                return
            elseif wres == "no_damage" then
                local ever_damaged = cur.damaged_slots and cur.damaged_slots[catch_target.slot] == true
                if not ever_damaged and not catch_target.is_boss and not cur.stepped_close then
                    step_closer(state, cur, catch_target, boss_standoff, "靠近特殊Boss压血")
                    return
                end
                cur.no_damage_since = cur.no_damage_since or state.clock
                if catch_target.is_boss and not ever_damaged
                    and approach_boss(state, ctx, scene, cur, catch_target) then return end
                local timeout = (ever_damaged or catch_target.is_boss) and phase_lock_timeout or no_damage_timeout
                if ever_damaged or catch_target.is_boss then
                    cur.retry_at = actions.phase_retry_at(state.clock, cur.no_damage_since)
                end
                if state.clock - cur.no_damage_since >= timeout then
                    cur.skip_slots[catch_target.slot] = true
                    if cur.last_catch and cur.last_catch.slot == catch_target.slot then cur.last_catch = nil end
                    state.hard_cooldowns = state.hard_cooldowns or {}
                    state.hard_cooldowns[cur.id] = state.clock + hard_cooldown
                    cur.no_damage_since = nil
                    cur.retry_at = nil
                    local rec = record_special(state, cur.id, catch_target.slot, catch_target.name,
                        catch_target.special_type, "未星结（无法压血）")
                    ctx.log(("一键刷怪 · %s · 点位 %s"):format(rec and format_special_entry(rec) or "特殊奇波无法压血", tostring(cur.id)))
                else
                    format_progress(state, ever_damaged
                        and ("【%s】转阶段/锁血中，等待解除后继续压血"):format(catch_target.name or "特殊Boss")
                        or "等待特殊奇波可受击")
                end
                return
            end
            cur.damaged_slots = cur.damaged_slots or {}
            cur.damaged_slots[catch_target.slot] = true
            cur.no_damage_since = nil
            cur.retry_at = nil
            record_special(state, cur.id, catch_target.slot, catch_target.name, catch_target.special_type, "压血中")
            format_progress(state, "正在安全压血以抓捕特殊奇波")
            return
        elseif reject ~= actions.catch_reject_none then
            cur.skip_slots[catch_target.slot] = true
            if cur.last_catch and cur.last_catch.slot == catch_target.slot then cur.last_catch = nil end
            state.hard_cooldowns = state.hard_cooldowns or {}
            state.hard_cooldowns[cur.id] = state.clock + no_card_cooldown
            local rec = record_special(state, cur.id, catch_target.slot, catch_target.name,
                catch_target.special_type, "未星结（不可星结）")
            ctx.log(("一键刷怪 · %s(reason=%s) · 点位 %s"):format(
                rec and format_special_entry(rec) or "特殊奇波暂不可抓捕", tostring(reject), tostring(cur.id)))
            format_progress(state, "特殊奇波暂不可抓捕，已保留")
            return
        end

        if cur.last_catch and cur.last_catch.slot == catch_target.slot and is_last_catch_confirmed(scene, cur.last_catch) then
            reconcile_last_catch(state, ctx, scene, cur, "ready", info)
            return
        end

        actions.clear_catch_card(scene)
        if actions.request_catch_card(scene, card.id) then
            cur.phase = "catch_req"
            cur.catch_card = card
            cur.catch_slot = catch_target.slot
            cur.catch_name = catch_target.name
            cur.catch_special_type = catch_target.special_type
            cur.catch_entity_id = catch_target.entity_id
            cur.catch_polls = 0
            cur.catch_deadline = state.clock + catch_req_timeout
            record_special(state, cur.id, catch_target.slot, catch_target.name, catch_target.special_type, "星结中")
            format_progress(state, ("正在使用%s(%d)抓捕【%s】（%s）"):format(
                card.name, card.num, catch_target.name or "奇波", targets.kibo_special_label(catch_target.special_type)))
        else
            abandon_current(state, ctx, "发起星结请求失败，稍后重试", fail_cooldown, false, scene)
        end
        return
    end

    -- Attack loaded siblings and eligible neighbors together. Only the
    -- current group's slots control movement, retries and completion.
    local list = {}
    cur.attempts = cur.attempts or {}
    local pending, switching = false, false
    for _, m in ipairs(info.kill_members) do
        if not cur.skip_slots[m.slot] and not cur.killed_slots[m.slot] then
            pending = true
            resume_slot(cur, m)
            local attempt = cur.attempts[m.entity_id]
            local hold, resumed
            if m.is_boss then
                hold, resumed = boss_attack_wait(state, ctx, scene, cur, m)
                if resumed then
                    if attempt then attempt.since, attempt.retry_at = nil, nil end
                    cur.attacker_wait = nil
                end
            end
            if hold then
                switching = true
            elseif m.phase_probe or not attempt or state.clock >= (attempt.retry_at or 0) then
                list[#list + 1] = m
            end
        end
    end
    if pending then
        cur.loading_watch = nil
        add_nearby(state, scene, cur, list)
        local closer, stalled, waiting, progress, killed, origin
        if switching then stalled = "等待世界Boss出场或转阶段" end
        actions.combat_batch(scene, cur, list, function(m, hits, deadline)
            local res = actions.burst_kill(scene, m, m.phase_probe and 1 or hits,
                state.options.keep_flash, false, ctx.log, deadline)
            if res == "map_changed" then
                M.stop(state, "地图已切换，一键刷怪已停止", scene)
                return false
            end
            if m.wmid and m.wmid ~= cur.id then
                nearby_result(state, scene, cur, m, res)
                return
            end
            local attempt = cur.attempts[m.entity_id] or {damaged = cur.damaged_slots[m.slot]}
            cur.attempts[m.entity_id] = attempt
            if res == "damaged" or res == "pending_death" then cur.damaged_slots[m.slot] = true end
            if res == "protected" then
                cur.skip_slots[m.slot] = true
            elseif res == "pending_death" then
                track_death(state, cur, m)
                attempt.damaged, attempt.since, attempt.retry_at = true, nil, nil
                stalled = "等待奇波转阶段或确认死亡"
            elseif res == "killed" then
                cur.killed_slots[m.slot] = true
                credit_kill(state, scene, m.wmid or cur.id)
                killed = true
            elseif res == "damaged" then
                attempt.damaged, attempt.since, attempt.retry_at = true, nil, nil
                progress = m
            elseif m.phase_probe then
                -- A shielded probe must not spend the normal attack timeout.
                stalled = "等待世界Boss转阶段"
            elseif res == "probing" or res == "no_hero" then
                waiting = res
            elseif res == "no_damage" then
                attempt.since = attempt.since or state.clock
                if m.is_boss and attempt.damaged then
                    log_boss_wait(state, ctx, cur, m, attempt, attempt.since, "攻击未造成伤害")
                end
                local timeout = (attempt.damaged or m.is_boss) and phase_lock_timeout or no_damage_timeout
                if attempt.damaged or m.is_boss then
                    attempt.retry_at = actions.phase_retry_at(state.clock, attempt.since)
                end
                if state.clock - attempt.since >= timeout then
                    local reason = attempt.damaged and "锁血/无敌超时" or "无伤害响应"
                    cur.skip_slots[m.slot] = true
                    state.hard_cooldowns[cur.id] = state.clock + hard_cooldown
                    ctx.log(("一键刷怪 · 【%s】%s，跳过该目标 · 点位 %s"):format(m.name or "奇波", reason, cur.id))
                else
                    if m.is_boss and not attempt.damaged then
                        closer = closer or m
                    elseif not attempt.damaged and not cur.stepped_close and not closer
                        and state.clock - attempt.since >= attack_retry_grace and m.x and m.y and m.z then
                        -- Retry delayed HP updates in place. Only move for a real gap to the live target.
                        origin = origin or player_xyz(scene)
                        if origin and dist_sq(origin, m) > normal_close_range^2 then closer = m end
                    end
                    stalled = attempt.damaged and ("【%s】转阶段/锁血中，等待解除后继续击杀"):format(m.name or "Boss")
                        or (m.is_boss and "等待世界Boss出场或解除无敌" or "等待目标可受击")
                end
            end
        end)
        if not state.running then return end
        if waiting_for_attacker(state, ctx, scene, cur, not progress and not killed and waiting) then return end
        if closer and not progress and not switching then
            local attempt = cur.attempts[closer.entity_id]
            if not closer.is_boss then
                step_closer(state, cur, closer, boss_standoff, "靠近目标触发战斗")
                cur.avoid_position = origin
                attempt.since = nil
                return
            end
            if approach_boss(state, ctx, scene, cur, closer) then
                attempt.since, attempt.retry_at = nil, nil
                return
            end
        end
        if progress then
            format_progress(state, progress.is_boss and "正在速杀世界Boss奇波" or "正在击杀奇波")
        elseif stalled then
            format_progress(state, stalled)
        elseif killed then
            format_progress(state, "已击杀奇波，处理剩余目标")
        end
        if not killed then return end
        -- Reinspect once for the whole batch, including newly bound siblings.
        local status, remaining = actions.inspect_group(scene, cur.id, active_options(state), cur.killed_slots, cur.skip_slots)
        if status == "map_changed" then
            M.stop(state, "地图已切换，一键刷怪已停止", scene)
            return
        elseif status == "completed" or status == "excluded" then
            if not finish_current(state, scene, ctx, status, remaining) then return end
            format_progress(state, "本波已清完，切换下一波")
            return true
        elseif status ~= "ready" or #remaining.catch_members > 0 or #remaining.kill_members > 0 then
            return
        end
        info = remaining
    end

    -- A delayed AOI flag can outlive the landing. Do not hop to the same
    -- spawn again, or count an exhausted approach budget as completion.
    local waiting_boss
    for _, m in ipairs(info.unloaded_members or {}) do
        if m.is_boss and not cur.skip_slots[m.slot] and not cur.killed_slots[m.slot]
            and ((cur.approached_slots[m.slot] or 0) >= 2
                or (not m.entity_id and cur.placement and dist_sq(cur.target, m) <= 1)) then
            waiting_boss = true
            break
        end
    end
    -- Let nearby models finish binding before moving out of their AOI for a distant sibling.
    local sibling, waiting = pick_nearest_unloaded(state, scene, cur, info.unloaded_members)
    if info.any_loading or waiting_boss or waiting then
        if waiting_for_death(state, cur) then return end
        if load_stalled(state, cur, info) then
            abandon_current(state, ctx, "同组奇波加载停滞，稍后重试", fail_cooldown, false, scene)
        else
            sweep_loading_neighbors(state, scene, cur, info)
            if state.running then
                format_progress(state, waiting_boss and "等待世界Boss模型和位置同步" or "等待同组其余奇波模型加载")
            end
        end
        return
    end

    -- Same-group siblings outside AOI create range.
    if sibling then
        cur.approached_slots[sibling.slot] = (cur.approached_slots[sibling.slot] or 0) + 1
        step_closer(state, cur, sibling, catch_standoff, "靠近同组剩余奇波")
        return
    end

    if not finish_current(state, scene, ctx, nil) then return end
    format_progress(state, "本波奇波已处理，寻找下一波")
    return true
end

local function step_catch_req(state, ctx, scene, cur)
    local status, val = actions.poll_catch_card(scene)
    if status == "pending" then
        cur.catch_polls = (cur.catch_polls or 0) + 1
        if cur.catch_polls >= min_load_polls and state.clock >= cur.catch_deadline then
            actions.clear_catch_card(scene)
            cur.req_errors = (cur.req_errors or 0) + 1
            local slot, name, stype = cur.catch_slot, cur.catch_name, cur.catch_special_type
            if cur.req_errors >= 3 then
                record_special(state, cur.id, slot, name, stype, "未星结（待重试）")
                abandon_current(state, ctx, "星结卡请求超时，稍后重试", fail_cooldown, false, scene)
            else
                record_special(state, cur.id, slot, name, stype, "待星结")
                clear_catch_fields(cur, true)
                cur.phase = "process"
            end
        end
        return
    end
    actions.clear_catch_card(scene)
    if status ~= "ready" then
        cur.req_errors = (cur.req_errors or 0) + 1
        local slot, name, stype = cur.catch_slot, cur.catch_name, cur.catch_special_type
        if cur.req_errors >= 3 then
            record_special(state, cur.id, slot, name, stype, "未星结（待重试）")
            abandon_current(state, ctx, "星结卡发放失败(err=" .. tostring(val) .. ")，稍后重试", fail_cooldown, false, scene)
        else
            record_special(state, cur.id, slot, name, stype, "待星结")
            clear_catch_fields(cur, true)
            cur.phase = "process"
        end
        return
    end

    local gstatus, info = actions.inspect_group(scene, cur.id, active_options(state), cur.killed_slots, cur.skip_slots)
    if gstatus == "map_changed" then
        actions.refund_catch_card(scene, cur.catch_card.ball_type, val)
        M.stop(state, "地图已切换，一键刷怪已停止", scene)
        return
    end
    local member = gstatus == "ready" and find_member_by_slot(info, cur.catch_slot)
    -- A popup for the previous throw can arrive while the retry card is in flight.
    if not member or (cur.last_catch and cur.last_catch.slot == cur.catch_slot
        and is_last_catch_confirmed(scene, cur.last_catch)) then
        actions.refund_catch_card(scene, cur.catch_card.ball_type, val)
        local reconciled, outcome = reconcile_last_catch(state, ctx, scene, cur, gstatus, info)
        if reconciled then
            if outcome == "caught" then
                cur.phase = "process"
                format_progress(state, "已成功抓捕特殊奇波！")
            end
            return
        end
        local slot, name, stype = cur.catch_slot, cur.catch_name, cur.catch_special_type
        clear_catch_fields(cur, true)
        if gstatus == "completed" or gstatus == "excluded" then
            local rec = record_special(state, cur.id, slot, name, stype, "未星结（目标已消失）")
            if rec and ctx and ctx.log then
                ctx.log(("一键刷怪 · %s · 点位 %s"):format(format_special_entry(rec), tostring(cur.id)))
            end
        else
            record_special(state, cur.id, slot, name, stype, "待星结")
        end
        cur.phase = "process"
        return
    end

    local hit_res, hit_code = actions.hit_catch_monster(scene, member.handle, cur.catch_card.ball_type, val)
    if hit_res == "accepted" then
        cur.phase = "catch_wait"
        cur.catch_entity_id = member.entity_id or cur.catch_entity_id
        cur.catch_wait_deadline = state.clock + catch_perform_timeout
        cur.catch_idle_since = nil
        cur.catch_confirmed_since = nil
        if cur.last_catch and cur.last_catch.entity_id then
            -- Overlap flag avoids attributing an earlier popup/pet_count bump to this new throw.
        end
        local prev_cstate = query_catch_state(scene, member.handle, cur.catch_entity_id)
        cur.last_catch = {
            slot = cur.catch_slot,
            name = cur.catch_name,
            special_type = cur.catch_special_type,
            entity_id = cur.catch_entity_id,
            card_id = cur.catch_card and cur.catch_card.id or nil,
            card_name = cur.catch_card and cur.catch_card.name or nil,
            handle = member.handle,
            pet_count_before = actions.pet_count and actions.pet_count(scene) or nil,
            cached_failure = prev_cstate == "failed",
            overlapping = state.late_catches ~= nil and next(state.late_catches) ~= nil,
            confirmed = false,
            at = state.clock
        }
        format_progress(state, "星结卡已命中特殊奇波，等待抓捕结果")
        return
    end

    cur.catch_rejects = (cur.catch_rejects or 0) + 1
    local slot, name, stype = cur.catch_slot, cur.catch_name, cur.catch_special_type
    if not cur.stepped_close then
        record_special(state, cur.id, slot, name, stype, "待星结")
        clear_catch_fields(cur, true)
        step_closer(state, cur, member, 4.5, "靠近特殊奇波抓捕")
        return
    end
    if cur.catch_rejects >= 5 then
        record_special(state, cur.id, slot, name, stype, "未星结（待重试）")
        abandon_current(state, ctx, ("特殊奇波抓捕被弹开(code=%s)，稍后重试"):format(tostring(hit_code or hit_res)), fail_cooldown, false, scene)
    else
        record_special(state, cur.id, slot, name, stype, "待星结")
        clear_catch_fields(cur, true)
        cur.phase = "process"
    end
end

local function step_catch_wait(state, ctx, scene, cur)
    local lc = cur.last_catch
    local gstatus, info = actions.inspect_group(scene, cur.id, active_options(state), cur.killed_slots, cur.skip_slots)
    if gstatus == "map_changed" then
        M.stop(state, "地图已切换，一键刷怪已停止", scene)
        return
    end
    local member = gstatus == "ready" and find_member_by_slot(info, cur.catch_slot) or nil
    local unloaded = gstatus == "ready" and (find_unloaded_by_slot(info, cur.catch_slot)
        or slot_loading(info, cur.catch_slot)) or nil
    local cstate, cbusy = query_catch_state(scene, lc.handle, lc.entity_id)
    local confirmed = is_last_catch_confirmed(scene, lc, cstate)

    local target_gone = (gstatus == "completed") or (gstatus == "ready" and not member and not unloaded)
    if target_gone or gstatus == "excluded" then
        if confirmed then
            record_caught(state, ctx, cur, scene)
            cur.phase = "process"
            format_progress(state, "已成功抓捕特殊奇波！")
        else
            lc.gone_since = lc.gone_since or state.clock
            if state.clock < lc.gone_since + catch_confirm_timeout then
                format_progress(state, "目标已消失，等待星结结果确认")
                return
            end
            local rec = record_special(state, cur.id, cur.catch_slot, cur.catch_name, cur.catch_special_type, "星结结果未确认")
            if rec and ctx and ctx.log then
                ctx.log(("一键刷怪 · %s · 点位 %s"):format(format_special_entry(rec), tostring(cur.id)))
            end
            state.late_catches = state.late_catches or {}
            state.late_catches[{
                slot = lc.slot,
                name = lc.name,
                special_type = lc.special_type,
                entity_id = lc.entity_id,
                card_id = lc.card_id,
                card_name = lc.card_name,
                pet_count_before = lc.pet_count_before,
                cached_failure = lc.cached_failure,
                overlapping = lc.overlapping,
                deadline = state.clock + 15
            }] = cur.id
            clear_catch_fields(cur, false)
            cur.phase = "process"
            format_progress(state, "星结结果待延迟确认，继续处理")
        end
        return
    end
    lc.gone_since = nil

    if confirmed then
        if cbusy and state.clock < cur.catch_wait_deadline then
            cur.catch_confirmed_since = state.clock
            format_progress(state, "星结成功，等待抓捕动画完成")
            return
        end
        cur.catch_confirmed_since = cur.catch_confirmed_since or state.clock
        local confirm_wait = (gstatus == "loading" or unloaded) and 1.5 or catch_confirm_timeout
        if state.clock >= cur.catch_confirmed_since + confirm_wait then
            record_caught(state, ctx, cur, scene)
            cur.phase = "process"
            format_progress(state, "已成功抓捕特殊奇波！")
            return
        end
        format_progress(state, "星结成功，等待奇波入箱同步")
        return
    end

    if gstatus == "loading" or unloaded then
        if load_stalled(state, cur, info) then
            record_special(state, cur.id, cur.catch_slot, cur.catch_name, cur.catch_special_type, "星结结果未确认")
            abandon_current(state, ctx, "等待星结目标同步停滞，稍后重试", fail_cooldown, false, scene)
        else
            format_progress(state, "等待星结目标同步")
        end
        return
    end
    cur.loading_watch = nil
    local elapsed = state.clock - lc.at
    if cstate == "performing" and state.clock < cur.catch_wait_deadline then
        cur.catch_idle_since = nil
        return
    end
    if cstate == "idle" then
        cur.catch_idle_since = cur.catch_idle_since or state.clock
    end
    if elapsed + 1e-6 < 0.8 then return end

    if cstate == "idle" and state.clock < cur.catch_wait_deadline then
        -- Wait briefly after IsTargetPerforming turns false so SendRealTimeCatchPlayOver
        -- can finish despawning the captured Kibo before we treat it as a breakout.
        if state.clock - cur.catch_idle_since + 1e-6 < catch_settle_grace then
            format_progress(state, "星结动画结束，等待抓捕结算")
            return
        end
    end

    -- Broke out of the card (or timed out): return to process phase to throw another card.
    if ctx and ctx.log then
        ctx.log(("一键刷怪 · 特殊奇波挣脱，继续星结 · 【%s】（%s）· 点位 %s"):format(
            cur.catch_name or "奇波", targets.kibo_special_label(cur.catch_special_type), tostring(cur.id)))
    end
    record_special(state, cur.id, cur.catch_slot, cur.catch_name, cur.catch_special_type, "待星结")
    clear_catch_fields(cur, true)
    cur.phase = "process"
    format_progress(state, "特殊奇波挣脱，继续星结抓捕")
end

has_catch_candidate = function(state, scene)
    local list = scene.kibo_targets
    if not list then return false end
    for id, entry in pairs(list) do
        if entry.has_catch and not on_cooldown(state, id) then return true end
    end
    return false
end

local function format_wait_elapsed(sec)
    local s = math.max(0, math.floor(tonumber(sec) or 0))
    if s < 60 then
        return ("%d秒"):format(s)
    end
    local m = math.floor(s / 60)
    local r = s % 60
    return r > 0 and ("%d分%d秒"):format(m, r) or ("%d分钟"):format(m)
end

local function resolve_wait_base_text(state, catch_block_reason)
    if catch_block_reason == "box_full" then
        return "奇波小屋已满，等待奇波刷新"
    end
    if state.options and (state.options.pet_ids or state.options.any_elem or state.options.kill_boss) then
        return "等待奇波刷新"
    end
    return "未勾选击杀元素与世界Boss，仅等待特殊奇波刷新"
end

local function format_wait_text(base_text, elapsed_sec)
    local s = math.max(0, math.floor(tonumber(elapsed_sec) or 0))
    if s >= 1 then
        return ("%s（已等 %s · 点「停止」结束）"):format(base_text, format_wait_elapsed(s))
    end
    return ("%s（点「停止」结束）"):format(base_text)
end

-- 单图等待刷新时，若当前地图存在已知冷却中的目标点位，优先展示首批精确刷新倒计时，否则回落到已等待正计时。
local function format_single_wait(state, scene, base_text, elapsed_sec)
    local due = scene and scene.kibo_cooled_due
    local now = (state.grind_round and state.grind_round.now) or 0
    if due and now > 0 and due > now then
        local left = math.max(1, math.ceil(due - now))
        return ("%s（剩余 %02d:%02d · 点「停止」结束）"):format(base_text, left // 60, left % 60), -left
    end
    local waited = math.max(0, math.floor(tonumber(elapsed_sec) or 0))
    return format_wait_text(base_text, waited), waited
end

-- 仅在波次间隙且无未决结算时切换混合模式（指定系列 <-> 元素兜底），切换后必须完成新扫描再选点。
local function switch_hybrid(state, scene, fallback)
    state.hybrid_fallback, state.hybrid_checking = fallback or nil, (not fallback) or nil
    state.hybrid_check_at = nil
    state.waiting_respawn = false
    state.waiting_since = nil
    state.waiting_text_sec = nil
    state.waiting_base_text = nil
    state.await_scan = scene.kibo_scan_generation or 0
    scene.kibo_scan, scene.kibo_targets, scene.kibo_nearby = nil, nil, nil
    actions.begin_scan(scene)
    format_progress(state, fallback and "正在扫描元素奇波" or "重新核对指定奇波刷新")
end

local function acquire_target(state, scene, dt, ctx)
    if state.dual_switch or state.round_complete then return false end
    if state.hybrid_fallback and state.hybrid_check_at and state.clock >= state.hybrid_check_at
        and not state.current and not state.late_deaths and not state.late_catches
        and not state.airborne_recovery then
        switch_hybrid(state, scene, false)
        return false
    end
    if (scene.kibo_scan_generation or 0) <= (state.await_scan or 0) then
        if not scene.kibo_scan then actions.begin_scan(scene) end
        if state.waiting_respawn and not state.current then
            rounds.show_countdown(state, format_progress)
        end
        return false
    end
    if rounds.before_pick(state, ctx, scene, actions, format_progress) then return false end
    local can_catch, catch_block_reason = false, nil
    local has_special = has_catch_candidate(state, scene)
    if has_special then
        can_catch, catch_block_reason = can_catch_now(scene, state, false, 1)
        if not can_catch and catch_block_reason == "no_card" then
            can_catch, catch_block_reason = can_catch_now(scene, state, false, 2)
        end
    end
    -- 如果当前地图难度正处于为抓特殊奇波拉高的状态：
    -- 1. 还有其他待抓特殊奇波时，直接优先抓完，避免频繁来回切难度；
    -- 2. 所有待抓特殊奇波都处理完毕时，立即切回原低难度再继续刷普通怪/Boss。
    if state.diff_boosted then
        if has_special and can_catch then
            local next_special = pick_next_target(state, scene, true)
            if next_special and next_special.has_catch then
                start_group(state, scene, next_special, ctx)
                return true
            end
        end
        local need_r, rinfo = should_restore_diff(state, scene)
        if need_r and rinfo then
            begin_diff_switch(state, ctx, scene, "restore", state.diff_origin, rinfo.cur, nil)
            return false
        end
    end
    if rounds.replaying(state) then
        local entry = (can_catch and pick_catch_target(state, scene)) or rounds.pick(state, scene, on_cooldown)
        if entry then
            start_group(state, scene, entry, ctx)
            return true
        end
    end
    local boss = pick_boss(state, scene)
    if boss then
        start_group(state, scene, boss, ctx)
        return true
    end
    -- Sweep nearby loaded groups before ordinary travel targets.
    if try_nearby_loaded(state, scene, nil, true, ctx) then
        return true
    end
    local next_entry = pick_next_target(state, scene, can_catch)
    if next_entry then
        start_group(state, scene, next_entry, ctx)
        return true
    end
    if state.late_deaths or state.late_catches then
        format_progress(state, "等待击杀或星结结果确认")
        return false
    end
    if catch_block_reason ~= "box_full" and rounds.exhausted(state, ctx, scene, actions, session, format_progress) then
        return false
    end
    state.scan_in = (state.scan_in or 0) - dt
    local cooled_due = scene and scene.kibo_cooled_due
    local now_ts = (state.grind_round and state.grind_round.now) or 0
    if cooled_due and now_ts > 0 and now_ts >= cooled_due then
        scene.kibo_cooled_due = nil
        state.scan_in = 0
    end
    if state.scan_in <= 0 then
        state.await_scan = scene.kibo_scan_generation or 0
        actions.begin_scan(scene)
        state.scan_in = rescan_interval
    end
    local base_wait = resolve_wait_base_text(state, catch_block_reason)
    if not state.waiting_respawn then
        state.waiting_respawn = true
        state.waiting_since = state.clock or 0
        local wait_msg, wait_key = format_single_wait(state, scene, base_wait, 0)
        state.waiting_text_sec = wait_key
        state.waiting_base_text = base_wait
        session.waiting(state)
        local respawn = state.options and state.options.respawn
        if respawn and respawn.flush then pcall(respawn.flush, true) end
        if ctx and ctx.log then
            local st = scene and scene.kibo_scan_stats
            local nearby_note = ""
            if actions.diagnose_nearby_skipped then
                local ok_dn, dn = pcall(actions.diagnose_nearby_skipped, scene, active_options(state), actions.kill_range)
                if ok_dn and type(dn) == "string" and dn ~= "" then
                    nearby_note = " · 附近50m跳过: " .. dn
                elseif not ok_dn and dn then
                    nearby_note = " · 附近诊断异常: " .. tostring(dn)
                end
            end
            local filter_note = ""
            if state.options then
                if state.options.pet_ids then
                    local pids = {}
                    for pid in pairs(state.options.pet_ids) do pids[#pids + 1] = tonumber(pid) or 0 end
                    table.sort(pids)
                    local sample = {}
                    for idx = 1, math.min(#pids, 6) do sample[idx] = tostring(pids[idx]) end
                    local tail = #pids > 6 and ",..." or ""
                    filter_note = (" · 筛选=指定%d系[%s%s]"):format(#pids, table.concat(sample, ","), tail)
                elseif state.options.any_elem and state.options.elements then
                    local es = {}
                    for eid = 1, 9 do
                        if state.options.elements[eid] then es[#es + 1] = tostring(eid) end
                    end
                    filter_note = (" · 筛选=元素[%s]"):format(table.concat(es, ","))
                else
                    filter_note = " · 筛选=仅特殊"
                end
                if state.options.kill_boss == false then
                    filter_note = filter_note .. "/Boss关"
                end
            end
            local drop_note = ""
            if st and type(st.drops) == "table" then
                local keys = {"rec_nosync", "area_neg", "no_row", "no_grp", "no_en", "wm_filt", "unit_blk", "unit_dead", "no_pos", "excl_rng", "rand_nosync", "boss_nosync", "inactive", "complete", "rec_inact", "vis0", "respawn_cd"}
                local parts = {}
                for _, k in ipairs(keys) do
                    local v = st.drops[k]
                    if type(v) == "number" and v > 0 then
                        parts[#parts + 1] = k .. "=" .. tostring(v)
                    end
                end
                if #parts > 0 then
                    drop_note = " · 跳过明细(" .. table.concat(parts, ",") .. ")"
                end
            end
            if st then
                ctx.log(("一键刷怪 · 暂无符合筛选的目标，进入等待刷新（总点位 %d · 活跃 %d · 未同步 %d · 命中 %d · 特殊 %d · 每 %ds 自动重扫%s%s%s）"):format(
                    st.total or 0, st.active or 0, st.unconfirmed or 0, st.matched or 0, st.special or 0, rescan_interval, filter_note, drop_note, nearby_note))
            else
                ctx.log(("一键刷怪 · 暂无符合筛选的目标，进入等待刷新（每 %ds 自动重扫%s%s）"):format(rescan_interval, filter_note, nearby_note))
            end
        end
        local init_msg = format_single_wait(state, scene, base_wait, 0)
        format_progress(state, init_msg)
    else
        local waited = math.max(0, math.floor((state.clock or 0) - (state.waiting_since or state.clock or 0)))
        local wait_msg, wait_key = format_single_wait(state, scene, base_wait, waited)
        if wait_key ~= state.waiting_text_sec or base_wait ~= state.waiting_base_text then
            state.waiting_text_sec = wait_key
            state.waiting_base_text = base_wait
            format_progress(state, wait_msg)
        end
    end
    -- 指定系列均处于刷新冷却时，若开启元素兜底则自动切换至元素模式继续刷怪（每 4 秒核对主系列刷新）。
    if state.element_options and not state.hybrid_fallback and catch_block_reason ~= "box_full"
        and not state.late_deaths and not state.late_catches and not state.airborne_recovery
        and not state.dual_switch and not state.diff_switch then
        switch_hybrid(state, scene, true)
        return false
    end
    state.round_complete = state.options.once == true
    return false
end

function M.tick(state, ctx, scene, dt, allowed, pause_reason)
    if not state.running then
        return
    end
    if not ctx.world_ready() or not scene or not scene.map_id then
        state.airborne_elapsed = 0
        if state.airborne_recovery and not state.airborne_recovery.transfer_complete then
            state.airborne_recovery = nil
        end
        format_progress(state, "等待进入大世界")
        return
    end
    rounds.tick(state, ctx)
    local respawn = state.options and state.options.respawn
    if respawn and respawn.flush then pcall(respawn.flush, false) end
    local sw_active = state.diff_switch
    local rv_active = state.party_revive
    local allow_transit_map = sw_active and sw_active.used_transit
        and (scene.map_id == sw_active.origin_map_id or scene.map_id == sw_active.transit_map_id)
    local allow_revive_map = rv_active
        and (scene.map_id == rv_active.origin_map_id or scene.map_id == rv_active.revive_map_id)
    local allow_dual_map = state.dual_switch
        and (scene.map_id == state.dual_switch.from or scene.map_id == state.dual_switch.target)
    if state.map_id and scene.map_id ~= state.map_id and not allow_transit_map and not allow_revive_map and not allow_dual_map then
        M.stop(state, "地图已切换，一键刷怪已停止", scene)
        return
    end
    if not allow_transit_map and not allow_revive_map and not allow_dual_map then
        state.map_id = scene.map_id
    end

    -- Periodically dismiss pageGetPet / reward / world difficulty popups even if they temporarily hide the world HUD.
    state.reward_in = (state.reward_in or 0) - dt
    if state.reward_in <= 0 or (state.current and state.current.last_catch) or state.diff_switch then
        state.reward_in = 0.25
        local dismissed, page = actions.dismiss_pet_reward(scene)
        if dismissed then
            if page == "pageGetPet" then
                if state.current and state.current.last_catch then
                    local cur_active = state.current
                    local lc = cur_active.last_catch
                    lc.confirmed, lc.popup = true, true
                    if cur_active.phase ~= "catch_req" then
                        record_caught(state, ctx, cur_active, scene)
                        cur_active.phase = "process"
                        format_progress(state, "已成功抓捕特殊奇波！")
                    end
                else
                    poll_late_catches(state, ctx, scene, true)
                end
            end
            return
        end
    end

    if not allowed then
        state.airborne_elapsed = 0
        state.paused_by_ui = true
        if state.airborne_recovery and not state.airborne_recovery.transfer_complete then
            state.airborne_recovery = nil
        end
        format_progress(state, "已暂停：" .. (pause_reason or "等待世界界面"))
        return
    end
    local ready, not_ready_reason = actions.ready(scene)
    if not ready then
        state.airborne_elapsed = 0
        state.paused_by_ui = true
        if state.airborne_recovery and not state.airborne_recovery.transfer_complete then
            state.airborne_recovery = nil
        end
        if state.party_revive then
            state.clock = (state.clock or 0) + dt
            step_party_revive(state, ctx, scene)
            return
        end
        if not_ready_reason == "等待角色复活" then
            state.clock = (state.clock or 0) + dt
            if maybe_trigger_party_revive(state, ctx, scene, dt, true) then
                return
            end
        end
        format_progress(state, not_ready_reason or "等待角色就绪")
        return
    end

    state.clock = (state.clock or 0) + dt
    state.nearby_check_in = math.max(0, (state.nearby_check_in or 0) - dt)
    poll_late_deaths(state, scene)
    poll_late_catches(state, ctx, scene, false)
    if state.paused_by_ui then
        state.paused_by_ui = false
        if state.waiting_respawn and not state.current then
            if not rounds.show_countdown(state, format_progress) then
                local waited = math.max(0, math.floor((state.clock or 0) - (state.waiting_since or state.clock or 0)))
                local base_wait = state.waiting_base_text or resolve_wait_base_text(state, nil)
                local wait_msg, wait_key = format_single_wait(state, scene, base_wait, waited)
                state.waiting_text_sec = wait_key
                format_progress(state, wait_msg)
            end
        end
    end

    if state.diff_switch then
        step_diff_switch(state, ctx, scene)
        return
    end
    if state.party_revive then
        step_party_revive(state, ctx, scene)
        return
    end
    if state.dual_switch then
        rounds.step_switch(state, ctx, scene, actions, format_progress)
        return
    end

    if maybe_trigger_party_revive(state, ctx, scene, dt, false) then
        return
    end

    if diff_feature_enabled(state) and state.diff_origin == nil and not state.diff_unsupported then
        diff_ensure_baseline(state, scene)
    end

    local active_cur = state.current
    local in_transfer = (active_cur and active_cur.phase == "transfer_wait")
        or (state.airborne_recovery and state.airborne_recovery.transfer_complete ~= nil)
    if in_transfer or actions.swimming(scene) or not in_air(scene) then
        state.airborne_elapsed = 0
    else
        state.airborne_elapsed = (state.airborne_elapsed or 0) + dt
    end
    if state.airborne_recovery and step_airborne_recovery(state, ctx, scene) then return end

    -- Drive chunked Kibo scan when requested.
    local scan_options = active_options(state)
    if state.waiting_respawn and not state.grind_round.until_at and scan_options and scan_options.pet_ids and (scene.kibo_scan_generation or 0) > 0
        and not in_transfer and actions.refresh_series then
        actions.refresh_series(scene, state.options, state.clock)
    end
    if scene.kibo_scan then
        local finished = actions.scan_step(scene, scan_options)
        if not finished then
            if state.waiting_respawn and not state.current then
                rounds.show_countdown(state, format_progress)
            end
            return
        end
        if state.hybrid_fallback and not state.hybrid_check_at then
            state.hybrid_check_at = state.clock + rescan_interval
        end
        state.scan_in = rescan_interval
        sync_scanned_specials(state, scene)
    elseif state.options.kill_boss and not in_transfer then
        actions.refresh_bosses(scene, scan_options, state.clock)
    end

    if not state.current then
        if not acquire_target(state, scene, dt, ctx) then
            if state.diff_switch then
                step_diff_switch(state, ctx, scene)
                return
            end
            if state.dual_switch then
                rounds.step_switch(state, ctx, scene, actions, format_progress)
                return
            end
            if state.waiting_respawn and is_stuck_air(state) and actions.recover_ground
                and state.clock >= (state.airborne_recovery_until or 0) then
                local origin = player_xyz(scene)
                if origin then
                    state.airborne_recovery = {origin = origin, search = {}}
                    format_progress(state, "角色悬空，正在寻找脱困落点")
                end
            end
            return
        end
        if state.diff_switch then
            step_diff_switch(state, ctx, scene)
            return
        end
    end

    local cur = state.current
    if not cur then return end
    cur.elapsed = cur.elapsed + dt
    poll_deaths(state, ctx, scene, cur)

    if cur.phase == "travel" then
        step_travel(state, ctx, scene, cur)
        if not state.running then return end
        if state.diff_switch then
            step_diff_switch(state, ctx, scene)
            return
        end
        local active = state.current
        if not active then
            acquire_target(state, scene, 0, ctx)
            if state.diff_switch then step_diff_switch(state, ctx, scene); return end
        elseif active.phase == "process" then
            local gstatus, info = actions.inspect_group(scene, active.id, active_options(state), active.killed_slots, active.skip_slots)
            if gstatus == "ready" then
                local reconciled, outcome = reconcile_last_catch(state, ctx, scene, active, gstatus, info)
                if reconciled and outcome == "waiting_sync" then return end
                if reconciled and outcome == "caught" then format_progress(state, "已成功抓捕特殊奇波！") end
                if step_process(state, ctx, scene, active, info) and state.running then
                    acquire_target(state, scene, 0, ctx)
                end
                if state.diff_switch then step_diff_switch(state, ctx, scene); return end
            end
        end
    elseif cur.phase == "transfer_wait" then
        step_transfer_wait(state, ctx, scene, cur)
    elseif cur.phase == "wait_load" then
        if is_stuck_air(state) and not cur.last_catch then
            if (cur.airborne_retries or 0) < max_airborne_retries then
                cur.airborne_retries = (cur.airborne_retries or 0) + 1
                cur.phase = "travel"
                cur.force_move = true
                cur.search = {}
                release_terrain(state)
                if ctx and ctx.log then
                    ctx.log(("一键刷怪 · 检测到角色持续悬空，重新传送到安全落点 · 点位 %s"):format(tostring(cur.id)))
                end
                format_progress(state, "检测到角色悬空，重新寻找安全落点")
            else
                abandon_current(state, ctx, "落点持续悬空，跳过该波奇波", fail_cooldown, false, scene)
                acquire_target(state, scene, 0, ctx)
                if state.diff_switch then step_diff_switch(state, ctx, scene) end
            end
            return
        end
        local gstatus, info = actions.inspect_group(scene, cur.id, active_options(state), cur.killed_slots, cur.skip_slots)
        if gstatus == "map_changed" then
            M.stop(state, "地图已切换，一键刷怪已停止", scene)
        elseif gstatus == "completed" or gstatus == "excluded" then
            if finish_current(state, scene, ctx, gstatus, info) then
                acquire_target(state, scene, 0, ctx)
                if state.diff_switch then step_diff_switch(state, ctx, scene) end
            end
        elseif retry_arrival(state, ctx, scene, cur, info) then
            return
        elseif gstatus == "ready" then
            state.consecutive_load_stalls = 0
            local reconciled, outcome = reconcile_last_catch(state, ctx, scene, cur, gstatus, info)
            if reconciled and outcome == "waiting_sync" then
                return
            end
            if reconciled and outcome == "caught" then
                format_progress(state, "已成功抓捕特殊奇波！")
            end
            cur.phase = "process"
            if step_process(state, ctx, scene, cur, info) then
                acquire_target(state, scene, 0, ctx)
            end
            if state.diff_switch then step_diff_switch(state, ctx, scene) end
        elseif waiting_for_death(state, cur) then
            return
        elseif load_stalled(state, cur, info) then
            state.consecutive_load_stalls = (state.consecutive_load_stalls or 0) + 1
            if cur.target and cur.target.no_server_data and not (info and info.server_confirmed) then
                local respawn = state.options and state.options.respawn
                if respawn and respawn.on_empty then respawn.on_empty(state.map_id, cur.id) end
                abandon_current(state, ctx, "未确认奇波点位无刷怪，跳过", unconfirmed_empty_cooldown, true, scene)
            else
                abandon_current(state, ctx, "奇波加载停滞，稍后重试", fail_cooldown, false, scene)
            end
            if state.consecutive_load_stalls >= max_consecutive_load_stalls then
                if ctx and ctx.log then
                    ctx.log(string.format("一键刷怪 · 连续 %d 次奇波加载停滞（疑似网络断线或场景异常），已自动停止",
                        state.consecutive_load_stalls))
                end
                M.stop(state, "连续多次奇波加载停滞（疑似网络断线或场景异常），一键刷怪已自动停止", scene)
                return
            end
            acquire_target(state, scene, 0, ctx)
            if state.diff_switch then step_diff_switch(state, ctx, scene) end
        elseif cur.loading_watch.streaming then
            sweep_loading_neighbors(state, scene, cur, info)
            if state.running then
                format_progress(state, "等待奇波数据和模型加载")
            end
        elseif cur.loading_watch.polls >= 12 and state.clock >= (cur.load_started or 0) + wait_load_nearby_delay
            and not (cur.target and cur.target.has_catch) and not cur.catch_slot and not cur.last_catch then
            local special = pick_catch_target(state, scene)
            if special and special.id ~= cur.id then
                local st = special.special_type
                local ok_c = (st and st > 0 and can_catch_now(scene, state, false, st))
                    or can_catch_now(scene, state, false, 1)
                    or can_catch_now(scene, state, false, 2)
                if ok_c then
                    release_terrain(state)
                    start_group(state, scene, special, ctx)
                    return
                end
            end
            if not (cur.target and cur.target.is_boss) and try_nearby_loaded(state, scene, cur.id, false, ctx) then
                if state.diff_switch then step_diff_switch(state, ctx, scene); return end
                local active = state.current
                local ng, ninfo = actions.inspect_group(scene, active.id, active_options(state), active.killed_slots, active.skip_slots)
                if ng == "ready" and step_process(state, ctx, scene, active, ninfo) then
                    acquire_target(state, scene, 0, ctx)
                end
                if state.diff_switch then step_diff_switch(state, ctx, scene) end
            end
        end
    elseif cur.phase == "process" then
        local gstatus, info = actions.inspect_group(scene, cur.id, active_options(state), cur.killed_slots, cur.skip_slots)
        if gstatus == "map_changed" then
            M.stop(state, "地图已切换，一键刷怪已停止", scene)
        else
            local reconciled, outcome = reconcile_last_catch(state, ctx, scene, cur, gstatus, info)
            if reconciled and outcome == "waiting_sync" then
                return
            end
            if reconciled and outcome == "caught" then
                format_progress(state, "已成功抓捕特殊奇波！")
            end
            if gstatus == "completed" or gstatus == "excluded" then
                if finish_current(state, scene, ctx, gstatus, info) then
                    acquire_target(state, scene, 0, ctx)
                    if state.diff_switch then step_diff_switch(state, ctx, scene) end
                end
            elseif gstatus == "loading" then
                cur.phase = "wait_load"
                cur.load_started = state.clock
                cur.load_window = sibling_load_timeout
            elseif gstatus == "ready" then
                if is_stuck_air(state) and not cur.last_catch then
                    if (cur.airborne_retries or 0) < max_airborne_retries then
                        cur.airborne_retries = (cur.airborne_retries or 0) + 1
                        cur.phase = "travel"
                        cur.force_move = true
                        cur.search = {}
                        release_terrain(state)
                        if ctx and ctx.log then
                            ctx.log(("一键刷怪 · 检测到角色持续悬空，重新传送到安全落点 · 点位 %s"):format(tostring(cur.id)))
                        end
                        format_progress(state, "检测到角色悬空，重新寻找安全落点")
                    else
                        abandon_current(state, ctx, "落点持续悬空，跳过该波奇波", fail_cooldown, false, scene)
                        acquire_target(state, scene, 0, ctx)
                        if state.diff_switch then step_diff_switch(state, ctx, scene) end
                    end
                    return
                end
                if step_process(state, ctx, scene, cur, info) then
                    acquire_target(state, scene, 0, ctx)
                end
                if state.diff_switch then step_diff_switch(state, ctx, scene) end
            end
        end
    elseif cur.phase == "catch_req" then
        step_catch_req(state, ctx, scene, cur)
    elseif cur.phase == "catch_wait" then
        step_catch_wait(state, ctx, scene, cur)
    end
    if state.running and state.current == cur and not state.diff_switch
        and (cur.phase == "catch_req" or cur.phase == "catch_wait") then
        defend_catch(state, scene, cur, cur.catch_slot, cur.catch_entity_id)
    end
end

return M
