local actions = require("collect_actions")
local egg_filter = require("egg_filter")
local gather_catalog = require("gather_catalog")
local kibo_actions = require("collect_combat")
local placement = require("collect_placement")
local targets = require("targets")
local world = require("world")
local M = {}
local arrival_retry_enabled = true
local labels = {chest = "宝箱", egg = "奇波蛋", egg_nest = "奇波产蛋点", gather = "野外采集物", wumi = "乌咪", star = "星瞳"}
local target_timeout, explore_timeout, nest_start_wait, nest_wait, arrival_range = 45, 20, 10, 100, 3
local transfer_arrival_range = 6
local nest_trigger_delay = 2
local nest_recovery_loading_wait, nest_recovery_plan_wait = 3, 3
local direct_move_range, far_move_range = placement.direct_move_range, 120
local gather_timeout, gather_ready_timeout = 15, 2
-- 恢复安全加载上限（5s/7s），避免高频跳点时误伤弗利斯城邦等重场景的正常慢加载点
local gather_loading_timeout, gather_transfer_loading_timeout = 5, 7
-- 每帧顶部已做 ready_gather_here 检查，取消出发前强制空等 3 帧
local gather_departure_frames = 0
local gather_terrain_timeout, gather_terrain_ready_grace = 2, 0.15
-- 近距离流水线采集不阻塞确认，适当放宽确认容忍窗口至 1.5s 以减少弱网误重试
local gather_interval, gather_confirmation_timeout, gather_drop_confirmation_timeout = 0.1, 1.5, 3
local gather_pipeline_max_pending, gather_pipeline_safe_radius = 5, 45
local gather_cluster_radius, gather_cluster_max_points = 7.5, 5
local gather_lookahead_min_dist, gather_lookahead_interval, gather_lookahead_ttl = 35, 0.25, 6
-- 采集速度三档配置：
--   green （绿玩模式）：单并发逐点确认 + 较长随机停顿（约 35~48 个/分钟）
--   normal（常规模式）：单并发逐点确认 + 轻度随机停顿（三图全清 ~5,668 点约 50 分钟）
--   turbo （急速模式）：开启 5 并发流水线 + 顺手抢采 + 零步间停顿（三图全清约 24 分钟）
local speed_profiles = {
    green = {
        label = "绿玩模式",
        short = "绿玩",
        pipeline = false,
        side_pickup = false,
        step_min = 0.65, step_max = 1.15,
        interact_min = 0.25, interact_max = 0.50,
        inplace_min = 0.20, inplace_max = 0.45,
        attack_min = 0.65, attack_max = 1.05,
    },
    normal = {
        label = "常规模式",
        short = "常规",
        pipeline = false,
        side_pickup = false,
        step_min = 0.12, step_max = 0.26,
        interact_min = 0.06, interact_max = 0.14,
        inplace_min = 0.05, inplace_max = 0.12,
        attack_min = 0.30, attack_max = 0.45,
    },
    turbo = {
        label = "急速模式",
        short = "急速",
        pipeline = true,
        side_pickup = true,
    },
}
local hostile_cache_ttl, hostile_cache_move_radius = 0.5, 10
local attack_advance_delay = 0.2
-- 落地后按钮短暂未刷新时更快轻移触发（0.5s -> 0.2s），减少体感发呆
local gather_nudge_delay, gather_nudge_duration = 0.2, 0.08
-- AOI 持续静止且无实体/模型满 1.8s（邻近刚跳过兄弟点 0.8s）才熔断，防止顿挫误杀
local gather_aoi_idle_timeout, gather_ghost_sibling_timeout = 1.8, 0.8
local gather_ghost_sibling_radius, gather_ghost_sibling_ttl = 18, 15
local airborne_stuck_delay = 2
local start_interrupt_timeout = 0.25
local settle_nudge_delay = 3
local gather_trace_interval = 0.25
local gather_stalled_limit, gather_resume_distance, gather_nearby_cache_margin = 3, 1, 16
local battle_scan_range, battle_fallback_range = 65, 25
local battle_rescan_interval = 0.25
local battle_max_burst_hits = 12
local battle_no_damage_timeout, battle_phase_lock_timeout, battle_probing_timeout = 2, 12, 6
local battle_phase_lock_retry_interval = 0.2
local special_avoid_radius, special_escape_distance = 35, 45
local battle_escape_settle_timeout, battle_escape_max_candidates = 4, 6
local none = {}
-- The longest configured gathering button reaches 4 m. Elemental resources (8002)
-- are broken from a safe standoff (6-10 m, up to 12 m) to stay outside AoE hazards.
local gather_search_range, elemental_search_range = 5, 13
local egg_target = {kind = "egg"}

local function gather_reach(target)
    return target and target.interact_id == 8002 and elemental_search_range or gather_search_range
end

local function release_attack(state)
    local release = state.release_attack
    state.release_attack = nil
    if release then release() end
end

local function release_nudge(state)
    local nudge = state.gather_nudge
    state.gather_nudge = nil
    if nudge then nudge.release() end
end

local function restore_idle(state)
    local control = state.idle_control
    state.idle_control, state.idle_scene, state.personal_idle_nudged, state.idle_step_in = nil, nil, nil, nil
    if control then control.release() end
end

local function release_terrain(state)
    local terrain = state.gather_terrain
    state.gather_terrain = nil
    if terrain then terrain.release() end
end

local function release_lookahead_terrain(state)
    local la = state.lookahead_terrain
    state.lookahead_terrain = nil
    if la and la.release then pcall(la.release) end
end

local function new_perf()
    return {
        total_sec = 0,
        moves = 0,
        teleports = 0,
        in_place_hits = 0,
        wait_confirm_sec = 0,
        wait_loading_sec = 0,
        wait_button_sec = 0,
        wait_planning_sec = 0,
        battle_sec = 0,
        timeout_count = 0,
        ghost_skips = 0,
        loading_side_hits = 0,
        pipeline_skips = 0,
        cluster_hits = 0,
        lookahead_hits = 0,
        speed_mode = "normal",
    }
end

local function slow_jitter(state, min_s, max_s)
    local seed = ((state.slow_rng or 13579) * 1103515245 + 12345) % 2147483648
    state.slow_rng = seed
    local frac = (seed % 1000) / 1000
    return min_s + (max_s - min_s) * frac
end

local function normalize_speed_mode(raw, legacy_slow)
    local s = tostring(raw or ""):lower()
    if speed_profiles[s] then return s end
    if legacy_slow == true then return "green" end
    return "normal"
end

local function current_speed_profile(state)
    return speed_profiles[state.speed_mode or "normal"] or speed_profiles.normal
end

local function sync_gather_speed_mode(state, ctx)
    if not (state.mode and state.mode.options and state.mode.options.gather) then
        state.speed_mode = "turbo"
        state.throttled_gather = false
        state.slow_pause_until = nil
        return speed_profiles.turbo
    end
    local opts = state.mode.options
    local want
    if opts.gather_speed_locked ~= nil then
        want = normalize_speed_mode(opts.gather_speed_locked, false)
    elseif ctx and type(ctx.setting) == "function" then
        want = normalize_speed_mode(ctx.setting("gather_speed_mode", ""), ctx.setting("slow_gather", false) == true)
    else
        want = normalize_speed_mode(opts.gather_speed_mode, opts.slow_gather == true)
    end
    local prev = state.speed_mode
    local prof = speed_profiles[want] or speed_profiles.normal
    if prev and prev ~= want then
        local now = state.gather_time or 0
        if prof.pipeline then
            state.slow_pause_until = nil
            if state.current then state.current.slow_interact_at = nil end
        else
            -- 从更慢档位切到常规档位时，把残留的停顿上限裁剪到新档位范围内，避免继续久等
            if state.slow_pause_until and prof.step_max and state.slow_pause_until > now + prof.step_max then
                state.slow_pause_until = now + prof.step_max
            end
            if state.current and state.current.slow_interact_at and prof.interact_max
                and state.current.slow_interact_at > now + prof.interact_max then
                state.current.slow_interact_at = now + prof.interact_max
            end
        end
    end
    state.speed_mode = want
    state.throttled_gather = not prof.pipeline
    if state.perf then state.perf.speed_mode = want end
    return prof
end

local function schedule_step_pause(state)
    if not state.throttled_gather then return end
    local prof = current_speed_profile(state)
    if not prof.step_min then return end
    local until_t = (state.gather_time or 0) + slow_jitter(state, prof.step_min, prof.step_max)
    if not state.slow_pause_until or until_t > state.slow_pause_until then
        state.slow_pause_until = until_t
    end
end

local function log_gather_perf(state)
    local perf = state.perf
    if not (perf and state.mode and state.mode.options and state.mode.options.gather
        and state.ctx and state.ctx.log) then return end
    if perf.total_sec < 0.5 and (state.done or 0) == 0 and (state.failed or 0) == 0 then return end
    local prof = speed_profiles[perf.speed_mode or state.speed_mode or "normal"] or speed_profiles.normal
    pcall(state.ctx.log, ("一键采集统计（%s） · 耗时 %.1fs · 完成 %d / 失败 %d · 位移 %d(传送 %d) · 原地连采 %d(顺手 %d) · 流水线放行 %d · 簇站位 %d · 预加载命中 %d · 等确认 %.1fs · 等加载 %.1fs · 等按钮 %.1fs · 搜落点 %.1fs · 战斗 %.1fs · 超时 %d(幽灵秒跳 %d)"):format(
        prof.label,
        perf.total_sec, state.done or 0, state.failed or 0,
        perf.moves, perf.teleports, perf.in_place_hits, perf.loading_side_hits,
        perf.pipeline_skips, perf.cluster_hits, perf.lookahead_hits,
        perf.wait_confirm_sec, perf.wait_loading_sec, perf.wait_button_sec, perf.wait_planning_sec,
        perf.battle_sec, perf.timeout_count, perf.ghost_skips))
end

local function kibo_scene_of(scene)
    return scene and (scene.marker_scene or scene) or nil
end

local function release_battle_escape(state)
    local esc = state.battle_escape
    state.battle_escape = nil
    if esc and esc.terrain and esc.terrain.release then
        pcall(esc.terrain.release)
    end
end

function M.stop(state, message)
    if state.scene and state.mode and state.mode.egg_filter and state.ctx and state.ctx.log and world.egg_scan_diagnostics then
        local ok_diag, diag = pcall(world.egg_scan_diagnostics, state.scene, state.mode.egg_filter)
        if ok_diag and diag then
            pcall(state.ctx.log, "一键收蛋诊断(结束) · " .. tostring(diag))
        end
    end
    if state.scene and world.flush_gather_cooldown then
        pcall(world.flush_gather_cooldown, state.scene)
    end
    state.completed = false
    state.running, state.current, state.scene = false, nil, nil
    state.pending_gathers, state.retry_gathers, state.continuing_gather = nil, nil, nil
    state.gather_moved, state.gather_recheck, state.gather_nearby, state.gather_travel_failures = nil, nil, nil, nil
    state.gather_confirmed, state.exhausted_buttons, state.gather_corrections = nil, nil, nil
    state.gather_trace, state.tracked_points, state.tracked_units = nil, nil, nil
    state.start_interrupt, state.start_interrupt_tried, state.start_interrupt_elapsed = nil, nil, nil
    state.airborne_elapsed, state.airborne_recovery, state.airborne_recovery_tried = nil, nil, nil
    state.battle_clear, state.special_avoid_zones = nil, nil
    state.resume_message = nil
    state.egg_drain_since = nil
    state.message = ("%s · 已收集 %d · 失败 %d"):format(message, state.done, state.failed)
    if state.ctx and state.ctx.log then
        pcall(state.ctx.log, ("自动收集停止 · %s · 已收集 %d · 失败 %d"):format(
            tostring(message), state.done or 0, state.failed or 0))
    end
    log_gather_perf(state)
    state.perf = nil
    state.hostile_cache = nil
    state.lookahead_next_at = nil
    state.last_ghost_skip = nil
    state.slow_pause_until = nil
    release_battle_escape(state)
    release_terrain(state)
    release_lookahead_terrain(state)
    release_attack(state)
    release_nudge(state)
    restore_idle(state)
end

function M.start(state, mode, scene)
    if scene then
        scene.scan, scene.scan_at, scene.gather_points = nil, nil, nil
        scene.unreachable_gathers = {}
    end
    release_lookahead_terrain(state)
    state.completed = false
    state.mode = mode
    state.running, state.done, state.failed, state.attempted = true, 0, 0, {}
    state.current, state.map_id, state.empty_since, state.tick_in = nil, scene and scene.map_id, nil, 0
    state.pending_gathers, state.retry_gathers, state.continuing_gather = {}, {}, nil
    state.gather_moved, state.gather_recheck, state.gather_nearby, state.attack_advance_pending = {}, {}, nil, nil
    state.gather_confirmed, state.exhausted_buttons, state.gather_corrections = {}, {}, {}
    state.gather_time, state.next_confirm = 0, 0
    state.trace_in, state.prioritize_tracked = 0, false
    state.gather_travel_failures, state.gather_idle_since, state.gather_idle_nudged = nil, nil, nil
    state.start_interrupt, state.start_interrupt_tried, state.start_interrupt_elapsed = true, nil, 0
    state.airborne_elapsed, state.airborne_recovery, state.airborne_recovery_tried = 0, nil, nil
    state.battle_clear, state.battle_escape, state.special_avoid_zones = nil, nil, {}
    state.budget_retry = nil
    state.tick_elapsed = 0
    state.reward_in = 0
    state.scene = scene
    state.egg_diag_logged = nil
    state.await_scan = scene and (scene.scan_generation or 0) or 0
    state.resume_message = nil
    state.egg_drain_since = nil
    state.perf = new_perf()
    state.hostile_cache = nil
    state.lookahead_next_at = 0
    state.last_ghost_skip = nil
    local opts = mode and mode.options
    state.speed_mode = (opts and opts.gather)
        and normalize_speed_mode(opts.gather_speed_mode, opts.slow_gather == true) or "turbo"
    local prof = current_speed_profile(state)
    state.throttled_gather = (opts and opts.gather) and (not prof.pipeline) or false
    state.slow_pause_until = nil
    state.slow_rng = (state.slow_rng or 13579) + 97
    if state.perf then state.perf.speed_mode = state.speed_mode end
    local prefix = (opts and opts.gather) and ("自动收集（" .. prof.short .. "）") or "自动收集"
    state.message = prefix .. " · 正在扫描" .. mode.name
end

local function progress(state, text)
    local prefix = "自动收集"
    if state.mode and state.mode.options and state.mode.options.gather then
        prefix = "自动收集（" .. current_speed_profile(state).short .. "）"
    end
    state.message = ("%s · %s · 已收集 %d · 失败 %d"):format(prefix, text, state.done, state.failed)
end

local function pause(state, reason)
    state.resume_message = state.message
    progress(state, "已暂停：" .. reason)
end

local function finish_collection(state, reason)
    local completed = state.done == 0 and state.mode.empty or state.mode.completed
    M.stop(state, reason or (state.failed == 0 and completed or "自动收集结束，仍有失败点位，可再次开始重试"))
    state.completed = true
end

local function player_coords(scene, pos)
    local g = scene.g
    return {x = g.get(pos, "x"), y = g.get(pos, "y"), z = g.get(pos, "z")}
end

local function distance_squared(a, b)
    return (a.x - b.x)^2 + (a.y - b.y)^2 + (a.z - b.z)^2
end

local function record_travel_failure(state, ctx, current, origin, reason, count_stall)
    if state.gather_corrections and state.gather_corrections[current.id] then
        state.gather_corrections[current.id] = true
    end
    if count_stall ~= false then
        local failures = state.gather_travel_failures or {origin = origin, count = 0}
        failures.count = failures.count + 1
        state.gather_travel_failures = failures
    end
    state.current, state.tick_in = nil, 0
    release_terrain(state)
    state.retry_gathers[current.id] = nil
    state.gather_recheck[current.id] = true
    state.failed = state.failed + 1
    ctx.log(("自动收集 · %s · 点位 %s"):format(reason, tostring(current.id)))
    progress(state, reason)
end

local function defer_gather_target(state, current)
    if current.was_recheck then
        state.gather_recheck[current.id] = true
        state.failed = state.failed + 1
    end
    state.attempted[current.id], state.current, state.tick_in = nil, nil, 0
    release_terrain(state)
end

local function gather_travel_stalled(state, scene)
    local failures = state.gather_travel_failures
    if not failures then return false end
    local pos = world.player(scene)
    if pos and distance_squared(player_coords(scene, pos), failures.origin) >= gather_resume_distance^2 then
        state.gather_travel_failures = nil
        return false
    end
    return failures.count >= gather_stalled_limit
end

local function start_nudge(state, scene)
    local release = actions.nudge(scene)
    if not release then return false end
    state.gather_nudge = {release = release, time = gather_nudge_duration}
    progress(state, "轻移角色，恢复采集")
    return true
end

local function nudge_current(state, scene, current)
    if current.sent or current.nudged or current.elapsed < gather_nudge_delay then return false end
    current.nudged = true
    return start_nudge(state, scene)
end

local function confirm_gathers(state, ctx, scene)
    local retry_ready = false
    for id, pending in pairs(state.pending_gathers) do
        if actions.complete(scene, id, pending.target) then
            state.done = state.done + 1
            state.gather_confirmed[id] = true
            if world.note_gather_collected then
                pcall(world.note_gather_collected, scene, id, pending.target and pending.target.spawner_id)
            end
            state.pending_gathers[id] = nil
            state.gather_travel_failures = nil
            schedule_step_pause(state)
        else
            if not pending.drop_extended and world.gather_breaking and world.gather_breaking(scene, id) then
                -- BreakItemComponent has triggered break locally and its dropTime/drop RPC
                -- is in flight; allow extra time for server settlement before timing out.
                pending.drop_extended = true
                pending.deadline = math.max(pending.deadline, state.gather_time + gather_drop_confirmation_timeout)
            end
            if state.gather_time >= pending.deadline then
                state.pending_gathers[id] = nil
                if not pending.attack and world.gather_retryable(scene, id) then
                    -- Retry at the point and wait for the result if the quick interaction did not take.
                    state.retry_gathers[id], state.attempted[id] = pending.target, nil
                    retry_ready = true
                else
                    state.exhausted_buttons[id] = {permanent = true}
                    state.failed = state.failed + 1
                    ctx.log(("自动收集超时 · %s未确认 · 点位 %s"):format(pending.attack and "普攻" or "采集", tostring(id)))
                end
            end
        end
    end
    return retry_ready
end

local function can_act(state, scene)
    if actions.idle(scene) then
        state.continuing_gather = nil
        return true
    end
    return state.continuing_gather
end

local function in_water(scene)
    return actions.swimming and actions.swimming(scene) == true
end

local function in_air(scene)
    return actions.airborne and actions.airborne(scene) == true
end

local function step_airborne_recovery(state, ctx, scene, elapsed)
    local rec = state.airborne_recovery
    if not rec then return false end
    if rec.transfer_complete then
        rec.elapsed = (rec.elapsed or 0) + elapsed
        local finished = rec.transfer_complete() == true
        if not finished and rec.elapsed >= 0.4 then
            local pos = world.player(scene)
            local landing = rec.placement and (rec.placement.position or rec.placement.anchor)
            if pos and landing then
                local point = player_coords(scene, pos)
                local at_landing = distance_squared(point, landing) <= transfer_arrival_range^2
                local moved_away = rec.origin and distance_squared(point, rec.origin) >= gather_resume_distance^2
                local in_progress = world.transfer_in_progress and world.transfer_in_progress(scene)
                if at_landing and in_progress ~= true and (moved_away or rec.elapsed >= 2) then
                    finished = true
                end
            end
        end
        if not finished and rec.elapsed < gather_timeout then
            state.tick_in = 0
            progress(state, "角色悬空，等待脱困传送完成")
            return true
        end
        if not finished then state.airborne_recovery_tried = true end
        state.airborne_recovery = nil
        state.airborne_elapsed = 0
        state.tick_in = 0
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
        state.tick_in = 0
        progress(state, "角色悬空，正在寻找脱困落点")
        return true
    end
    if plan then
        state.airborne_elapsed = 0
        if ctx and ctx.log then ctx.log("自动收集 · 检测到角色持续悬空，已发起官方传送脱困") end
        if transfer_complete_fn then
            rec.transfer_complete, rec.elapsed, rec.search = transfer_complete_fn, 0, nil
            state.tick_in = 0
            progress(state, "角色悬空，等待脱困传送完成")
        else
            state.airborne_recovery = nil
            state.tick_in = 0
        end
        return true
    end
    state.airborne_recovery = nil
    state.airborne_recovery_tried = true
    return false
end

local function closer(distance, id, best_distance, best_id)
    return not best_distance or distance < best_distance or (distance == best_distance and id < best_id)
end

local function is_tracked(state, target)
    return state.gather_trace and state.gather_trace[target.spawner_id] == true
end

local function gather_allowed(state, target)
    if is_tracked(state, target) then return true end
    if not target.category then return true end
    local g = state.mode.options.gather
    if g[target.category] then return true end
    local sel = state.mode.options.gather_selected
    if sel and gather_catalog.matches_selection(sel, target.spawner_id) then return true end
    return false
end

local function gather_prioritized(state, target)
    if state.prioritize_tracked then return is_tracked(state, target) end
    return gather_allowed(state, target)
end

local function gather_attack_allowed(state, target)
    if state.mode.options.gather.gather_attack or is_tracked(state, target) then return true end
    local sel = state.mode.options.gather_selected
    return target and target.category == "gather_attack"
        and sel ~= nil and gather_catalog.matches_selection(sel, target.spawner_id)
end

local function update_gather_priority(state)
    state.prioritize_tracked = false
    if not state.tracked_points then return end
    local current = state.current
    for id in pairs(state.tracked_points) do
        if not state.attempted[id] or state.pending_gathers[id] or (current and current.travel_pending and current.id == id) then
            state.prioritize_tracked = true
            return
        end
    end
end

local function update_gather_trace(state, scene, dt)
    local spawners = state.gather_trace
    state.trace_in = state.trace_in - dt
    if state.trace_in <= 0 then
        local ok, current_spawners = pcall(world.tracked_gather_spawners, scene)
        if ok then spawners = current_spawners end
        state.trace_in = gather_trace_interval
    end
    if not spawners then
        state.gather_trace, state.tracked_points, state.tracked_units = nil, nil, nil
        state.prioritize_tracked = false
        return
    end
    if state.gather_trace ~= spawners or state.tracked_units ~= scene.units then
        state.gather_trace, state.tracked_units, state.tracked_points = spawners, scene.units, {}
        for id, target in pairs(scene.units) do
            if is_tracked(state, target) then state.tracked_points[id] = target end
        end
    end
    update_gather_priority(state)
end

local function gather_selectable(state, id, travelling_id)
    if not ((id == travelling_id or not state.attempted[id] or state.gather_recheck[id])
        and not state.pending_gathers[id]) then return false end
    local exhausted = state.exhausted_buttons[id]
    if not exhausted then return true end
    return not exhausted.permanent and exhausted.retry_after_done ~= nil and state.done > exhausted.retry_after_done
end

local function in_special_avoid_zone(state, target)
    local zones = state.special_avoid_zones
    if not zones or #zones == 0 or not target or type(target.x) ~= "number" or type(target.z) ~= "number" then
        return false
    end
    for i = 1, #zones do
        local z = zones[i]
        local dx, dz = target.x - z.x, target.z - z.z
        if dx * dx + dz * dz <= z.r2 then return true end
    end
    return false
end

local function add_special_avoid_zone(state, member)
    if not member or type(member.x) ~= "number" or type(member.z) ~= "number" then return end
    state.special_avoid_zones = state.special_avoid_zones or {}
    local zones = state.special_avoid_zones
    for i = 1, #zones do
        local dx, dz = zones[i].x - member.x, zones[i].z - member.z
        if dx * dx + dz * dz <= 25 then return end
    end
    zones[#zones + 1] = {x = member.x, y = member.y or 0, z = member.z, r2 = special_avoid_radius^2}
end

local function visible_gather(state, scene, current_id, only_current, include_ready)
    local function selectable(id, sid, _, can_trigger)
        if only_current and id ~= current_id then return false end
        if state.gather_confirmed[id] or state.pending_gathers[id] then return false end
        local unit_target = scene.units and scene.units[id]
        if unit_target and in_special_avoid_zone(state, unit_target) then return false end
        local exhausted = state.exhausted_buttons[id]
        if exhausted and exhausted.permanent then return false end
        return not exhausted or (exhausted.sid ~= nil and exhausted.sid ~= sid)
            or (exhausted.awaiting_trigger and can_trigger and can_trigger())
    end
    local categories = state.mode.options.gather
    if state.gather_trace and not only_current then
        local id, target, sid = actions.visible_gather(scene, categories, function(id, sid, spawner_id, can_trigger)
            return state.gather_trace[spawner_id] and selectable(id, sid, spawner_id, can_trigger)
        end, include_ready, state.gather_trace)
        if id and in_special_avoid_zone(state, target) then id, target, sid = nil, nil, nil end
        if id or state.prioritize_tracked then return id, target, sid end
    end
    local id, target, sid = actions.visible_gather(scene, categories, selectable, include_ready, only_current and state.gather_trace)
    if id and in_special_avoid_zone(state, target) then return nil end
    return id, target, sid
end

local function awaiting_pickup(state)
    for _, pending in pairs(state.pending_gathers) do
        if not pending.attack then return true end
    end
    return false
end

-- AOI 安全流水线判定：只要即将前往的下一个点与所有在途非攻击采集点的距离都在 45m 安全半径内、
-- 不触发官方传送且并发未达上限，就无需原地阻塞等待回包，防止离开 AOI 导致 BreakItemComponent 丢掉落的同时大幅提速。
local function must_wait_pending_pickup(state, next_target, is_transfer)
    local count = 0
    local safe_r2 = gather_pipeline_safe_radius * gather_pipeline_safe_radius
    for _, pending in pairs(state.pending_gathers) do
        if not pending.attack then
            count = count + 1
            if state.throttled_gather or is_transfer or not next_target then return true, count end
            local pt = pending.target
            if not pt or distance_squared(pt, next_target) > safe_r2 then
                return true, count
            end
        end
    end
    return count >= gather_pipeline_max_pending, count
end

local function target_within_pending_aoi(state, candidate)
    local safe_r2 = gather_pipeline_safe_radius * gather_pipeline_safe_radius
    for _, pending in pairs(state.pending_gathers) do
        if not pending.attack then
            local pt = pending.target
            if not pt or distance_squared(pt, candidate) > safe_r2 then
                return false
            end
        end
    end
    return true
end

local function collect_cluster_points(state, scene, main_id, main_target)
    if not main_target or main_target.kind ~= "gather" or main_target.interact_id == 8002 then return nil end
    local units = state.prioritize_tracked and state.tracked_points or (scene and scene.units)
    if not units then return nil end
    local r2 = gather_cluster_radius * gather_cluster_radius
    local list = {}
    for id, t in pairs(units) do
        if id ~= main_id and t.kind == "gather" and t.interact_id ~= 8002
            and not state.attempted[id] and not state.pending_gathers[id]
            and not state.gather_confirmed[id] and not state.exhausted_buttons[id]
            and gather_allowed(state, t) and not in_special_avoid_zone(state, t) then
            local d2 = distance_squared(main_target, t)
            if d2 <= r2 then
                local is_tool = t.interact_id == 67 or t.interact_id == 320
                list[#list + 1] = {
                    x = t.x, y = t.y, z = t.z, d2 = d2,
                    reach = is_tool and 3.85 or 3.55,
                    elemental = false,
                }
            end
        end
    end
    if #list == 0 then return nil end
    if #list > gather_cluster_max_points then
        table.sort(list, function(a, b) return a.d2 < b.d2 end)
        while #list > gather_cluster_max_points do list[#list] = nil end
    end
    return list
end

local function nearby_hostiles_for(state, scene, target)
    if not target or type(target.x) ~= "number" or type(target.z) ~= "number" then return nil end
    if not (kibo_actions and kibo_actions.find_nearby_hostile_positions) then return nil end
    local now = state.gather_time or 0
    local cache = state.hostile_cache
    if cache and (now - cache.at) < hostile_cache_ttl then
        local dx, dz = target.x - cache.x, target.z - cache.z
        if dx * dx + dz * dz <= hostile_cache_move_radius^2 then
            return cache.list
        end
    end
    local ok, list = pcall(kibo_actions.find_nearby_hostile_positions, kibo_scene_of(scene), target.x, target.z, 24, 8)
    local res = ok and list or nil
    state.hostile_cache = {x = target.x, z = target.z, at = now, list = res}
    return res
end

local function skip_unavailable_gather(state, scene, current, reason)
    if state.gather_corrections and state.gather_corrections[current.id] then
        state.gather_corrections[current.id] = true
    end
    state.current, state.tick_in = nil, 0
    release_terrain(state)
    if state.retry_gathers[current.id] then
        state.retry_gathers[current.id] = nil
        if actions.complete(scene, current.id, current.target) then
            state.done = state.done + 1
            state.gather_confirmed[current.id] = true
            if world.note_gather_collected then
                pcall(world.note_gather_collected, scene, current.id, current.target and current.target.spawner_id)
            end
        else
            state.failed = state.failed + 1
        end
    end
    progress(state, reason or "跳过当前不可采集的点位")
end

local function expire_gather_button(state, ctx, current, triggerable)
    state.current, state.tick_in = nil, 0
    state.retry_gathers[current.id] = nil
    if current.shown_sid then
        state.exhausted_buttons[current.id] = {sid = current.shown_sid, awaiting_trigger = triggerable == false}
    elseif current.in_place then
        state.exhausted_buttons[current.id] = (state.gather_moved[current.id] or triggerable ~= false)
            and {permanent = true} or {awaiting_trigger = true}
    end
    state.gather_recheck[current.id] = true
    -- If an opportunistic nearby button never became triggerable before we moved
    -- to that point, allow the route to move directly to its landing spot once.
    if current.in_place and not state.gather_moved[current.id] and triggerable == false then
        state.attempted[current.id] = nil
    end
    state.failed = state.failed + 1
    if state.perf then state.perf.timeout_count = state.perf.timeout_count + 1 end
    ctx.log(("自动收集超时 · 采集按钮未能触发 · 点位 %s"):format(tostring(current.id)))
    progress(state, "采集按钮暂不可用，继续下一个")
end

local function ready_gather_here(state, scene, travelling_id, include_ready)
    local id, target, sid = visible_gather(state, scene, travelling_id, false, include_ready)
    if id then return {id = id, target = target, shown_sid = sid, elapsed = 0, retry_in = 0, in_place = true} end
    local pos = world.player(scene)
    if not pos then return end
    local point = player_coords(scene, pos)
    for retry_id, retry_target in pairs(state.retry_gathers) do
        if gather_selectable(state, retry_id, travelling_id)
            and gather_prioritized(state, retry_target)
            and not in_special_avoid_zone(state, retry_target)
            and distance_squared(point, retry_target) <= gather_reach(retry_target)^2
            and world.gather_available(scene, retry_id) then
            return {id = retry_id, target = retry_target, elapsed = 0, retry_in = 0, in_place = true, local_retry = true}
        end
    end
    local nearby = state.gather_nearby
    if not nearby or nearby.units ~= scene.units or distance_squared(point, nearby.center) >= gather_nearby_cache_margin^2 then
        nearby = {center = point, units = scene.units, ids = {}}
        for id, target in pairs(scene.units) do
            local reach = gather_reach(target)
            if target.kind == "gather" and distance_squared(point, target) <= (reach + gather_nearby_cache_margin)^2 then
                nearby.ids[#nearby.ids + 1] = id
            end
        end
        state.gather_nearby = nearby
    end
    local id, best_distance
    local snapshot = {}
    for _, candidate in ipairs(nearby.ids) do
        local target = scene.units[candidate]
        if target and gather_prioritized(state, target)
            and not in_special_avoid_zone(state, target)
            and gather_selectable(state, candidate, travelling_id) then
            local distance = distance_squared(point, target)
            if distance <= gather_reach(target)^2 and closer(distance, candidate, best_distance, id)
                and actions.gather_here(scene, candidate, target, pos, gather_attack_allowed(state, target), true, snapshot)
                and world.gather_available(scene, candidate) then
                id, best_distance = candidate, distance
            end
        end
    end
    if id then return {id = id, target = scene.units[id], elapsed = 0, retry_in = 0, in_place = true} end
end

local function begin_gather_arrival(state, current, move_plan, origin, transfer_complete, far_move, is_transfer)
    -- Record the dispatch before calling the game so a frame-budget retry cannot replay it.
    state.gather_moved[current.id] = true
    if state.gather_corrections and state.gather_corrections[current.id] then
        state.gather_corrections[current.id] = true
    end
    if state.perf then
        state.perf.moves = state.perf.moves + 1
        if is_transfer or transfer_complete then
            state.perf.teleports = state.perf.teleports + 1
        end
        if move_plan and (move_plan.covered_extra or 0) > 0 then
            state.perf.cluster_hits = state.perf.cluster_hits + 1
        end
    end
    if is_transfer or transfer_complete then
        state.airborne_elapsed = 0
        state.airborne_recovery_tried = nil
    end
    local exhausted = state.exhausted_buttons[current.id]
    if exhausted and not exhausted.permanent then state.exhausted_buttons[current.id] = nil end
    current.placement, current.travel_origin = move_plan, origin
    current.landed, current.nudged, current.travel_pending, current.landing_search = nil, nil, nil, nil
    current.was_loading, current.gather_loading_deadline, current.shown_deadline = nil, nil, nil
    current.elapsed, current.arrived_after, state.tick_in = 0, 0, 0
    if transfer_complete then
        current.transfer_complete = transfer_complete
        current.transfer_started = state.gather_time
        current.transfer_deadline = state.gather_time + gather_timeout
    else
        local load_timeout = far_move and gather_transfer_loading_timeout or gather_loading_timeout
        current.loading_timeout = load_timeout
        current.gather_ready_deadline = state.gather_time + gather_ready_timeout
        current.gather_loading_deadline = state.gather_time + load_timeout
    end
end

local function gather_active_deadline(current)
    if current.landed and current.was_loading and current.gather_loading_deadline then
        return current.gather_loading_deadline
    end
    return current.gather_ready_deadline
end

local function has_nearby_tracked_target(state, scene, pos)
    if not state.prioritize_tracked or not pos then return false end
    local point = player_coords(scene, pos)
    for id, target in pairs(state.tracked_points) do
        if not state.attempted[id] and not state.gather_moved[id]
            and distance_squared(point, target) <= direct_move_range^2 and world.gather_available(scene, id) then
            return true
        end
    end
    return false
end

local function correction_range(target)
    return gather_reach(target) + transfer_arrival_range
end

local function retry_gather_arrival(state, ctx, scene, current, airborne_now)
    local id, target = current.id, current.target
    -- 绝不重放已发包的交互、未确认的传送、加载中的模型、未离原点的移动或非近距离重规划
    if not arrival_retry_enabled or target.kind ~= "gather" or not target.category
        or target.category == "gather_shrubs" or current.sent or current.was_loading
        or current.transfer_complete or state.gather_nudge or state.pending_gathers[id]
        or state.retry_gathers[id] or not state.gather_moved[id] or (state.gather_corrections and state.gather_corrections[id])
        or airborne_now or not current.travel_origin or not current.placement or not current.placement.position then
        return false
    end
    local pos = world.player(scene)
    if not pos then return false end
    local actual, previous = player_coords(scene, pos), current.placement.position
    local anchor = current.placement.anchor or target
    local reach = gather_reach(target)
    if distance_squared(actual, current.travel_origin) < gather_resume_distance^2
        or distance_squared(actual, anchor) > correction_range(target)^2
        or in_water(scene) or (world.transfer_in_progress and world.transfer_in_progress(scene) == true) then
        return false
    end
    local offset = math.sqrt(distance_squared(actual, previous))
    state.gather_corrections = state.gather_corrections or {}
    if distance_squared(actual, anchor) <= reach^2
        and actions.gather_here(scene, id, target, pos, gather_attack_allowed(state, target)) then
        state.gather_corrections[id] = true
        current.landed = true
        current.gather_ready_deadline = state.gather_time + gather_ready_timeout
        current.gather_loading_deadline = current.gather_ready_deadline
        state.tick_in = 0
        ctx.log(("自动收集 · 位移后实际位置可交互，原地复验一次 · 点位 %s · 落点偏差 %.2f 米"):format(tostring(id), offset))
        return true
    end
    state.gather_corrections[id] = previous
    current.placement, current.travel_origin, current.landing_search = nil, nil, nil
    current.gather_ready_deadline, current.gather_loading_deadline, current.shown_deadline = nil, nil, nil
    current.landed, current.nudged, current.near_since, current.waiting = nil, nil, nil, nil
    current.force_transfer, current.avoid_position = nil, nil
    current.travel_pending, current.in_place = true, false
    current.elapsed, current.arrived_after, current.retry_in, state.tick_in = 0, 0, 0, 0
    release_terrain(state)
    ctx.log(("自动收集 · 位移后未能采集，重新规划一次 · 点位 %s · 落点偏差 %.2f 米"):format(tostring(id), offset))
    progress(state, "复验实际位置，重新寻找安全落点")
    return true
end

local function gather_search(state, scene, current, nearby)
    local search = {
        nearby = nearby,
        clear_frames = 0,
        fast_commit = true,
        cluster_points = collect_cluster_points(state, scene, current.id, current.target),
        avoid_hostiles = nearby_hostiles_for(state, scene, current.target),
    }
    local correction = state.gather_corrections and state.gather_corrections[current.id]
    if type(correction) == "table" then
        search.avoid_position, search.avoid_radius = correction, 0.5
    end
    search.before_move = function()
        if not world.gather_available(scene, current.id) then return "unavailable" end
        if must_wait_pending_pickup(state, current.target, not nearby) then return "pending_pickup" end
        if not in_water(scene) and not current.force_transfer then
            current.departure_pickup = ready_gather_here(state, scene, current.id, true)
            if current.departure_pickup then return "visible_pickup" end
            if not nearby and has_nearby_tracked_target(state, scene, world.player(scene)) then return "nearby_tracked" end
        end
        if nearby and search.clear_frames < gather_departure_frames then
            search.clear_frames = search.clear_frames + 1
            return "checking_pickups"
        end
    end
    return search
end

local function next_target(state, scene, swimming, exclude_id)
    local pos = world.player(scene)
    if not pos then return end
    local g = scene.g
    local x, y, z = g.get(pos, "x"), g.get(pos, "y"), g.get(pos, "z")
    local nearest_id, nearest_distance, nearest_rank, nearby_id, nearby_distance
    local units = state.prioritize_tracked and state.tracked_points or scene.units
    local has_pending_pickup = state.mode.options.gather and awaiting_pickup(state)
    local hot_r2 = gather_pipeline_safe_radius * gather_pipeline_safe_radius
    local warm_r2 = far_move_range * far_move_range
    local snapshot
    for id, target in pairs(units) do
        if id ~= exclude_id and state.mode.options[target.kind] and not state.attempted[id]
            and (not state.mode.chest_type or target.chest_type == state.mode.chest_type)
            and (not state.mode.egg_filter or egg_filter.matches(state.mode.egg_filter, target, id))
            and (target.kind ~= "gather" or (gather_allowed(state, target) and not in_special_avoid_zone(state, target))) then
            local distance = (target.x - x)^2 + (target.y - y)^2 + (target.z - z)^2
            -- 路由分层（数值越小优先级越高）：
            -- 非采集：确认目标(0) < 待核实蛋窝(1)
            -- 采集：在途 AOI 内可免等待连采点(0) < 45m 热区(1) < 120m 温区(2) < 远区(3) < 历史异常复核点(4)
            local rank
            if target.kind == "gather" then
                if state.gather_recheck[id] then
                    rank = 4
                elseif has_pending_pickup and target_within_pending_aoi(state, target) then
                    rank = 0
                elseif distance <= hot_r2 then
                    rank = 1
                elseif distance <= warm_r2 then
                    rank = 2
                else
                    rank = 3
                end
            else
                rank = target.nest_pending == true and 1 or 0
            end
            if not nearest_id or rank < nearest_rank
                or (rank == nearest_rank and closer(distance, id, nearest_distance, nearest_id)) then
                nearest_id, nearest_distance, nearest_rank = id, distance, rank
            end
            if not exclude_id and target.kind == "gather" and not swimming and not state.exhausted_buttons[id]
                and distance <= gather_reach(target)^2
                and closer(distance, id, nearby_distance, nearby_id) then
                snapshot = snapshot or {}
                if actions.gather_here(scene, id, target, pos, gather_attack_allowed(state, target), nil, snapshot) then
                    nearby_id, nearby_distance = id, distance
                end
            end
        end
    end
    local id = nearby_id or nearest_id
    if id then
        return {id = id, target = scene.units[id], elapsed = 0, retry_in = 0, in_place = nearby_id ~= nil},
            nearby_distance or nearest_distance
    end
end

-- 地形预加载提前一跳（Lookahead）：在当前采 A / 等确认的同时，为下一跳 B(35~500m) 提前挂上碰撞体探针
local function update_lookahead_terrain(state, scene, dt)
    if not (state.mode and state.mode.options and state.mode.options.gather and actions.preload_terrain) then return end
    local la = state.lookahead_terrain
    if la then
        la.elapsed = (la.elapsed or 0) + (dt or 0)
        local alive_target = scene.units and scene.units[la.id]
        if la.elapsed >= gather_lookahead_ttl or not alive_target
            or state.attempted[la.id] or state.gather_confirmed[la.id]
            or (state.current and state.current.id == la.id and not state.current.travel_pending) then
            release_lookahead_terrain(state)
            la = nil
        end
    end
    if la then return end
    if world.frame_expired and world.frame_expired(scene) then return end
    local now = state.gather_time or 0
    if now < (state.lookahead_next_at or 0) then return end
    state.lookahead_next_at = now + gather_lookahead_interval
    local cur_id = state.current and state.current.id or nil
    local upcoming, d2 = next_target(state, scene, true, cur_id)
    if not upcoming or not upcoming.target or upcoming.target.kind ~= "gather" then return end
    if not d2 or d2 < gather_lookahead_min_dist^2 or d2 > direct_move_range^2 then return end
    local ok, release, ready = pcall(actions.preload_terrain, scene, upcoming.target)
    if ok and release then
        state.lookahead_terrain = {
            id = upcoming.id,
            release = release,
            ready = ready,
            elapsed = 0,
            deadline = now + gather_terrain_timeout,
        }
    end
end

local function skip_nest(state, ctx, scene, current, reason)
    state.current, state.tick_in, state.await_scan = nil, 0, scene.scan_generation or 0
    state.failed = state.failed + 1
    ctx.log(("自动收集 · %s · 点位 %s · 事件 %s"):format(reason, tostring(current.id), tostring(current.target.event_id)))
    progress(state, reason .. "，继续下一个")
    return true
end

local function interact_egg(scene, current, nest_egg)
    -- The host can interrupt a click after the client accepted it. Arm the
    -- normal confirmation wait at dispatch, never while looking for a button.
    local target = current.target
    local sent, egg_id, deadline = current.sent, current.egg_id, current.deadline
    local function wait_for_reward()
        current.retry_in = 5
        if target.event_id and not current.sent then
            current.sent, current.egg_id = true, nest_egg
            if target.kind == "egg_nest" then
                current.deadline = math.max(deadline or 0, current.elapsed + 10)
            end
        end
    end
    local result = actions.interact(scene, current.id, target, false, false, nil, wait_for_reward)
    if result ~= "sent" then
        current.sent, current.egg_id, current.deadline = sent, egg_id, deadline
    elseif target.event_id and not current.sent then
        wait_for_reward()
    end
    return result
end

local function withdraw_nest(state, ctx, scene, current, reason)
    if world.hide_waiting_nest then world.hide_waiting_nest(scene, current.id) end
    -- A real egg may appear under this same ID on the next scan.
    state.attempted[current.id], state.current, state.tick_in = nil, nil, 0
    release_terrain(state)
    ctx.log(("自动收集 · 跳过蛋窝 · 点位 %s · 事件 %s · %s"):format(
        tostring(current.id), tostring(current.target.event_id), reason or "当前不满足产蛋条件"))
    progress(state, "蛋窝状态已变化，继续下一个")
end

local function recover_nest(state, ctx, scene, current, egg_available)
    local recovery = current.nest_recovery
    if not recovery then
        if current.nest_phase == 3 or egg_available or not current.deadline then
            current.nest_filter_since, current.nest_filter_count = nil, nil
            return false
        end
        if current.elapsed < (current.nest_recovery_check or 0) or scene.scan_error then return false end
        current.nest_recovery_check = current.elapsed + 0.25
        local count, matched_id = world.nest_filter_state(scene, current.target)
        if not count or count >= 2 then
            current.nest_filter_since, current.nest_filter_count = nil, nil
            return false
        end
        -- The proximity trigger can enter filtering between full map scans.
        if not current.event_started then
            current.event_started, current.deadline = true, current.elapsed + nest_wait
        end
        current.nest_phase = 2
        if current.nest_filter_count ~= count then
            current.nest_filter_since, current.nest_filter_count = current.elapsed, count
        end
        local waited = current.elapsed - current.nest_filter_since
        local candidate
        if not current.nest_recovery_tried and can_act(state, scene) and not in_water(scene) and not in_air(scene) then
            candidate = world.nest_recovery_target(scene, current.target, nil, count, matched_id)
        end
        if not candidate then
            if waited < nest_recovery_loading_wait then return false end
            return skip_nest(state, ctx, scene, current, count == 0 and "空蛋窝（奇波筛选 0/2）"
                or "产蛋奇波未到齐（奇波筛选 1/2）")
        end
        recovery = {stage = "approach", target = candidate, search = {}, need_second = count == 0,
            plan_until = current.elapsed + nest_recovery_plan_wait}
        current.nest_recovery = recovery
    end
    if recovery.stage == "loading" then
        local expired = current.elapsed >= recovery.loading_until
        local loaded = world.nest_member_loaded(scene, recovery.target.missing)
        if not loaded and not egg_available and (expired or current.elapsed >= recovery.next_check) then
            recovery.next_check = current.elapsed + 0.25
            egg_available = world.nest_has_egg(scene, current.target)
        end
        if not loaded and not egg_available then
            if expired then
                if world.note_nest_timeout then
                    world.note_nest_timeout(scene, current.id, current.target, recovery.target.missing)
                end
                return skip_nest(state, ctx, scene, current, "靠近后 3 秒未加载对应奇波")
            end
            state.tick_in = 0.1
            progress(state, "已靠近缺失奇波，等待实体加载")
            return true
        end
        -- Re-read the roster after streaming. The filter may still report 0/2,
        -- so exclude the first group/slot even before its ID reaches the filter.
        local second_target
        if recovery.need_second and not egg_available then
            second_target = world.nest_recovery_target(scene, current.target, recovery.target.missing)
        end
        recovery.need_second = false
        if second_target then recovery.target = second_target end
        recovery.stage, recovery.search = second_target and "approach" or "returning", {}
        recovery.plan_until = current.elapsed + nest_recovery_plan_wait
    elseif recovery.stage == "approach" and egg_available then
        if not current.nest_recovery_tried then
            current.nest_recovery = nil
            return false
        end
        recovery.stage, recovery.search = "returning", {}
        recovery.plan_until = current.elapsed + nest_recovery_plan_wait
    end
    local returning = recovery.stage == "returning"
    if scene.scan_error or not can_act(state, scene) or in_water(scene) or in_air(scene) then
        if current.elapsed >= recovery.plan_until then
            return skip_nest(state, ctx, scene, current, "产蛋点位移条件未就绪")
        end
        recovery.search = {}
        progress(state, "等待角色恢复后继续产蛋点位")
        return true
    end
    local plan, reason
    if current.elapsed >= recovery.plan_until then
        reason = "planning_timeout"
    else
        recovery.search.on_move = function(placement)
            -- Record the move before dispatch, including on a frame-budget retry.
            if returning then
                current.placement, current.arrived_after, current.retry_in = placement, current.elapsed + 0.5, 0
                current.waiting, current.near_since, current.nest_recovery = false, nil, nil
                current.nest_filter_since, current.nest_filter_count = nil, nil
            else
                current.nest_recovery_tried, recovery.stage = true, "loading"
                recovery.next_check = current.elapsed + 0.25
                recovery.loading_until = current.elapsed + nest_recovery_loading_wait
                current.waiting, current.near_since = false, nil
            end
        end
        if returning then
            plan, reason = actions.return_to_nest(scene, current.target, recovery.search)
        else
            plan, reason = actions.approach_nest(scene, current.target, recovery.target, recovery.search)
        end
    end
    if reason == "planning_landing" then
        state.tick_in = 0
        progress(state, returning and "正在检查返回蛋窝的落点" or "正在检查靠近奇波的落点")
        return true
    end
    if plan then
        if current.nest_recovery == recovery and recovery.stage == (returning and "returning" or "approach") then
            recovery.search.on_move(plan)
        end
        if returning then
            ctx.log(("自动收集 · 返回蛋窝 · 点位 %s"):format(tostring(current.id)))
        else
            ctx.log(("自动收集 · 靠近缺失奇波 · 点位 %s · 奇波组 %s · 成员 %s"):format(
                tostring(current.id), tostring(recovery.target.missing.group_id), tostring(recovery.target.missing.slot)))
        end
        state.tick_in = 0
        progress(state, returning and "已返回蛋窝，等待产蛋或拾取" or "已靠近缺失奇波，等待实体加载")
        return true
    end
    if not returning and current.nest_recovery_tried and
        (reason == "conditions_changed" or reason == "second_unsafe" or reason == "planning_timeout") then
        -- Already away from the nest. Plan a separate, grounded return even
        -- when the second approach becomes unnecessary or has no safe landing.
        if reason ~= "conditions_changed" then
            ctx.log(("自动收集 · 第二只奇波无法安全靠近，尝试返回蛋窝 · 点位 %s · %s"):format(
                tostring(current.id), tostring(reason)))
        end
        recovery.stage, recovery.search = "returning", {}
        recovery.plan_until, state.tick_in = current.elapsed + nest_recovery_plan_wait, 0
        return true
    end
    current.nest_recovery = nil
    if reason == "conditions_changed" then return false end
    local detail = returning and "无法安全返回蛋窝" or "无法安全靠近缺失奇波"
    return skip_nest(state, ctx, scene, current, detail .. " · " .. tostring(reason))
end

local function format_special_label(specials)
    local names = {}
    local limit = math.min(#specials, 3)
    for i = 1, limit do
        local sp = specials[i]
        local tag = sp.is_mythical and "神兽"
            or (sp.special_type and sp.special_type > 0 and targets.kibo_special_label(sp.special_type))
            or "特殊"
        names[#names + 1] = ("【%s】(%s)"):format(sp.name or "奇波", tag)
    end
    return table.concat(names, "、")
end

local function far_from_threats(point, threats, min_dist_sq)
    if not threats then return true end
    for i = 1, #threats do
        local t = threats[i]
        if type(t.x) == "number" and type(t.z) == "number" then
            local dx, dz = point.x - t.x, point.z - t.z
            if dx * dx + dz * dz < min_dist_sq then return false end
        end
    end
    return true
end

local function pick_escape_gather_target(state, scene, threats, excluded_ids)
    local pos = world.player(scene)
    if not pos then return nil end
    local g = scene.g
    local px, py, pz = g.get(pos, "x"), g.get(pos, "y"), g.get(pos, "z")
    local min_sep_sq = special_escape_distance^2
    local function search_pool(pool)
        local best_id, best_target, best_d2
        for id, target in pairs(pool) do
            if target.kind == "gather" and not state.attempted[id]
                and not (excluded_ids and excluded_ids[id])
                and gather_allowed(state, target)
                and not in_special_avoid_zone(state, target)
                and far_from_threats(target, threats, min_sep_sq)
                and world.gather_available(scene, id) then
                local d2 = (target.x - px)^2 + (target.y - py)^2 + (target.z - pz)^2
                if closer(d2, id, best_d2, best_id) then
                    best_id, best_target, best_d2 = id, target, d2
                end
            end
        end
        if best_id then return {id = best_id, target = best_target, d2 = best_d2} end
    end
    if state.prioritize_tracked and state.tracked_points then
        local tracked = search_pool(state.tracked_points)
        if tracked then return tracked end
    end
    if scene.units then return search_pool(scene.units) end
end

local function start_special_escape(state, ctx, scene, threats, reason_prefix, label)
    local current = state.current
    local skipped_id = current and current.id or nil
    if current then
        state.attempted[current.id] = true
        state.exhausted_buttons[current.id] = {permanent = true}
        state.retry_gathers[current.id] = nil
        state.gather_recheck[current.id] = nil
        state.current = nil
    end
    release_terrain(state)
    release_attack(state)
    release_nudge(state)
    for i = 1, #(threats or {}) do
        add_special_avoid_zone(state, threats[i])
    end
    state.battle_clear = nil
    if ctx and ctx.log then
        if skipped_id then
            ctx.log(("自动收集 · %s%s拉进战，跳过点位 %s"):format(reason_prefix, label, tostring(skipped_id)))
        else
            ctx.log(("自动收集 · %s%s拉进战，避让脱战"):format(reason_prefix, label))
        end
    end
    release_battle_escape(state)
    state.battle_escape = {
        stage = "planning",
        threats = threats,
        label = label or "",
        reason_prefix = reason_prefix or "特殊奇波",
        tried = {},
        attempts = 0,
        search = {},
        elapsed = 0
    }
end

local function step_battle_escape(state, ctx, scene, dt)
    local esc = state.battle_escape
    if not esc then return false end
    esc.elapsed = (esc.elapsed or 0) + dt

    if esc.stage == "transfer_wait" then
        esc.transfer_elapsed = (esc.transfer_elapsed or 0) + dt
        local finished = esc.transfer_complete and esc.transfer_complete() == true
        if not finished and esc.transfer_elapsed >= 0.4 then
            local pos = world.player(scene)
            if pos and esc.landing then
                local point = player_coords(scene, pos)
                local at_landing = distance_squared(point, esc.landing) <= transfer_arrival_range^2
                local moved_away = esc.origin and distance_squared(point, esc.origin) >= gather_resume_distance^2
                local in_progress = world.transfer_in_progress and world.transfer_in_progress(scene)
                if at_landing and in_progress ~= true and (moved_away or esc.transfer_elapsed >= 2) then
                    finished = true
                end
            end
        end
        if not finished and esc.transfer_elapsed < gather_timeout then
            state.tick_in = 0
            progress(state, "避让特殊奇波，等待脱战传送完成")
            return true
        end
        local finished_cb = esc.transfer_complete
        esc.transfer_complete = nil
        if state.current and finished_cb and state.current.transfer_complete == finished_cb then
            state.current.transfer_complete, state.current.transfer_started, state.current.transfer_deadline = nil, nil, nil
            state.current.was_loading = nil
            state.current.loading_timeout = gather_transfer_loading_timeout
            state.current.gather_ready_deadline = state.gather_time + gather_ready_timeout
            state.current.gather_loading_deadline = state.gather_time + gather_transfer_loading_timeout
        end
        if not scene.in_battle then
            release_battle_escape(state)
            state.tick_in = 0
            return false
        end
        esc.stage, esc.settle_elapsed = "settling", 0
        progress(state, "已避开特殊奇波，等待脱战")
        return true
    end

    if not scene.in_battle then
        release_battle_escape(state)
        state.tick_in = 0
        return false
    end

    if esc.stage == "settling" then
        esc.settle_elapsed = (esc.settle_elapsed or 0) + dt
        if esc.settle_elapsed >= battle_escape_settle_timeout then
            release_battle_escape(state)
            return true
        end
        progress(state, ("已跳过%s附近点位，等待脱战"):format(esc.label ~= "" and esc.label or esc.reason_prefix))
        return true
    end

    if esc.terrain then
        esc.terrain.elapsed = (esc.terrain.elapsed or 0) + dt
        if esc.terrain.ready and not esc.terrain.ready() and esc.terrain.elapsed < esc.terrain.deadline then
            state.tick_in = 0
            progress(state, "避让特殊奇波，正在预加载脱战地形")
            return true
        end
        if esc.terrain.release then pcall(esc.terrain.release) end
        esc.terrain = nil
    end

    local pos = world.player(scene)
    if not pos then
        progress(state, "避让特殊奇波，等待角色位置")
        return true
    end
    local origin = player_coords(scene, pos)

    if not esc.candidate and esc.attempts < battle_escape_max_candidates then
        esc.candidate = pick_escape_gather_target(state, scene, esc.threats, esc.tried)
        esc.search = {}
        esc.terrain_tried = nil
    end

    if esc.candidate then
        local cand = esc.candidate
        local d2 = distance_squared(origin, cand.target)
        local swimming, airborne = in_water(scene), in_air(scene)
        local nearby = not placement.should_teleport(d2, swimming, airborne)
        local far_move = nearby and d2 > far_move_range^2
        local search = esc.search or {}
        esc.search = search
        local moved, transfer_complete_fn = false, nil
        search.on_move = function(plan, transfer_complete)
            moved = true
            transfer_complete_fn = transfer_complete
            esc.origin = origin
            esc.landing = plan and (plan.position or plan.anchor) or cand.target
            if state.gather_recheck[cand.id] then
                state.gather_recheck[cand.id] = nil
                state.failed = math.max(0, state.failed - 1)
            end
            state.attempted[cand.id] = true
            local next_cur = {id = cand.id, target = cand.target, elapsed = 0, retry_in = 0,
                              in_place = false, phase = "arriving"}
            state.current = next_cur
            begin_gather_arrival(state, next_cur, plan, origin, transfer_complete, far_move, not nearby)
        end
        local move_plan, reason
        if nearby then
            move_plan, reason = actions.move(scene, cand.target, cand.id, search)
        else
            move_plan, reason = actions.teleport(scene, cand.target, cand.id, search)
        end
        if reason == "planning_landing" then
            state.tick_in = 0
            progress(state, "避让特殊奇波，正在寻找下一个安全采集点")
            return true
        end
        if move_plan then
            if not moved then search.on_move(move_plan) end
            esc.candidate, esc.search, esc.terrain_tried = nil, {}, nil
            if transfer_complete_fn then
                esc.stage, esc.transfer_complete, esc.transfer_elapsed = "transfer_wait", transfer_complete_fn, 0
                progress(state, "避让特殊奇波，等待脱战传送完成")
            else
                esc.stage, esc.settle_elapsed = "settling", 0
                progress(state, "已避开特殊奇波，等待脱战")
            end
            return true
        end
        if reason == "unsafe_landing" and not esc.terrain_tried and actions.preload_terrain then
            local release, ready = actions.preload_terrain(scene, cand.target)
            if release then
                esc.terrain = {release = release, ready = ready, elapsed = 0, deadline = gather_terrain_timeout}
                esc.terrain_tried = true
                esc.search = {}
                state.tick_in = 0
                progress(state, "避让特殊奇波，正在预加载脱战地形")
                return true
            end
        end
        esc.tried[cand.id] = true
        esc.candidate, esc.search, esc.terrain_tried = nil, {}, nil
        esc.attempts = esc.attempts + 1
        state.tick_in = 0
        progress(state, "避让特殊奇波，正在寻找下一个安全采集点")
        return true
    end

    if not esc.fallback_failed and actions.escape_battle then
        local threat = esc.threats and esc.threats[1] or origin
        esc.fallback_search = esc.fallback_search or {use_teleport = in_water(scene) or in_air(scene)}
        local transfer_complete_fn
        esc.fallback_search.on_move = function(plan, transfer_complete)
            esc.origin = origin
            esc.landing = plan and (plan.position or plan.anchor) or nil
            transfer_complete_fn = transfer_complete
        end
        local plan, reason = actions.escape_battle(scene, origin, threat, esc.fallback_search)
        if reason == "planning_landing" then
            state.tick_in = 0
            progress(state, "避让特殊奇波，正在寻找安全脱战位置")
            return true
        end
        if plan then
            esc.fallback_search = nil
            if transfer_complete_fn then
                esc.stage, esc.transfer_complete, esc.transfer_elapsed = "transfer_wait", transfer_complete_fn, 0
                progress(state, "避让特殊奇波，等待脱战传送完成")
            else
                esc.stage, esc.settle_elapsed = "settling", 0
                progress(state, "已避开特殊奇波，等待脱战")
            end
            return true
        end
        if not esc.fallback_search.use_teleport then
            esc.fallback_search = {use_teleport = true}
            state.tick_in = 0
            return true
        end
        esc.fallback_failed = true
    end

    progress(state, ("特殊奇波%s战斗中，已跳过点位，等待脱战"):format(esc.label))
    return true
end

local function step_battle_clear(state, ctx, scene, dt)
    local bc = state.battle_clear
    if not bc then
        bc = {elapsed = 0, scan_in = 0, killed = 0, unattackable = {}, logged = false}
        state.battle_clear = bc
    end
    bc.elapsed = bc.elapsed + dt
    bc.scan_in = bc.scan_in - dt
    local kibo_scene = kibo_scene_of(scene)
    local g = scene.g

    if bc.target and bc.target.ap then
        local ok_hp, cur_hp = pcall(g.invoke, bc.target.ap, "get_TotalHp", none)
        if not ok_hp or type(cur_hp) ~= "number" or cur_hp <= 0 then
            bc.killed = bc.killed + 1
            bc.target, bc.ever_damaged, bc.no_damage_since, bc.probing_since, bc.retry_at = nil, nil, nil, nil, nil
            bc.scan_in = 0
        end
    end

    if not bc.target or bc.scan_in <= 0 then
        bc.scan_in = battle_rescan_interval
        local engaged, specials, killable = kibo_actions.find_in_battle_enemies(
            kibo_scene, battle_scan_range, battle_fallback_range)
        if specials and #specials > 0 then
            start_special_escape(state, ctx, scene, specials, "特殊奇波", format_special_label(specials))
            step_battle_escape(state, ctx, scene, 0)
            return true
        end
        local avail, kept = {}, nil
        local prev_eid = bc.target and bc.target.entity_id
        for i = 1, #(killable or {}) do
            local m = killable[i]
            if not bc.unattackable[m.entity_id] then
                avail[#avail + 1] = m
                if prev_eid and m.entity_id == prev_eid then kept = m end
            end
        end
        if kept then
            bc.target = kept
        elseif #avail > 0 then
            bc.target = avail[1]
            bc.ever_damaged, bc.no_damage_since, bc.probing_since, bc.retry_at = nil, nil, nil, nil
        else
            bc.target = nil
            if engaged and #engaged > 0 then
                start_special_escape(state, ctx, scene, engaged, "无法清理战斗怪物", "")
                step_battle_escape(state, ctx, scene, 0)
                return true
            end
            if bc.killed > 0 then
                progress(state, ("已清理 %d 只拉仇恨怪物，等待脱战"):format(bc.killed))
            else
                progress(state, "已暂停：战斗中")
            end
            return true
        end
    end

    local target_enemy = bc.target
    if not target_enemy then
        progress(state, bc.killed > 0 and ("已清理 %d 只拉仇恨怪物，等待脱战"):format(bc.killed) or "已暂停：战斗中")
        return true
    end

    if bc.retry_at and bc.elapsed < bc.retry_at then
        progress(state, ("战斗中，【%s】锁血/转阶段，等待继续清理"):format(target_enemy.name or "怪物"))
        return true
    end
    bc.retry_at = nil

    if not bc.logged then
        bc.logged = true
        if ctx and ctx.log then
            ctx.log(("自动收集 · 进战自动清理【%s】"):format(target_enemy.name or "怪物"))
        end
    end

    -- Reuse one-click Kibo kill logic with strict protection: keep_flash=true, allow_special=false.
    local res = kibo_actions.burst_kill(kibo_scene, target_enemy, battle_max_burst_hits, true, false)
    if res == "map_changed" then
        M.stop(state, "地图已切换，自动收集已停止")
        return true
    elseif res == "protected" then
        start_special_escape(state, ctx, scene, {target_enemy}, "特殊奇波", format_special_label({target_enemy}))
        step_battle_escape(state, ctx, scene, 0)
        return true
    elseif res == "killed" then
        bc.killed = bc.killed + 1
        bc.target, bc.ever_damaged, bc.no_damage_since, bc.probing_since, bc.retry_at = nil, nil, nil, nil, nil
        bc.scan_in = 0
        progress(state, ("战斗中，已清理 %d 只怪物，等待脱战"):format(bc.killed))
        return true
    elseif res == "damaged" then
        bc.ever_damaged = true
        bc.no_damage_since, bc.probing_since = nil, nil
        progress(state, ("战斗中，正在清理【%s】"):format(target_enemy.name or "怪物"))
        return true
    elseif res == "waiting_text" then
        return true
    elseif res == "probing" then
        bc.probing_since = bc.probing_since or bc.elapsed
        progress(state, ("战斗中，正在准备清理【%s】"):format(target_enemy.name or "怪物"))
        if bc.elapsed - bc.probing_since >= battle_probing_timeout then
            bc.unattackable[target_enemy.entity_id] = true
            bc.target, bc.probing_since, bc.no_damage_since, bc.scan_in = nil, nil, nil, 0
        end
        return true
    else
        bc.probing_since = nil
        bc.no_damage_since = bc.no_damage_since or bc.elapsed
        local timeout = bc.ever_damaged and battle_phase_lock_timeout or battle_no_damage_timeout
        if bc.ever_damaged then
            bc.retry_at = bc.elapsed + battle_phase_lock_retry_interval
            progress(state, ("战斗中，【%s】锁血/转阶段，等待继续清理"):format(target_enemy.name or "怪物"))
        else
            progress(state, ("战斗中，尝试清理【%s】"):format(target_enemy.name or "怪物"))
        end
        if bc.elapsed - bc.no_damage_since >= timeout then
            bc.unattackable[target_enemy.entity_id] = true
            bc.target, bc.ever_damaged, bc.no_damage_since, bc.retry_at, bc.scan_in = nil, nil, nil, nil, 0
        end
        return true
    end
end

function M.tick(state, ctx, scene, dt, allowed, pause_reason)
    if not state.running then return end
    state.ctx = ctx
    sync_gather_speed_mode(state, ctx)
    if state.perf and type(dt) == "number" and dt > 0 then
        state.perf.total_sec = state.perf.total_sec + dt
    end
    if state.resume_message then state.message, state.resume_message = state.resume_message, nil end
    if not state.current then release_terrain(state) end
    if scene and scene.in_battle then
        allowed, pause_reason = false, "战斗中"
        state.continuing_gather = nil
    end
    if state.release_attack then
        state.attack_release_in = state.attack_release_in - dt
        if state.attack_release_in <= 0 or not allowed then release_attack(state) end
    end
    if state.gather_nudge then
        state.gather_nudge.time = state.gather_nudge.time - dt
        if state.gather_nudge.time <= 0 or not allowed then release_nudge(state) end
    end
    if scene and state.map_id and scene.map_id ~= state.map_id then
        M.stop(state, "地图已切换，自动收集已停止")
        return
    end
    local world_ready = ctx.world_ready()
    if state.mode.options.egg and scene and world_ready and scene.mode ~= "story" then
        state.reward_in = (state.reward_in or 0) - dt
        if state.reward_in <= 0 then
            state.reward_in = 0.25
            -- Reward pages can pause the hero or hide the world HUD. Handle
            -- this specific page before the ordinary menu/idle pause gates.
            if actions.dismiss_reward(scene) then
                local current = state.current
                if current and current.target.event_id and current.sent then
                    current.reward_received = true
                end
                progress(state, "已关闭奇波蛋弹窗，等待角色恢复")
                return
            end
        end
    end
    local in_gather_battle = state.mode.options.gather and scene and scene.in_battle
        and world_ready and (scene.mode == nil or scene.mode == "world")
    if in_gather_battle then
        if state.perf and type(dt) == "number" and dt > 0 then
            state.perf.battle_sec = state.perf.battle_sec + dt
        end
        release_lookahead_terrain(state)
        state.map_id = state.map_id or scene.map_id
        state.trace_in = 0
        state.airborne_elapsed = 0
        if state.airborne_recovery and not state.airborne_recovery.transfer_complete then
            state.airborne_recovery = nil
        end
        if state.current then state.current.landing_search, state.current.departure_pickup = nil, nil end
        release_nudge(state)
        restore_idle(state)
        local ready, reason = actions.ready(scene)
        if not ready then
            state.battle_clear = nil
            if state.battle_escape and not state.battle_escape.transfer_complete then
                release_battle_escape(state)
            end
            pause(state, reason)
            return
        end
        if state.battle_escape then
            step_battle_escape(state, ctx, scene, dt)
            return
        end
        step_battle_clear(state, ctx, scene, dt)
        return
    end
    if state.battle_clear then
        state.battle_clear = nil
    end
    if state.battle_escape then
        if not scene or not world_ready or (scene.mode ~= nil and scene.mode ~= "world") then
            if not state.battle_escape.transfer_complete then release_battle_escape(state) end
        elseif state.battle_escape.transfer_complete then
            if step_battle_escape(state, ctx, scene, dt) then return end
        else
            release_battle_escape(state)
        end
    end
    if not scene or not allowed or not world_ready then
        state.trace_in = 0
        state.airborne_elapsed = 0
        if state.airborne_recovery and not state.airborne_recovery.transfer_complete then
            state.airborne_recovery = nil
        end
        if state.current then state.current.landing_search, state.current.departure_pickup = nil, nil end
        if state.current and state.current.nest_recovery then state.current.nest_recovery.search = {} end
        release_lookahead_terrain(state)
        release_nudge(state)
        restore_idle(state)
        pause(state, pause_reason or "等待大世界")
        return
    end
    state.map_id = state.map_id or scene.map_id
    if state.scene ~= scene then
        release_lookahead_terrain(state)
        state.hostile_cache = nil
        state.trace_in = 0
        -- Recreating the scanner during the same-map transfer must not replay
        -- that target's full transfer. Keep it pending and refresh references.
        if state.mode.options.gather and state.scene then
            scene.gather_points = state.scene.gather_points
            scene.excluded_gathers = scene.excluded_gathers or state.scene.excluded_gathers
            scene.unreachable_gathers = state.scene.unreachable_gathers or {}
        end
        state.scene, state.empty_since = scene, nil
        state.await_scan = scene.scan_generation or 0
        if state.airborne_recovery and not state.airborne_recovery.transfer_complete then
            state.airborne_recovery.search = {}
        end
        if state.current then
            state.current.rebind_scan = state.await_scan
            state.current.landing_search, state.current.departure_pickup = nil, nil
            if state.current.nest_recovery then state.current.nest_recovery.search = {} end
        end
    end
    local ready, reason = actions.ready(scene)
    if not ready then
        state.airborne_elapsed = 0
        if state.airborne_recovery and not state.airborne_recovery.transfer_complete then
            state.airborne_recovery = nil
        end
        if state.current then state.current.landing_search, state.current.departure_pickup = nil, nil end
        if state.current and state.current.nest_recovery then state.current.nest_recovery.search = {} end
        restore_idle(state)
        pause(state, reason)
        return
    end
    if state.idle_scene ~= scene then
        restore_idle(state)
        state.idle_scene, state.idle_control = scene, actions.suppress_idle(scene)
    end
    if state.mode.options.gather then
        update_gather_trace(state, scene, dt)
        local current = state.current
        if current then
            local pickup = current.departure_pickup
            if pickup and not gather_prioritized(state, pickup.target) then current.departure_pickup = nil end
            if not gather_prioritized(state, current.target) and not current.departure_pickup
                and (current.travel_pending or (current.in_place and not current.placement and not current.sent)) then
                defer_gather_target(state, current)
            end
        end
        if state.mode.tracked_only and not (state.gather_trace and next(state.gather_trace))
            and not state.current and not next(state.pending_gathers) then
            M.stop(state, "请至少勾选一项采集类别，或在游戏内追踪资源")
            return
        end
    end
    if world.frame_expired and world.frame_expired(scene) then return end
    if state.idle_step_in then
        state.idle_step_in = state.idle_step_in - dt
        if state.idle_step_in > 0 then return end
        state.idle_step_in = nil
    end
    local current = state.current
    local nearby_current
    local travel_stalled = state.mode.options.gather and (not current or current.travel_pending)
        and gather_travel_stalled(state, scene)
    local slow_holding = state.throttled_gather and state.mode.options.gather
        and (next(state.pending_gathers) ~= nil
            or (state.slow_pause_until or 0) > ((state.gather_time or 0) + (state.tick_elapsed or 0) + dt))
    if (not current or current.travel_pending) and state.mode.options.gather and not state.gather_nudge
        and not slow_holding
        and not state.attack_advance_pending and not in_water(scene)
        and (state.airborne_elapsed or 0) < airborne_stuck_delay and not state.airborne_recovery
        and not scene.scan_error and (scene.scan_generation or 0) > state.await_scan then
        nearby_current = (current and current.departure_pickup)
            or ready_gather_here(state, scene, current and current.id, travel_stalled)
        if current and nearby_current then
            defer_gather_target(state, current)
            current = nil
        end
    end
    state.tick_in = (state.tick_in or 0) - dt
    state.tick_elapsed = (state.tick_elapsed or 0) + dt
    if state.tick_in > 0 and not nearby_current then return end
    state.attack_advance_pending = nil
    local elapsed = state.tick_elapsed
    state.tick_elapsed = 0
    local airborne_now = in_air(scene)
    local transferring = (current and current.transfer_complete ~= nil)
        or (state.airborne_recovery and state.airborne_recovery.transfer_complete ~= nil)
        or (current and current.target.kind ~= "gather" and (current.elapsed or 0) < (current.arrived_after or 0))
    if not airborne_now or in_water(scene) or transferring then
        state.airborne_elapsed = 0
        if not airborne_now then state.airborne_recovery_tried = nil end
    else
        state.airborne_elapsed = (state.airborne_elapsed or 0) + elapsed
    end
    local stuck_air = (state.airborne_elapsed or 0) >= airborne_stuck_delay
    state.tick_in = current and not current.sent and (current.gather_ready_deadline or current.in_place) and 0
        or (state.mode.options.gather and gather_interval or 0.2)
    if state.mode.options.gather then
        state.gather_time = state.gather_time + elapsed
        if next(state.pending_gathers) and (awaiting_pickup(state) or state.gather_time >= state.next_confirm) then
            state.next_confirm = state.gather_time + gather_interval
            local done_before = state.done
            local retry_ready = confirm_gathers(state, ctx, scene)
            local was_prioritizing = state.prioritize_tracked
            update_gather_priority(state)
            if not current and ((retry_ready and not nearby_current)
                or (state.done > done_before and not nearby_current and next(state.gather_recheck))
                or was_prioritizing ~= state.prioritize_tracked) then
                state.tick_in = 0
                return
            end
        end
    end
    if world.frame_expired and world.frame_expired(scene) then
        state.tick_in = 0
        return
    end
    if state.airborne_recovery and step_airborne_recovery(state, ctx, scene, elapsed) then return end
    if not current then
        if scene.scan_error or (scene.scan_generation or 0) <= state.await_scan then
            progress(state, "等待本地图扫描完成")
            return
        end
        if state.gather_nudge then return end
        if state.mode.options.gather and state.throttled_gather then
            if next(state.pending_gathers) then
                state.tick_in = gather_interval
                if state.perf then state.perf.wait_confirm_sec = state.perf.wait_confirm_sec + elapsed end
                progress(state, "等待采集确认")
                return
            end
            if (state.slow_pause_until or 0) > state.gather_time then
                state.tick_in = math.min(gather_interval, state.slow_pause_until - state.gather_time)
                progress(state, "节拍停顿中")
                return
            end
        end
        local swimming = in_water(scene)
        local escaping = swimming or stuck_air
        if not escaping and not (nearby_current and nearby_current.shown_sid) and state.idle_control
            and not state.personal_idle_nudged and state.idle_control.personal_playing() then
            state.personal_idle_nudged = true
            if actions.interrupt_action then actions.interrupt_action(scene) end
            if actions.leave_personal_idle(scene) then
                state.idle_step_in = 0.15
                progress(state, "打断待机动作，准备开始")
                return
            end
            if start_nudge(state, scene) then return end
        end
        if travel_stalled and state.gather_travel_failures and not nearby_current and not escaping then
            progress(state, "已暂停位移：仍在检查附近采集物，采到或走动后恢复")
            return
        end
        local continue_now = state.continuing_gather
        local force_transfer = stuck_air
        if not nearby_current and not escaping and not can_act(state, scene) then
            if state.start_interrupt then
                if not state.start_interrupt_tried then
                    state.start_interrupt_tried = true
                    state.start_interrupt_elapsed = 0
                    local _, cut_reason
                    if actions.interrupt_action then _, cut_reason = actions.interrupt_action(scene) end
                    if cut_reason == "egg_busy" then
                        state.start_interrupt = nil
                        progress(state, "等待角色动作结束")
                        return
                    end
                    if not can_act(state, scene) then
                        if start_nudge(state, scene) then
                            state.tick_in = 0
                            progress(state, "打断角色动作，准备开始")
                            return
                        end
                        if actions.leave_personal_idle and actions.leave_personal_idle(scene) then
                            state.idle_step_in = 0.15
                            progress(state, "打断角色动作，准备开始")
                            return
                        end
                        state.tick_in = 0
                        progress(state, "打断角色动作，准备开始")
                        return
                    end
                else
                    state.start_interrupt_elapsed = (state.start_interrupt_elapsed or 0) + elapsed
                    if state.start_interrupt_elapsed < start_interrupt_timeout then
                        state.tick_in = 0
                        progress(state, "打断角色动作，准备开始")
                        return
                    end
                    local _, cut_reason
                    if actions.interrupt_action then _, cut_reason = actions.interrupt_action(scene) end
                    if cut_reason == "egg_busy" then
                        state.start_interrupt = nil
                        progress(state, "等待角色动作结束")
                        return
                    end
                    force_transfer = true
                end
            else
                if airborne_now then
                    progress(state, "角色悬空中，等待落地")
                    return
                end
                if state.mode.options.gather and not state.gather_idle_nudged then
                    state.gather_idle_since = state.gather_idle_since or state.gather_time
                    if state.gather_time - state.gather_idle_since >= gather_nudge_delay then
                        state.gather_idle_nudged = true
                        if start_nudge(state, scene) then return end
                    end
                end
                progress(state, "等待角色动作结束")
                return
            end
        end
        state.start_interrupt, state.start_interrupt_tried, state.start_interrupt_elapsed = nil, nil, nil
        state.gather_idle_since, state.gather_idle_nudged = nil, nil
        if state.mode.egg_filter and not state.egg_diag_logged and world.egg_scan_diagnostics then
            state.egg_diag_logged = true
            local ok_diag, diag = pcall(world.egg_scan_diagnostics, scene, state.mode.egg_filter)
            if ok_diag and diag and ctx and ctx.log then
                ctx.log("一键收蛋诊断(开始) · " .. tostring(diag))
            end
        end
        local distance
        if nearby_current then
            current = nearby_current
            if state.perf then state.perf.in_place_hits = state.perf.in_place_hits + 1 end
        else
            current, distance = next_target(state, scene, swimming or force_transfer)
            if current and current.in_place and state.perf then
                state.perf.in_place_hits = state.perf.in_place_hits + 1
            end
        end
        if not current then
            if next(state.pending_gathers) then
                state.tick_in = 0
                if state.perf then state.perf.wait_confirm_sec = state.perf.wait_confirm_sec + elapsed end
                progress(state, "等待剩余采集点位确认")
                return
            end
            if (stuck_air or (force_transfer and airborne_now)) and not state.airborne_recovery_tried and actions.recover_ground then
                local pos = world.player(scene)
                if pos then
                    state.airborne_recovery = {origin = player_coords(scene, pos), search = {}}
                    state.tick_in = 0
                    progress(state, "角色悬空，正在寻找脱困落点")
                    return
                end
            end
            -- A second completed scan catches targets streamed in by the last hop.
            if not state.mode.options.gather and not state.empty_since then
                state.empty_since, state.await_scan = true, scene.scan_generation
                return
            end
            if state.mode.options.egg and state.done > 0 and actions.has_pending_egg_reward
                and actions.has_pending_egg_reward(scene) then
                state.egg_drain_since = (state.egg_drain_since or 0) + elapsed
                if state.egg_drain_since < 8 then
                    state.tick_in = 0.25
                    progress(state, "等待并关闭剩余奇波蛋弹窗")
                    return
                end
            end
            return finish_collection(state)
        end
        if state.mode.options.gather and current.target.kind == "gather" and not current.in_place then
            local will_tp = placement.should_teleport(distance, swimming, force_transfer)
            local must_wait, pending_cnt = must_wait_pending_pickup(state, current.target, will_tp)
            if must_wait then
                update_lookahead_terrain(state, scene, elapsed)
                state.tick_in = 0
                if state.perf then state.perf.wait_confirm_sec = state.perf.wait_confirm_sec + elapsed end
                progress(state, "等待采集确认后继续位移")
                return
            elseif pending_cnt > 0 and state.perf then
                state.perf.pipeline_skips = state.perf.pipeline_skips + 1
            end
        end
        state.empty_since = nil
        state.egg_drain_since = nil
        local nest = current.target.kind == "egg_nest"
        if nest then
            local eligible, _, _, reason = world.nest_eligible(scene, current.target.event_id, current.target.nest_rules)
            if not eligible or world.nest_has_egg(scene, current.target) then
                withdraw_nest(state, ctx, scene, current, reason or "已出蛋，刷新拾取点")
                return
            end
            ctx.log(("自动收集 · 前往蛋窝 · 点位 %s · 事件 %s"):format(tostring(current.id), tostring(current.target.event_id)))
        end
        -- A budget interruption during the completion read must leave the
        -- target selectable. No movement or interaction has been dispatched.
        local gather = current.target.kind == "gather"
        local complete = not gather and actions.complete(scene, current.id, current.target)
        state.attempted[current.id] = true
        if gather then
            if not nearby_current and not world.gather_available(scene, current.id) then
                state.tick_in = 0
                return
            end
            if state.gather_recheck[current.id] then
                state.gather_recheck[current.id] = nil
                state.failed = math.max(0, state.failed - 1)
                current.was_recheck = true
            end
        elseif complete then
            -- A stale marker is not a newly collected reward.
            world.note_pickup(scene, current.id, current.target.kind)
            if current.target.nest_id then state.attempted[current.target.nest_id] = true end
            return
        end
        -- The game may already have moved the player when the host interrupts
        -- the call. Resume with a valid arrival state instead of moving twice.
        current.phase = "arriving"
        current.arrived_after = (current.in_place or nest) and 0 or (current.target.kind == "star" and 0.5 or 1.5)
        if not gather then current.adjustments, current.next_adjust = 0, 8 end
        state.current = current
        if gather then
            current.travel_pending = not current.in_place
            if force_transfer then current.force_transfer = true end
            if stuck_air then
                local ppos = world.player(scene)
                current.avoid_position = ppos and player_coords(scene, ppos) or nil
            end
        else
            if force_transfer or not current.target.event_id or distance > arrival_range^2 then
                if placement.should_teleport(distance, swimming, force_transfer) then
                    if stuck_air then
                        state.airborne_elapsed = 0
                        state.airborne_recovery_tried = nil
                        ctx.log("自动收集 · 检测到角色持续悬空，改为官方传送脱困")
                    end
                    current.placement = actions.teleport(scene, current.target, current.id)
                else
                    local release, ready
                    if actions.preload_terrain then
                        release, ready = actions.preload_terrain(scene, current.target)
                    end
                    if release then
                        state.gather_terrain = {release = release, ready = ready, elapsed = 0,
                            deadline = gather_terrain_timeout}
                        current.pending_local_move = true
                        state.tick_in = 0
                    else
                        current.placement = actions.move(scene, current.target, current.id)
                    end
                end
            end
        end
        if current.in_place or current.travel_pending or current.pending_local_move then state.tick_in = 0 end
        if gather and current.in_place then
            local prof = state.throttled_gather and current_speed_profile(state) or nil
            if prof and prof.inplace_min then
                current.slow_interact_at = state.gather_time + slow_jitter(state, prof.inplace_min, prof.inplace_max)
                current.shown_deadline = current.slow_interact_at + gather_ready_timeout
            else
                current.shown_deadline = state.gather_time + gather_ready_timeout
            end
        end
        progress(state, current.pending_local_move and "正在预加载目标地形"
            or is_tracked(state, current.target) and "正在优先采集追踪资源"
            or current.in_place and "正在采集周围资源" or "正在前往" .. labels[current.target.kind])
        if not continue_now and not nearby_current then return end
        elapsed = 0
    end
    if current.rebind_scan then
        if scene.scan_error or (scene.scan_generation or 0) <= current.rebind_scan then
            state.tick_in = 0
            progress(state, "等待传送后场景扫描完成")
            return
        end
        current.rebind_scan = nil
    end
    local live_started, live_phase, live_egg, nest_pending
    if current.target.kind == "egg_nest" and current.phase ~= "settle" and not current.sent
        and not current.reward_received then
        local eligible, reason, reward
        eligible, live_started, live_phase, reason, reward = world.nest_eligible(scene, current.target.event_id,
            current.target.nest_rules)
        nest_pending = reward == "pending"
        if not eligible then
            -- A closed event wins over a stale button. An active reward can replace
            -- the nest while we are out of streaming range visiting a missing member.
            live_egg = reward ~= "closed" and ((reward == "reward" and current.nest_recovery
                and current.nest_recovery_tried) or world.nest_has_egg(scene, current.target))
            if reward == "closed" or (not live_egg and not (scene.nest_eggs and scene.nest_eggs[current.id])) then
                withdraw_nest(state, ctx, scene, current, reason)
                return
            end
        end
    end
    if current.pending_local_move then
        local terrain = state.gather_terrain
        if terrain then
            terrain.elapsed = (terrain.elapsed or 0) + elapsed
            if terrain.ready and not terrain.ready() and terrain.elapsed < terrain.deadline then
                state.tick_in = 0
                progress(state, "正在预加载目标地形")
                return
            end
            release_terrain(state)
        end
        current.pending_local_move = nil
        local pos = world.player(scene)
        local dist_sq = pos and distance_squared(player_coords(scene, pos), current.target)
        if placement.should_teleport(dist_sq, in_water(scene), false) then
            current.placement = actions.teleport(scene, current.target, current.id)
        else
            current.placement = actions.move(scene, current.target, current.id)
        end
        current.elapsed, current.arrived_after = 0,
            current.target.kind == "egg_nest" and 0 or (current.target.kind == "star" and 0.5 or 1.5)
        progress(state, "正在前往" .. labels[current.target.kind])
        return
    end
    if current.transfer_complete then
        local finished = current.transfer_complete()
        if not finished and state.gather_time >= (current.transfer_started or 0) + 0.4 then
            local pos = world.player(scene)
            local landing = current.placement and (current.placement.position or current.placement.anchor)
            if pos and landing then
                local point = player_coords(scene, pos)
                local reach = gather_reach(current.target)
                local at_landing = distance_squared(point, landing) <= transfer_arrival_range^2
                    or distance_squared(point, current.target) <= reach^2
                local moved_away = current.travel_origin
                    and distance_squared(point, current.travel_origin) >= gather_resume_distance^2
                local in_progress = world.transfer_in_progress and world.transfer_in_progress(scene)
                if at_landing and in_progress ~= true
                    and (moved_away or state.gather_time >= (current.transfer_started or 0) + 2) then
                    finished = true
                    ctx.log(("自动收集 · 传送回调未触发，已按落点确认完成 · 点位 %s"):format(tostring(current.id)))
                end
            end
        end
        if not finished then
            if state.gather_time >= current.transfer_deadline then
                -- 单个点位的同图传送未确认不再停止整个一键任务：记录失败后跳过该点继续后面的点位。
                if current.target.kind == "gather" then
                    record_travel_failure(state, ctx, current, current.travel_origin, "传送未确认完成", true)
                else
                    state.current, state.tick_in = nil, 0
                    release_terrain(state)
                    state.failed = state.failed + 1
                    state.await_scan = scene.scan_generation or 0
                    ctx.log(("自动收集 · 传送未确认完成 · 点位 %s"):format(tostring(current.id)))
                    progress(state, "传送未确认完成，跳过该点位")
                end
                return
            end
            state.tick_in = 0
            progress(state, "传送中，等待游戏确认完成")
            return
        end
        current.transfer_complete, current.transfer_started, current.transfer_deadline = nil, nil, nil
        current.was_loading = nil
        current.loading_timeout = gather_transfer_loading_timeout
        current.gather_ready_deadline = state.gather_time + gather_ready_timeout
        current.gather_loading_deadline = state.gather_time + gather_transfer_loading_timeout
        state.tick_in = 0
        elapsed = 0
    end
    if current.target.kind == "gather" and not current.sent and current.phase ~= "settle"
        and not gather_allowed(state, current.target) then
        skip_unavailable_gather(state, scene, current)
        return
    end
    local ready_deadline = gather_active_deadline(current)
    if current.target.kind == "gather" and not current.travel_pending and not current.sent
        and current ~= nearby_current and not state.gather_nudge then
        local final_check = ready_deadline and state.gather_time >= ready_deadline
        local id, visible, sid = visible_gather(state, scene, current.id, true, final_check)
        if id then
            current.target, current.shown_sid, current.in_place = visible, sid, true
            current.gather_ready_deadline, current.gather_loading_deadline, current.was_loading = nil, nil, nil
            current.shown_deadline = current.shown_deadline or state.gather_time + gather_ready_timeout
            ready_deadline = nil
        end
    end
    if ready_deadline and state.gather_time >= ready_deadline then
        if actions.complete(scene, current.id, current.target) then
            skip_unavailable_gather(state, scene, current)
            return
        end
        if retry_gather_arrival(state, ctx, scene, current, airborne_now) then return end
        if not current.landed then
            record_travel_failure(state, ctx, current, current.travel_origin, "未到达采集落点", true)
            return
        end
        local loading_timed_out = current.was_loading == true
        state.current, state.tick_in = nil, 0
        release_terrain(state)
        state.retry_gathers[current.id] = nil
        if loading_timed_out and not current.was_recheck then
            -- 首次模型加载超时不直接判死刑/写冷却：清除 attempted 与 gather_moved，
            -- 交由 next_target 的 rank=4 在本图末尾 AOI 空闲时统一复核一次，大幅降低误失。
            state.exhausted_buttons[current.id] = nil
            state.attempted[current.id] = nil
            state.gather_moved[current.id] = nil
            state.gather_recheck[current.id] = true
        else
            state.exhausted_buttons[current.id] = {permanent = true}
            if world.note_gather_timeout then
                pcall(world.note_gather_timeout, scene, current.id)
            end
        end
        state.failed = state.failed + 1
        if state.perf then state.perf.timeout_count = state.perf.timeout_count + 1 end
        ctx.log(("自动收集超时 · %s · 点位 %s%s"):format(
            loading_timed_out and "位移后模型加载超时" or "位移后无法采集",
            tostring(current.id),
            (loading_timed_out and not current.was_recheck) and "（已安排末尾复核）" or ""))
        progress(state, loading_timed_out
            and ("位移后 %g 秒模型仍未加载完成，继续下一个"):format(current.loading_timeout or gather_loading_timeout)
            or ("位移后 %g 秒仍无法采集，继续下一个"):format(gather_ready_timeout))
        return
    end
    if state.gather_nudge then return end
    local refreshed = scene.units[current.id]
    local event_egg = live_egg or (refreshed and refreshed.kind == "egg" and refreshed.event_id
        and refreshed.event_id == current.target.event_id)
    if refreshed and state.mode.chest_type
        and (refreshed.kind ~= "chest" or refreshed.chest_type ~= state.mode.chest_type) then
        state.current, state.await_scan = nil, scene.scan_generation or 0
        return
    end
    if refreshed and state.mode.egg_filter and not event_egg
        and not egg_filter.matches(state.mode.egg_filter, refreshed, current.id) then
        state.current, state.await_scan = nil, scene.scan_generation or 0
        return
    end
    if refreshed and refreshed.kind ~= current.target.kind then refreshed = nil end
    if refreshed and not current.shown_sid then current.target = refreshed end
    local target = current.target
    local gather = target.kind == "gather"
    local nest = target.kind == "egg_nest"
    local nest_egg = nest and scene.nest_eggs and scene.nest_eggs[current.id]
    current.elapsed = current.elapsed + elapsed
    if current.phase == "settle" then
        local egg_pending = state.mode.options.egg and current.elapsed < 8
            and actions.has_pending_egg_reward and actions.has_pending_egg_reward(scene)
        if not egg_pending and (gather or current.elapsed >= 1.5) and (can_act(state, scene) or in_water(scene) or stuck_air) then
            state.current = nil
            if gather then
                schedule_step_pause(state)
            else
                state.await_scan = scene.scan_generation or 0
            end
        elseif gather then
            if current.elapsed >= gather_timeout then
                state.current, state.tick_in = nil, 0
            elseif not current.settle_nudged and current.elapsed >= settle_nudge_delay then
                current.settle_nudged = true
                start_nudge(state, scene)
            end
        end
        return
    end
    if current.reward_received or ((not target.event_id or current.sent) and actions.complete(scene, current.id, target))
        or (current.egg_id and actions.complete(scene, current.egg_id, egg_target)) then
        if gather and not current.sent and not state.retry_gathers[current.id] then
            state.gather_confirmed[current.id] = true
            if world.note_gather_collected then
                pcall(world.note_gather_collected, scene, current.id, target and target.spawner_id)
            end
            skip_unavailable_gather(state, scene, current)
            return
        end
        if target.event_id then world.note_nest_pickup(scene, current.id, target.event_id) end
        if target.nest_id then
            state.attempted[target.nest_id] = true
            world.note_nest_pickup(scene, target.nest_id, target.nest_event_id)
        end
        local matched_egg = current.egg_id or nest_egg
        if matched_egg then state.attempted[matched_egg] = true end
        if not gather then
            world.note_pickup(scene, current.id, target.kind)
            if matched_egg then world.note_pickup(scene, matched_egg, "egg") end
        end
        state.done = state.done + 1
        if gather then
            state.gather_travel_failures = nil
            state.retry_gathers[current.id] = nil
            state.gather_confirmed[current.id] = true
            if world.note_gather_collected then
                pcall(world.note_gather_collected, scene, current.id, target and target.spawner_id)
            end
        end
        current.phase, current.elapsed = "settle", 0
        progress(state, "已确认收集，等待动作结束")
        return
    end
    local button_timed_out = current.shown_deadline and state.gather_time >= current.shown_deadline
    if button_timed_out and not current.shown_sid then
        expire_gather_button(state, ctx, current, false)
        return
    end
    local nest_running = nest and (live_started or (live_started == nil and refreshed and refreshed.nest_started)
        or nest_egg ~= nil or event_egg)
    if nest then current.nest_phase = live_phase or (refreshed and refreshed.nest_phase) end
    if nest_running and current.deadline and not current.event_started then
        current.event_started = true
        current.deadline = current.elapsed + nest_wait
    end
    local is_explore = target.kind == "wumi" or target.kind == "star"
    if current.elapsed >= (current.deadline or (gather and gather_timeout or (is_explore and explore_timeout or target_timeout)))
        and not (current.travel_pending and state.gather_terrain and state.gather_time < state.gather_terrain.deadline) then
        state.failed = state.failed + 1
        local unstarted = nest and current.deadline and not current.event_started and not current.sent
        local reason = unstarted and "产蛋流程未开始"
            or nest and ((current.nest_phase == 2 and not current.sent) and "产蛋奇波未到齐" or "产蛋等待超时")
            or labels[target.kind]
        local detail = ""
        if nest then
            local ok, diagnostic = pcall(world.nest_diagnostics, scene, target)
            detail = " · " .. (ok and diagnostic or ("读取产蛋状态失败：" .. tostring(diagnostic)))
            if current.trigger_reason then detail = detail .. " · 补触发：" .. current.trigger_reason end
        end
        ctx.log(("自动收集超时 · %s · 点位 %s%s"):format(reason, tostring(current.id), detail))
        state.current = nil
        if gather then
            state.exhausted_buttons[current.id] = {permanent = true}
            state.retry_gathers[current.id] = nil
            state.gather_recheck[current.id] = nil
            release_terrain(state)
            state.tick_in = 0
        else
            state.await_scan = scene.scan_generation or 0
        end
        progress(state, nest and (reason .. "，继续下一个") or "点位超时，继续下一个")
        return
    end
    local pos = world.player(scene)
    if not pos then return end
    -- During a round trip the player can be well outside the nest arrival range.
    if nest and current.nest_recovery and not current.sent then
        recover_nest(state, ctx, scene, current, nest_egg ~= nil or event_egg)
        return
    end
    local g = scene.g
    local anchor = current.placement and current.placement.anchor or target
    local dx, dy, dz = g.get(pos, "x") - anchor.x, g.get(pos, "y") - anchor.y, g.get(pos, "z") - anchor.z
    local distance = dx^2 + dy^2 + dz^2
    if current.in_place and not current.shown_sid and distance > gather_reach(target)^2 then
        current.in_place, current.travel_pending, current.shown_deadline = false, true, nil
    end
    if current.travel_pending then
        local correcting = state.gather_corrections and type(state.gather_corrections[current.id]) == "table"
        if state.gather_moved[current.id] and not correcting then
            skip_unavailable_gather(state, scene, current)
            return
        end
        local swimming = in_water(scene)
        local force_transfer = swimming or stuck_air or current.force_transfer
        if correcting and (force_transfer or airborne_now or distance > correction_range(target)^2) then
            record_travel_failure(state, ctx, current, player_coords(scene, pos), "校正已不在附近，跳过该点位", false)
            return
        end
        -- Use a full transfer above 500 m or to escape swimming, airborne stuck states, or a stubborn startup action cleanly.
        local nearby = not placement.should_teleport(distance, swimming, stuck_air or current.force_transfer)
        local far_move = nearby and distance > far_move_range^2
        if not force_transfer and not nearby and has_nearby_tracked_target(state, scene, pos) then
            defer_gather_target(state, current)
            return
        end
        -- 若 Lookahead 已经为当前点提前挂过地形探针，直接无缝接管
        if not state.gather_terrain and state.lookahead_terrain and state.lookahead_terrain.id == current.id then
            local la = state.lookahead_terrain
            state.lookahead_terrain = nil
            if state.perf then state.perf.lookahead_hits = state.perf.lookahead_hits + 1 end
            if la.ready and la.ready() then
                if la.release then pcall(la.release) end
            else
                state.gather_terrain = {
                    release = la.release,
                    ready = la.ready,
                    deadline = state.gather_time + gather_terrain_timeout,
                }
            end
        end
        local terrain = state.gather_terrain
        if terrain and terrain.ready and state.gather_time < terrain.deadline then
            if not terrain.ready() then
                state.tick_in = 0
                if state.perf then state.perf.wait_loading_sec = state.perf.wait_loading_sec + elapsed end
                progress(state, "正在预加载采集点地形")
                return
            end
            terrain.ready_since = terrain.ready_since or state.gather_time
        end
        if not force_transfer and not can_act(state, scene) then
            current.landing_search = nil
            nudge_current(state, scene, current)
            return
        end
        if must_wait_pending_pickup(state, target, not nearby) then
            state.tick_in = 0
            if state.perf then state.perf.wait_confirm_sec = state.perf.wait_confirm_sec + elapsed end
            progress(state, "等待采集确认后继续位移")
            return
        end
        local retrying = state.retry_gathers[current.id]
        local check_available = retrying and world.gather_retryable or world.gather_available
        if not check_available(scene, current.id) then
            skip_unavailable_gather(state, scene, current)
            return
        end
        local origin = player_coords(scene, pos)
        local search = current.landing_search
        if not search or search.nearby ~= nearby then
            search = gather_search(state, scene, current, nearby)
            current.landing_search = search
        end
        if (stuck_air or current.avoid_position) and not search.avoid_position then
            search.avoid_position = current.avoid_position or origin
        end
        search.on_move = function(plan, transfer_complete)
            if not nearby then state.continuing_gather = nil end
            if not nearby and (stuck_air or current.avoid_position) and not current.airborne_logged then
                current.airborne_logged = true
                ctx.log("自动收集 · 检测到角色持续悬空，改为官方传送脱困")
            end
            begin_gather_arrival(state, current, plan, origin, transfer_complete, far_move, not nearby)
        end
        local move_plan, reason
        if nearby then
            move_plan, reason = actions.move(scene, target, current.id, search)
        else
            move_plan, reason = actions.teleport(scene, target, current.id, search)
        end
        if reason == "planning_landing" then
            state.tick_in = 0
            if state.perf then state.perf.wait_planning_sec = state.perf.wait_planning_sec + elapsed end
            progress(state, "正在检查采集落点")
            return
        end
        if reason == "checking_pickups" then
            state.tick_in = 0
            progress(state, "位移前检查附近采集物")
            return
        end
        current.landing_search = nil
        if reason == "visible_pickup" or reason == "pending_pickup" then
            if reason == "pending_pickup" and state.perf then
                state.perf.wait_confirm_sec = state.perf.wait_confirm_sec + elapsed
            end
            state.tick_in = 0
            return
        end
        if reason == "nearby_tracked" then
            defer_gather_target(state, current)
            return
        end
        if reason == "unavailable" then
            skip_unavailable_gather(state, scene, current)
            return
        end
        if not move_plan then
            if reason == "unsafe_landing" then
                local has_column = actions.has_terrain_column and actions.has_terrain_column(scene, target)
                if not terrain then
                    local release, ready = actions.preload_terrain(scene, target)
                    if release then
                        terrain = {release = release, ready = ready, deadline = state.gather_time + gather_terrain_timeout}
                        state.gather_terrain = terrain
                    elseif has_column == false then
                        -- WorldSceneManager.IsInCollisionArea can report true before PhysX finishes
                        -- instantiating nearby MeshColliders (e.g. right after a transfer). Wait briefly
                        -- for the terrain column to appear instead of falsely skipping a valid resource.
                        terrain = {
                            release = function() end,
                            ready = function() return actions.has_terrain_column(scene, target) == true end,
                            deadline = state.gather_time + gather_terrain_timeout
                        }
                        state.gather_terrain = terrain
                    end
                end
                if terrain and has_column == true then
                    terrain.column_since = terrain.column_since or state.gather_time
                end
                local grace_since = terrain and (has_column == nil and terrain.ready_since or terrain.column_since)
                if terrain and state.gather_time < terrain.deadline
                    and not (terrain.ready_since and grace_since
                        and state.gather_time >= grace_since + gather_terrain_ready_grace) then
                    state.tick_in = 0
                    progress(state, "正在预加载采集点地形")
                elseif not terrain or (terrain.ready_since and has_column ~= false) then
                    -- Collision at the target is loaded, yet no walkable surface exists within reach
                    -- (e.g. map-defect prop buried underground, floating in midair, or on a vertical cliff).
                    -- Skip cleanly without counting as a failure and persist it for this map + client version.
                    if world.note_unreachable_gather then world.note_unreachable_gather(scene, current.id) end
                    ctx.log(("自动收集 · %s · 点位 %s"):format(terrain
                        and "预加载后仍找不到安全落点，跳过该点位" or "找不到安全落点，跳过该点位", tostring(current.id)))
                    skip_unavailable_gather(state, scene, current, "目标地形不可达，已跳过")
                else
                    record_travel_failure(state, ctx, current, origin, "预加载后仍找不到安全落点，跳过该点位", false)
                end
            else
                progress(state, "等待角色位置")
            end
            return
        end
        if current.travel_pending then search.on_move(move_plan) end
        return
    end
    if current.gather_ready_deadline and not current.landed then
        local landing = current.placement.position or current.placement.anchor
        local point = player_coords(scene, pos)
        local to_landing = distance_squared(point, landing)
        local moved_away = current.travel_origin
            and distance_squared(point, current.travel_origin) >= gather_resume_distance^2
        if to_landing <= gather_resume_distance^2
            or (moved_away and (to_landing <= arrival_range^2
                or (target.interact_id == 8002 and to_landing <= transfer_arrival_range^2
                    and distance <= gather_reach(target)^2))) then
            current.landed = true
            state.gather_travel_failures = nil
            if state.throttled_gather and not current.slow_interact_at then
                local prof = current_speed_profile(state)
                if prof.interact_min then
                    current.slow_interact_at = state.gather_time + slow_jitter(state, prof.interact_min, prof.interact_max)
                    current.gather_ready_deadline = math.max(
                        current.gather_ready_deadline or 0,
                        current.slow_interact_at + gather_ready_timeout)
                end
            end
        end
    end
    if dx^2 + dz^2 <= 16 then
        current.near_since = current.near_since or current.elapsed
    else
        current.near_since = nil
    end
    -- A narrow nest may be high above terrain, or a chest may only accept
    -- approaches from one side. Re-plan after streaming, with bounded retries.
    local below = dy < -1.25 and dx^2 + dz^2 <= 16
    if not gather and current.elapsed >= current.next_adjust and current.adjustments < 3
        and current.near_since and current.elapsed - current.near_since >= 4
        and (below or (current.waiting and can_act(state, scene))) then
        local adjustment = actions.adjust(scene, target, current.id, current.adjustments + 1)
        current.next_adjust = current.elapsed + (adjustment and 6 or 2)
        if adjustment then
            current.adjustments = current.adjustments + 1
            current.placement = adjustment
            current.arrived_after, current.retry_in = current.elapsed + 0.5, 0.4
            current.waiting = false
            progress(state, below and "就地校正目标所在高度" or "就地调整到可交互的一侧")
            return
        end
    end
    local allow_attack = gather and gather_attack_allowed(state, target)
    local reach = gather and gather_reach(target) or arrival_range
    -- After streaming, the live button can be in range even when the landing anchor is stale.
    if current.elapsed < current.arrived_after or (not current.in_place and distance > arrival_range^2
        and not (gather and current.landed and distance <= reach^2)
        and not (gather and distance <= reach^2
            and actions.gather_here(scene, current.id, target, pos, allow_attack))) then
        progress(state, "等待到达" .. labels[target.kind])
        return
    end
    if nest and not current.deadline then
        current.event_started = nest_running
        current.deadline = current.elapsed + (current.event_started and nest_wait or nest_start_wait)
    end
    if nest_pending and not nest_egg and not event_egg then
        progress(state, "已到蛋窝，等待同步产蛋进度和奇波名单")
        return
    end
    if nest and not current.sent and recover_nest(state, ctx, scene, current, nest_egg ~= nil or event_egg) then return end
    if nest and not current.trigger_sent and not current.event_started and not current.sent then
        -- A proximity event does not require an idle hero. Keep the world/menu/battle
        -- gates above, but do not let an idle animation suppress this fallback.
        local triggered, reason = world.trigger_nest(scene, target, pos)
        current.trigger_reason = reason
        if triggered then
            current.trigger_sent, current.trigger_reason = true, "已请求触发"
            ctx.log(("自动收集 · 补触发产蛋 · 点位 %s · 事件 %s"):format(tostring(current.id), tostring(target.event_id)))
            progress(state, "已请求触发产蛋，等待游戏确认")
            return
        end
    end
    current.retry_in = current.retry_in - elapsed
    if current.retry_in > 0 and (current.sent or not (current.gather_ready_deadline or current.in_place)) then return end
    local ready_only = not can_act(state, scene)
    if nest and not current.sent and current.nest_phase == 2 then progress(state, "等待产蛋奇波到齐") end
    if ready_only and (not gather or current.sent) then return end
    if not gather and actions.face(scene, current.id, target) then
        current.retry_in = 0.3
        progress(state, "调整角色朝向目标")
        return
    end
    if gather and state.throttled_gather and not current.sent and current.slow_interact_at
        and state.gather_time < current.slow_interact_at then
        state.tick_in = math.min(gather_interval, current.slow_interact_at - state.gather_time)
        progress(state, "就位停顿中")
        return
    end
    local result, release, triggerable
    if state.mode.options.egg then
        result = interact_egg(scene, current, nest_egg)
    else
        result, release, triggerable = actions.interact(scene, current.id, target, allow_attack, ready_only, current.shown_sid)
    end
    if gather and current.gather_ready_deadline then
        if result == "loading" then
            if state.perf then state.perf.wait_loading_sec = state.perf.wait_loading_sec + elapsed end
            if not current.sent and world.gather_available(scene, current.id) == false
                and not world.gather_breaking(scene, current.id) then
                skip_unavailable_gather(state, scene, current)
                return
            end
            current.was_loading = true
            -- 等主目标加载期间，顺手点掉脚边已就绪的簇内邻居（仅瞬发 sent_quick，不干扰主目标状态；仅急速模式启用）
            if current_speed_profile(state).side_pickup and current.landed and not current.sent and not state.gather_nudge and not in_water(scene) then
                -- 传 nil 而非 current.id，让已 attempted 的 current.id 自然被排除，优先命中其他就绪邻居
                local side = ready_gather_here(state, scene, nil, false)
                if side and side.id ~= current.id and not state.attempted[side.id] then
                    local side_atk = gather_attack_allowed(state, side.target)
                    local sr = actions.interact(scene, side.id, side.target, side_atk, false, side.shown_sid)
                    if sr == "sent_quick" then
                        state.attempted[side.id] = true
                        state.pending_gathers[side.id] = {
                            target = side.target,
                            attack = false,
                            deadline = state.gather_time + gather_confirmation_timeout,
                        }
                        if state.perf then
                            state.perf.in_place_hits = state.perf.in_place_hits + 1
                            state.perf.loading_side_hits = state.perf.loading_side_hits + 1
                        end
                        progress(state, "等待加载期间已顺手采集周围资源")
                        return
                    end
                end
            end
            -- AOI 空闲幽灵点快速熔断：落地后 AOI 队列持续空闲且连实体/模型都未创建，提前跳过并不二进宫
            if current.landed and not current.sent
                and world.gather_aoi_idle_missing and world.gather_aoi_idle_missing(scene, current.id) == true then
                current.aoi_idle_elapsed = (current.aoi_idle_elapsed or 0) + elapsed
                local ghost_limit = gather_aoi_idle_timeout
                local last_ghost = state.last_ghost_skip
                if last_ghost and (state.gather_time - last_ghost.at) <= gather_ghost_sibling_ttl
                    and distance_squared(target, last_ghost) <= gather_ghost_sibling_radius^2 then
                    ghost_limit = gather_ghost_sibling_timeout
                end
                if current.aoi_idle_elapsed >= ghost_limit and current.elapsed >= ghost_limit then
                    state.last_ghost_skip = {x = target.x, y = target.y, z = target.z, at = state.gather_time}
                    state.current, state.tick_in = nil, 0
                    release_terrain(state)
                    state.retry_gathers[current.id] = nil
                    state.gather_recheck[current.id] = nil
                    state.exhausted_buttons[current.id] = {permanent = true}
                    state.failed = state.failed + 1
                    if state.perf then
                        state.perf.timeout_count = state.perf.timeout_count + 1
                        state.perf.ghost_skips = state.perf.ghost_skips + 1
                    end
                    if world.note_gather_timeout then
                        pcall(world.note_gather_timeout, scene, current.id)
                    end
                    ctx.log(("自动收集 · AOI空闲未刷出，快速跳过（%.1fs） · 点位 %s"):format(
                        current.aoi_idle_elapsed, tostring(current.id)))
                    progress(state, "点位当前未刷出，快速跳过")
                    return
                end
            else
                current.aoi_idle_elapsed = 0
            end
            update_lookahead_terrain(state, scene, elapsed)
        elseif current.was_loading then
            current.was_loading = nil
            current.aoi_idle_elapsed = 0
            if current.gather_loading_deadline then
                current.gather_ready_deadline = math.min(
                    state.gather_time + gather_ready_timeout,
                    current.gather_loading_deadline + gather_ready_timeout)
            end
        end
    end
    if result == "excluded" and not current.sent then
        state.exhausted_buttons[current.id] = {permanent = true}
        skip_unavailable_gather(state, scene, current, "点位处于场景排除区域，跳过")
        return
    end
    if result == "no_tool" then
        state.current, state.tick_in = nil, 0
        release_terrain(state)
        state.retry_gathers[current.id] = nil
        state.exhausted_buttons[current.id] = {permanent = true}
        state.failed = state.failed + 1
        ctx.log(("自动收集 · 缺少可用采集工具 · 点位 %s"):format(tostring(current.id)))
        progress(state, "缺少可用采集工具，跳过该点位")
        return
    end
    if result == "daily_refresh" then
        current.elapsed = math.max(0, current.elapsed - elapsed)
        if current.gather_ready_deadline then
            current.gather_ready_deadline = state.gather_time + gather_ready_timeout
        end
        if current.gather_loading_deadline then
            current.gather_loading_deadline = state.gather_time + gather_loading_timeout
        end
        if current.shown_deadline then
            current.shown_deadline = state.gather_time + gather_ready_timeout
        end
        current.retry_in = 1
        progress(state, "每日刷新保护期，等待恢复")
        return
    end
    if button_timed_out and result ~= "sent" and result ~= "sent_quick" then
        expire_gather_button(state, ctx, current, triggerable)
        return
    end
    if gather and result == "waiting" and state.perf then
        state.perf.wait_button_sec = state.perf.wait_button_sec + elapsed
    end
    if gather and (result == "busy" or result == "waiting")
        and nudge_current(state, scene, current) then return end
    if result == "busy" then
        progress(state, "等待角色动作结束")
        return
    end
    current.waiting = result == "waiting"
    local attacked = result == "attacked"
    if attacked or result == "sent_quick" or result == "sent" then
        release_terrain(state)
    end
    if attacked or (result == "sent_quick" and not state.retry_gathers[current.id]) then
        if not current.in_place then state.gather_travel_failures = nil end
        if attacked then
            local prof = state.throttled_gather and current_speed_profile(state) or nil
            state.release_attack, state.attack_release_in = release, gather_interval
            state.tick_in = (prof and prof.attack_min)
                and slow_jitter(state, prof.attack_min, prof.attack_max)
                or attack_advance_delay
            state.attack_advance_pending = true
        else
            state.tick_in = state.throttled_gather and gather_interval or 0
        end
        state.pending_gathers[current.id] = {target = target, attack = attacked,
            deadline = state.gather_time + gather_confirmation_timeout}
        state.current, state.continuing_gather = nil, true
        update_lookahead_terrain(state, scene, elapsed)
        progress(state, attacked and "已普攻，等待切换" or "已发起采集，继续下一个")
        return
    end
    if result == "skipped" then
        state.current = nil
        progress(state, "已跳过需要普攻的点位")
        return
    end
    if result == "sent_quick" then result = "sent" end
    if gather then
        if result == "sent" then
            state.continuing_gather, current.sent = nil, true
            current.gather_ready_deadline, current.gather_loading_deadline, current.was_loading, current.shown_deadline =
                nil, nil, nil, nil
            if not current.in_place then state.gather_travel_failures = nil end
            state.tick_in = gather_interval
        end
        current.retry_in = result == "sent" and 0.6 or (result == "facing" and 0.1 or 0.25)
    else
        current.retry_in = result == "sent" and 5 or 1
    end
    if result == "bag_full" then M.stop(state, "奇波蛋背包已满，自动收集已停止")
    elseif result == "map_changed" then M.stop(state, "地图已切换，自动收集已停止")
    else progress(state, (result == "sent" or (gather and current.sent)) and "已交互，等待收集确认"
        or result == "facing" and "调整角色朝向目标"
        or (nest and result == "loading") and (current.nest_phase == 2 and "等待产蛋奇波到齐"
            or current.event_started and "等待奇波产蛋" or "等待产蛋流程开始")
        or result == "loading" and "等待目标模型和交互加载" or "等待目标交互条件") end
end

return M
