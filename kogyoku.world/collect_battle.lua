-- collect_battle.lua
-- 大世界探索采集（kogyoku.world）统一进战处理模块：
-- 1. 支持两种进战策略（支持运行中热切换）：
--    - escape（默认 · 安全脱战）：不注入任何战斗伤害，立即远距传送脱战并继续收集，被拉进战点位放末尾复核 1 次；
--    - kill  （可选 · 极速清怪）：优先清理普通拉仇恨怪物（始终保护特殊奇波），单怪与整场均设不可重置硬超时，
--      超时、扫不到怪或清完未脱战时自动切远距传送脱战，并保留不可清理实体黑名单 60 秒防止反复死磕。
-- 2. 全模式统一接管（采集 / 收蛋 / 开箱 / 探索），杜绝进战卡死。

local actions = require("collect_actions")
local kibo_actions = require("collect_combat")
local placement = require("collect_placement")
local targets = require("targets")
local world = require("world")

local M = {}
local none = {}

local CFG = {
    scan_range = 65,
    fallback_range = 25,
    rescan_interval = 0.25,
    max_burst_hits = 12,
    no_damage_timeout = 1.5,
    phase_lock_timeout = 3.5,
    single_enemy_timeout = 3.5,
    total_clear_timeout = 6.0,
    mimic_no_damage_timeout = 3.0,
    mimic_single_enemy_timeout = 6.0,
    mimic_total_clear_timeout = 10.0,
    mimic_no_enemy_escape_timeout = 4.0,
    phase_lock_retry_interval = 0.2,
    no_enemy_escape_timeout = 1.5,
    post_kill_escape_timeout = 2.0,
    unattackable_ttl = 60.0,
    special_avoid_radius = 35,
    temp_avoid_radius = 28,
    temp_avoid_ttl = 30.0,
    escape_min_distance = 90,
    escape_fallback_distance = 100,
    escape_fallback_min_sep = 80,
    escape_settle_timeout = 3.5,
    escape_max_candidates = 6,
    escape_max_rounds = 3,
    transfer_arrival_range = 6,
    gather_resume_distance = 1,
    gather_timeout = 15,
    gather_ready_timeout = 2,
    gather_transfer_loading_timeout = 7,
    gather_terrain_timeout = 2,
    far_move_range = 120,
}

M.CFG = CFG

local function kibo_scene_of(scene)
    return scene and (scene.marker_scene or scene) or nil
end

local function distance_squared(a, b)
    local dx, dy, dz = a.x - b.x, (a.y or 0) - (b.y or 0), a.z - b.z
    return dx * dx + dy * dy + dz * dz
end

local function player_coords(scene, pos)
    local g = scene.g
    return {x = g.get(pos, "x"), y = g.get(pos, "y"), z = g.get(pos, "z")}
end

local function now_clock(state)
    return state and state.battle_clock or 0
end

local function normalize_strategy(raw)
    local s = tostring(raw or ""):lower()
    if s == "kill" then return "kill" end
    return "escape"
end

local function mimic_combat_active(state)
    return state ~= nil and type(state.mimic_combat) == "table"
end

function M.strategy(ctx, state)
    if mimic_combat_active(state) then return "kill" end
    local opts = state and state.mode and state.mode.options
    if opts and opts.battle_strategy_locked ~= nil then
        return normalize_strategy(opts.battle_strategy_locked)
    end
    if ctx and type(ctx.setting) == "function" then
        local v = ctx.setting("battle_strategy", nil)
        if v ~= nil and v ~= "" then return normalize_strategy(v) end
    end
    if opts and opts.battle_strategy ~= nil then
        return normalize_strategy(opts.battle_strategy)
    end
    return "escape"
end

function M.tick_clock(state, dt)
    if type(dt) == "number" and dt > 0 then
        state.battle_clock = (state.battle_clock or 0) + dt
    end
end

function M.release_escape(state)
    local esc = state and state.battle_escape
    if not state then return end
    state.battle_escape = nil
    if esc and esc.terrain and esc.terrain.release then
        pcall(esc.terrain.release)
    end
end

function M.reset(state)
    M.release_escape(state)
    state.battle_clear = nil
    state.mimic_combat = nil
    state.battle_unattackable = {}
    state.battle_rechecked = {}
    state.battle_clock = 0
    state.special_avoid_zones = {}
end

local function prune_avoid_zones(state)
    local zones = state and state.special_avoid_zones
    if not zones or #zones == 0 then return end
    local now = now_clock(state)
    local keep = 0
    for i = 1, #zones do
        local z = zones[i]
        if z.permanent or not z.expires_at or z.expires_at > now then
            keep = keep + 1
            zones[keep] = z
        end
    end
    for i = keep + 1, #zones do zones[i] = nil end
end

function M.in_avoid_zone(state, target)
    local zones = state and state.special_avoid_zones
    if not zones or #zones == 0 or not target or type(target.x) ~= "number" or type(target.z) ~= "number" then
        return false
    end
    local now = now_clock(state)
    for i = 1, #zones do
        local z = zones[i]
        if z.permanent or not z.expires_at or z.expires_at > now then
            local dx, dz = target.x - z.x, target.z - z.z
            if dx * dx + dz * dz <= z.r2 then return true end
        end
    end
    return false
end

function M.add_avoid_zone(state, member, permanent)
    if not member or type(member.x) ~= "number" or type(member.z) ~= "number" then return end
    state.special_avoid_zones = state.special_avoid_zones or {}
    prune_avoid_zones(state)
    local zones = state.special_avoid_zones
    local now = now_clock(state)
    local radius = permanent and CFG.special_avoid_radius or CFG.temp_avoid_radius
    local r2 = radius * radius
    local expires = permanent and nil or (now + CFG.temp_avoid_ttl)
    for i = 1, #zones do
        local z = zones[i]
        local dx, dz = z.x - member.x, z.z - member.z
        if dx * dx + dz * dz <= 25 then
            if permanent then
                z.permanent, z.expires_at, z.r2 = true, nil, math.max(z.r2, r2)
            elseif not z.permanent then
                z.expires_at = expires
            end
            return
        end
    end
    zones[#zones + 1] = {
        x = member.x,
        y = member.y or 0,
        z = member.z,
        r2 = r2,
        permanent = permanent == true,
        expires_at = expires,
    }
end

-- 当地图其他点位全部完成后，释放未到期的普通怪临时避让区，以便复核先前遇战推迟的点位。
-- 特殊奇波的永久避让区永远不会释放。
function M.release_temp_avoid_zones(state)
    local zones = state and state.special_avoid_zones
    if not zones or #zones == 0 then return false end
    local removed = false
    local keep = 0
    for i = 1, #zones do
        local z = zones[i]
        if z.permanent then
            keep = keep + 1
            zones[keep] = z
        else
            removed = true
        end
    end
    for i = keep + 1, #zones do zones[i] = nil end
    return removed
end

local function is_unattackable(state, eid)
    if not eid or not state.battle_unattackable then return false end
    local exp = state.battle_unattackable[eid]
    if not exp then return false end
    if now_clock(state) >= exp then
        state.battle_unattackable[eid] = nil
        return false
    end
    return true
end

local function mark_unattackable(state, eid)
    if not eid then return end
    state.battle_unattackable = state.battle_unattackable or {}
    state.battle_unattackable[eid] = now_clock(state) + CFG.unattackable_ttl
end

local function format_special_label(specials)
    local names = {}
    local limit = math.min(#specials, 3)
    for i = 1, limit do
        local sp = specials[i]
        local tag = sp.is_mythical and "神兽"
            or (sp.special_type and sp.special_type > 0 and targets.kibo_special_label
                and targets.kibo_special_label(sp.special_type))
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

local function pick_escape_gather_target(state, scene, deps, threats, excluded_ids, min_sep)
    if not (state.mode and state.mode.options and state.mode.options.gather) then return nil end
    local pos = world.player(scene)
    if not pos then return nil end
    local p = player_coords(scene, pos)
    local min_sep_sq = (min_sep or CFG.escape_min_distance) ^ 2
    local function search_pool(pool)
        local best_id, best_target, best_d2
        for id, target in pairs(pool) do
            if target.kind == "gather" and not state.attempted[id]
                and not (excluded_ids and excluded_ids[id])
                and deps.gather_allowed(state, target)
                and not M.in_avoid_zone(state, target)
                and far_from_threats(target, threats, min_sep_sq)
                and world.gather_available(scene, id) then
                local d2 = distance_squared(target, p)
                if d2 >= min_sep_sq and deps.closer(d2, id, best_d2, best_id) then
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

local function defer_or_skip_current(state, is_special)
    local current = state.current
    if not current then return nil, false end
    local id = current.id
    state.current = nil
    state.battle_rechecked = state.battle_rechecked or {}
    local is_gather = state.mode and state.mode.options and state.mode.options.gather
    if is_special then
        state.attempted[id] = true
        if is_gather then
            state.exhausted_buttons[id] = {permanent = true}
            state.retry_gathers[id] = nil
            state.gather_recheck[id] = nil
        end
        return id, false
    end
    if not state.battle_rechecked[id] and not current.was_recheck then
        state.battle_rechecked[id] = true
        state.attempted[id] = nil
        if is_gather then
            state.gather_moved[id] = nil
            state.retry_gathers[id] = nil
            if not state.gather_recheck[id] then
                state.gather_recheck[id] = true
                state.failed = (state.failed or 0) + 1
            end
        end
        return id, true
    end
    state.attempted[id] = true
    if is_gather then
        state.exhausted_buttons[id] = {permanent = true}
        state.retry_gathers[id] = nil
        state.gather_recheck[id] = nil
    end
    state.failed = (state.failed or 0) + 1
    return id, false
end

function M.start_escape(state, ctx, scene, deps, threats, reason_prefix, label, is_special)
    if mimic_combat_active(state) then
        local mc = state.mimic_combat
        state.mimic_combat = nil
        if mc.killed then
            state.attempted[mc.id] = true
            state.done = (state.done or 0) + 1
            if world.note_pickup then pcall(world.note_pickup, scene, mc.id, "mimic") end
            if state.current and state.current.id == mc.id then state.current = nil end
            if ctx and ctx.log then
                ctx.log(("自动收集 · 宝箱怪已清理（脱战兜底） · 点位 %s"):format(tostring(mc.id)))
            end
        elseif not is_special then
            state.attempted[mc.id] = true
            state.failed = (state.failed or 0) + 1
            if state.current and state.current.id == mc.id then state.current = nil end
        end
    end
    local deferred_id, will_recheck = defer_or_skip_current(state, is_special == true)
    deps.release_terrain(state)
    deps.release_attack(state)
    deps.release_nudge(state)
    local threat_list = {}
    for i = 1, #(threats or {}) do
        threat_list[#threat_list + 1] = threats[i]
        M.add_avoid_zone(state, threats[i], is_special == true)
    end
    if #threat_list == 0 then
        local pos = world.player(scene)
        if pos then
            local p = player_coords(scene, pos)
            threat_list[1] = p
            M.add_avoid_zone(state, p, is_special == true)
        end
    end
    state.battle_clear = nil
    if ctx and ctx.log then
        local prefix = reason_prefix or (is_special and "特殊奇波" or "遇战安全脱战")
        local suffix = label or ""
        if deferred_id then
            local act = will_recheck and "暂缓至末尾复核点位" or "跳过点位"
            ctx.log(("自动收集 · %s%s，%s %s"):format(prefix, suffix, act, tostring(deferred_id)))
        else
            ctx.log(("自动收集 · %s%s，远距传送脱战"):format(prefix, suffix))
        end
    end
    M.release_escape(state)
    state.battle_escape = {
        stage = "planning",
        threats = threat_list,
        label = label or "",
        reason_prefix = reason_prefix or (is_special and "特殊奇波" or "遇战安全脱战"),
        is_special = is_special == true,
        tried = {},
        attempts = 0,
        rounds = 0,
        search = {},
        elapsed = 0,
    }
end

local function step_escape_transfer_wait(state, scene, dt, deps, esc)
    esc.transfer_elapsed = (esc.transfer_elapsed or 0) + dt
    local finished = esc.transfer_complete and esc.transfer_complete() == true
    if not finished and esc.transfer_elapsed >= 0.4 then
        local pos = world.player(scene)
        if pos and esc.landing then
            local point = player_coords(scene, pos)
            local at_landing = distance_squared(point, esc.landing) <= CFG.transfer_arrival_range ^ 2
            local moved_away = esc.origin and distance_squared(point, esc.origin) >= CFG.gather_resume_distance ^ 2
            local in_progress = world.transfer_in_progress and world.transfer_in_progress(scene)
            if at_landing and in_progress ~= true and (moved_away or esc.transfer_elapsed >= 2) then
                finished = true
            end
        end
    end
    if not finished and esc.transfer_elapsed < CFG.gather_timeout then
        state.tick_in = 0
        deps.progress(state, esc.is_special and "避让特殊奇波，等待脱战传送完成" or "进战脱战中，等待远距传送完成")
        return true
    end
    local finished_cb = esc.transfer_complete
    esc.transfer_complete = nil
    if state.current and finished_cb and state.current.transfer_complete == finished_cb then
        state.current.transfer_complete, state.current.transfer_started, state.current.transfer_deadline = nil, nil, nil
        state.current.was_loading = nil
        state.current.loading_timeout = CFG.gather_transfer_loading_timeout
        state.current.gather_ready_deadline = (state.gather_time or 0) + CFG.gather_ready_timeout
        state.current.gather_loading_deadline = (state.gather_time or 0) + CFG.gather_transfer_loading_timeout
    end
    if not scene.in_battle then
        M.release_escape(state)
        state.tick_in = 0
        return false
    end
    esc.stage, esc.settle_elapsed = "settling", 0
    deps.progress(state, "已拉远脱战，等待战斗状态结束")
    return true
end

local function step_escape_candidate(state, scene, deps, esc, origin)
    local cand = esc.candidate
    local search = esc.search or {}
    esc.search = search
    local moved, transfer_complete_fn = false, nil
    search.on_move = function(plan, transfer_complete)
        moved = true
        transfer_complete_fn = transfer_complete
        esc.origin = origin
        esc.landing = plan and (plan.position or plan.anchor) or cand.target
        if state.gather_recheck and state.gather_recheck[cand.id] then
            state.gather_recheck[cand.id] = nil
            state.failed = math.max(0, (state.failed or 0) - 1)
        end
        state.attempted[cand.id] = true
        local next_cur = {
            id = cand.id, target = cand.target, elapsed = 0, retry_in = 0,
            in_place = false, phase = "arriving",
        }
        state.current = next_cur
        deps.begin_gather_arrival(state, next_cur, plan, origin, transfer_complete, true, true)
    end
    -- 脱战统一优先走原生传送，瞬间甩断野怪仇恨
    local move_plan, reason = actions.teleport(scene, cand.target, cand.id, search)
    if reason == "planning_landing" then
        state.tick_in = 0
        deps.progress(state, "脱战中，正在寻找远处安全采集点")
        return true
    end
    if move_plan then
        if not moved then search.on_move(move_plan) end
        esc.candidate, esc.search, esc.terrain_tried = nil, {}, nil
        if transfer_complete_fn then
            esc.stage, esc.transfer_complete, esc.transfer_elapsed = "transfer_wait", transfer_complete_fn, 0
            deps.progress(state, "脱战中，等待远距传送完成")
        else
            esc.stage, esc.settle_elapsed = "settling", 0
            deps.progress(state, "已拉远脱战，等待战斗状态结束")
        end
        return true
    end
    if reason == "unsafe_landing" and not esc.terrain_tried and actions.preload_terrain then
        local release, ready = actions.preload_terrain(scene, cand.target)
        if release then
            esc.terrain = {release = release, ready = ready, elapsed = 0, deadline = CFG.gather_terrain_timeout}
            esc.terrain_tried = true
            esc.search = {}
            state.tick_in = 0
            deps.progress(state, "脱战中，正在预加载远处安全地形")
            return true
        end
    end
    esc.tried[cand.id] = true
    esc.candidate, esc.search, esc.terrain_tried = nil, {}, nil
    esc.attempts = esc.attempts + 1
    state.tick_in = 0
    deps.progress(state, "脱战中，正在切换下一个安全脱战点")
    return true
end

function M.step_escape(state, ctx, scene, dt, deps)
    local esc = state.battle_escape
    if not esc then return false end
    esc.elapsed = (esc.elapsed or 0) + dt

    if esc.stage == "transfer_wait" then
        return step_escape_transfer_wait(state, scene, dt, deps, esc)
    end
    if not scene.in_battle then
        M.release_escape(state)
        state.tick_in = 0
        return false
    end
    if esc.stage == "settling" then
        esc.settle_elapsed = (esc.settle_elapsed or 0) + dt
        if esc.settle_elapsed >= CFG.escape_settle_timeout then
            if esc.rounds < CFG.escape_max_rounds then
                esc.rounds = esc.rounds + 1
                esc.stage, esc.settle_elapsed = "planning", 0
                esc.fallback_failed, esc.fallback_search = nil, nil
                local cur_pos = world.player(scene)
                if cur_pos then
                    esc.threats[#esc.threats + 1] = player_coords(scene, cur_pos)
                end
                state.tick_in = 0
                deps.progress(state, ("仍未脱战，正在尝试第 %d 次更远距离脱战"):format(esc.rounds + 1))
                return true
            end
            M.release_escape(state)
            return true
        end
        deps.progress(state, "已拉远脱战，等待战斗状态结束")
        return true
    end
    if esc.terrain then
        esc.terrain.elapsed = (esc.terrain.elapsed or 0) + dt
        if esc.terrain.ready and not esc.terrain.ready() and esc.terrain.elapsed < esc.terrain.deadline then
            state.tick_in = 0
            deps.progress(state, "脱战中，正在预加载安全地形")
            return true
        end
        if esc.terrain.release then pcall(esc.terrain.release) end
        esc.terrain = nil
    end

    local pos = world.player(scene)
    if not pos then
        deps.progress(state, "脱战中，等待角色位置")
        return true
    end
    local origin = player_coords(scene, pos)

    if not esc.candidate and esc.attempts < CFG.escape_max_candidates then
        local sep = CFG.escape_min_distance + (esc.rounds or 0) * 30
        esc.candidate = pick_escape_gather_target(state, scene, deps, esc.threats, esc.tried, sep)
        esc.search, esc.terrain_tried = {}, nil
    end
    if esc.candidate then
        return step_escape_candidate(state, scene, deps, esc, origin)
    end

    if not esc.fallback_failed and actions.escape_battle then
        local threat = esc.threats and esc.threats[#esc.threats] or origin
        local extra_dist = (esc.rounds or 0) * 30
        esc.fallback_search = esc.fallback_search or {
            use_teleport = true,
            escape_dist = CFG.escape_fallback_distance + extra_dist,
            min_sep = CFG.escape_fallback_min_sep + extra_dist * 0.7,
        }
        local transfer_complete_fn
        esc.fallback_search.on_move = function(plan, transfer_complete)
            esc.origin = origin
            esc.landing = plan and (plan.position or plan.anchor) or nil
            transfer_complete_fn = transfer_complete
        end
        local plan, reason = actions.escape_battle(scene, origin, threat, esc.fallback_search)
        if reason == "planning_landing" then
            state.tick_in = 0
            deps.progress(state, "脱战中，正在寻找远距安全落点")
            return true
        end
        if plan then
            esc.fallback_search = nil
            if transfer_complete_fn then
                esc.stage, esc.transfer_complete, esc.transfer_elapsed = "transfer_wait", transfer_complete_fn, 0
                deps.progress(state, "脱战中，等待远距传送完成")
            else
                esc.stage, esc.settle_elapsed = "settling", 0
                deps.progress(state, "已拉远脱战，等待战斗状态结束")
            end
            return true
        end
        if esc.fallback_search.use_teleport then
            esc.fallback_search = {
                use_teleport = false,
                escape_dist = CFG.escape_fallback_distance,
                min_sep = CFG.escape_fallback_min_sep * 0.6,
            }
            state.tick_in = 0
            return true
        end
        esc.fallback_failed = true
    end

    deps.progress(state, ("战斗中，已避让%s，等待脱战"):format(esc.label ~= "" and esc.label or esc.reason_prefix))
    return true
end

local function scan_enemies_safe(scene)
    if not (kibo_actions and type(kibo_actions.find_in_battle_enemies) == "function") then
        return {}, {}, {}
    end
    local ok, engaged, specials, killable = pcall(
        kibo_actions.find_in_battle_enemies,
        kibo_scene_of(scene), CFG.scan_range, CFG.fallback_range)
    if not ok then return {}, {}, {} end
    return engaged or {}, specials or {}, killable or {}
end

local function reset_clear_target(bc)
    bc.target = nil
    bc.target_since = nil
    bc.ever_damaged = nil
    bc.no_damage_since = nil
    bc.retry_at = nil
    bc.scan_in = 0
end

local function step_safe_escape_only(state, ctx, scene, deps)
    local engaged, specials = scan_enemies_safe(scene)
    if #specials > 0 then
        M.start_escape(state, ctx, scene, deps, specials, "特殊奇波", format_special_label(specials), true)
    else
        M.start_escape(state, ctx, scene, deps, engaged, "遇战安全脱战", "", false)
    end
    M.step_escape(state, ctx, scene, 0, deps)
    return true
end

function M.step_clear(state, ctx, scene, dt, deps)
    local mimic_active = mimic_combat_active(state)
    if M.strategy(ctx, state) ~= "kill" then
        return step_safe_escape_only(state, ctx, scene, deps)
    end

    local total_limit = mimic_active and CFG.mimic_total_clear_timeout or CFG.total_clear_timeout
    local single_limit = mimic_active and CFG.mimic_single_enemy_timeout or CFG.single_enemy_timeout
    local no_enemy_limit = mimic_active and CFG.mimic_no_enemy_escape_timeout or CFG.no_enemy_escape_timeout
    local no_damage_limit = mimic_active and CFG.mimic_no_damage_timeout or CFG.no_damage_timeout

    local bc = state.battle_clear
    if not bc then
        bc = {elapsed = 0, scan_in = 0, killed = 0, logged = false}
        state.battle_clear = bc
    end
    bc.elapsed = bc.elapsed + dt
    bc.scan_in = bc.scan_in - dt
    local kibo_scene = kibo_scene_of(scene)
    local g = scene.g

    -- 整场进战清怪硬超时：绝不拖成几十秒死磕
    if bc.elapsed >= total_limit then
        local engaged, specials = scan_enemies_safe(scene)
        if #specials > 0 then
            M.start_escape(state, ctx, scene, deps, specials, "特殊奇波", format_special_label(specials), true)
        else
            for i = 1, #engaged do mark_unattackable(state, engaged[i].entity_id) end
            M.start_escape(state, ctx, scene, deps, engaged, "清怪超时转脱战", "", false)
        end
        M.step_escape(state, ctx, scene, 0, deps)
        return true
    end

    if bc.target and bc.target.ap then
        local ok_hp, cur_hp = pcall(g.invoke, bc.target.ap, "get_TotalHp", none)
        if not ok_hp or type(cur_hp) ~= "number" or cur_hp <= 0 then
            bc.killed = bc.killed + 1
            if mimic_active then state.mimic_combat.killed = true end
            reset_clear_target(bc)
        end
    end

    if not bc.target or bc.scan_in <= 0 then
        bc.scan_in = CFG.rescan_interval
        local engaged, specials, killable = scan_enemies_safe(scene)
        if #specials > 0 then
            M.start_escape(state, ctx, scene, deps, specials, "特殊奇波", format_special_label(specials), true)
            M.step_escape(state, ctx, scene, 0, deps)
            return true
        end
        local avail, kept = {}, nil
        local prev_eid = bc.target and bc.target.entity_id
        for i = 1, #killable do
            local m = killable[i]
            if not is_unattackable(state, m.entity_id) then
                avail[#avail + 1] = m
                if prev_eid and m.entity_id == prev_eid then kept = m end
            end
        end
        if kept then
            bc.target = kept
            bc.no_enemy_since, bc.post_kill_since = nil, nil
        elseif #avail > 0 then
            bc.target = avail[1]
            bc.target_since = bc.elapsed
            bc.ever_damaged, bc.no_damage_since, bc.retry_at = nil, nil, nil
            bc.no_enemy_since, bc.post_kill_since = nil, nil
        else
            bc.target = nil
            if #engaged > 0 then
                M.start_escape(state, ctx, scene, deps, engaged, "无法清理战斗怪物", "", false)
                M.step_escape(state, ctx, scene, 0, deps)
                return true
            end
            -- 扫不到仇恨怪或清完怪仍卡在战斗态：限时自动触发远距脱战，杜绝永久卡死
            if bc.killed > 0 then
                bc.post_kill_since = bc.post_kill_since or bc.elapsed
                if bc.elapsed - bc.post_kill_since >= CFG.post_kill_escape_timeout then
                    M.start_escape(state, ctx, scene, deps, nil, "清怪后未脱战", "", false)
                    M.step_escape(state, ctx, scene, 0, deps)
                    return true
                end
                deps.progress(state, ("已清理 %d 只拉仇恨怪物，等待脱战"):format(bc.killed))
            else
                bc.no_enemy_since = bc.no_enemy_since or bc.elapsed
                if bc.elapsed - bc.no_enemy_since >= no_enemy_limit then
                    M.start_escape(state, ctx, scene, deps, nil, "未定位到仇恨怪", "", false)
                    M.step_escape(state, ctx, scene, 0, deps)
                    return true
                end
                deps.progress(state, mimic_active and "宝箱怪变身中，正在定位目标" or "战斗中，正在定位仇恨怪物")
            end
            return true
        end
    end

    local target_enemy = bc.target
    if not target_enemy then
        deps.progress(state, "战斗中，等待脱战")
        return true
    end

    bc.target_since = bc.target_since or bc.elapsed
    if bc.elapsed - bc.target_since >= single_limit then
        mark_unattackable(state, target_enemy.entity_id)
        reset_clear_target(bc)
        return true
    end

    if bc.retry_at and bc.elapsed < bc.retry_at then
        deps.progress(state, ("战斗中，【%s】锁血/转阶段，等待继续清理"):format(target_enemy.name or "怪物"))
        return true
    end
    bc.retry_at = nil

    if not bc.logged then
        bc.logged = true
        if ctx and ctx.log then
            ctx.log((mimic_active and "自动收集 · 正在清理宝箱怪【%s】" or "自动收集 · 进战自动清理【%s】"):format(target_enemy.name or "怪物"))
        end
    end

    local res = kibo_actions.burst_kill(kibo_scene, target_enemy, CFG.max_burst_hits, true, false)
    if res == "map_changed" then
        deps.stop(state, "地图已切换，自动收集已停止")
        return true
    elseif res == "protected" then
        M.start_escape(state, ctx, scene, deps, {target_enemy}, "特殊奇波", format_special_label({target_enemy}), true)
        M.step_escape(state, ctx, scene, 0, deps)
        return true
    elseif res == "killed" then
        bc.killed = bc.killed + 1
        if mimic_active then state.mimic_combat.killed = true end
        reset_clear_target(bc)
        deps.progress(state, mimic_active and "宝箱怪已击杀，等待脱战" or ("战斗中，已清理 %d 只怪物，等待脱战"):format(bc.killed))
        return true
    elseif res == "damaged" then
        bc.ever_damaged = true
        bc.no_damage_since = nil
        deps.progress(state, ("战斗中，正在清理【%s】"):format(target_enemy.name or "怪物"))
        return true
    elseif res == "waiting_text" then
        return true
    elseif res == "probing" then
        deps.progress(state, ("战斗中，正在准备清理【%s】"):format(target_enemy.name or "怪物"))
        return true
    else
        bc.no_damage_since = bc.no_damage_since or bc.elapsed
        local timeout = bc.ever_damaged and CFG.phase_lock_timeout or no_damage_limit
        if bc.ever_damaged then
            bc.retry_at = bc.elapsed + CFG.phase_lock_retry_interval
            deps.progress(state, ("战斗中，【%s】锁血/转阶段，等待继续清理"):format(target_enemy.name or "怪物"))
        else
            deps.progress(state, ("战斗中，尝试清理【%s】"):format(target_enemy.name or "怪物"))
        end
        if bc.elapsed - bc.no_damage_since >= timeout then
            mark_unattackable(state, target_enemy.entity_id)
            reset_clear_target(bc)
        end
        return true
    end
end

return M
