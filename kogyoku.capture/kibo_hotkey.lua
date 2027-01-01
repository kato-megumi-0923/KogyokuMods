local actions = require("kibo_actions")
local M = {}

local VK_RBUTTON, VK_SHIFT, VK_CONTROL, VK_MENU = 0x02, 0x10, 0x11, 0x12
local VK_LMENU, VK_RMENU = 0xA4, 0xA5
local none, str_arg, type_arg, object_arg = {}, {"System.String"}, {"System.Type"}, {"UnityEngine.Object"}
local no_damage_timeout, phase_lock_timeout, probing_timeout = 1.5, 12, 6
local pause_cancel_timeout = 15
local weaken_confirm_delay, max_weaken_confirm_retries = 0.45, 5
local weakened_ttl = 300
local message_duration = 5
local diag_log_interval = 1.5

function M.new()
    return {
        right_down = false,
        combo_down = false,
        clock = 0,
        active = nil,
        map_id = nil,
        weakened_bosses = {},
        message = nil,
        message_until = nil
    }
end

local function set_message(state, text, ttl)
    state.message = text
    state.message_until = text and ttl and (state.clock + ttl) or nil
end

function M.reset(state, scene)
    if not state then return end
    state.active = nil
    state.attack_map = nil
    state.map_id = nil
    state.right_down = false
    state.alt_down = false
    state.combo_down = false
    state.weakened_bosses = {}
    state.message, state.message_until = nil, nil
    state.budget_retry = nil
    state.wave_retry = nil
end

local function log_diag(state, ctx, text)
    if not ctx or not ctx.log then return end
    if state.diag_log_at and (state.clock - state.diag_log_at) < diag_log_interval then return end
    state.diag_log_at = state.clock
    ctx.log(text)
end

local function is_unity_alive(state, g, obj)
    if not obj then return false end
    state.unity_object = state.unity_object or g.find("UnityEngine", "Object")
    if not state.unity_object then return true end
    return g.invoke(state.unity_object, "op_Implicit", object_arg, obj) == true
end

local function is_focused(state, g)
    local ok, focused = pcall(function()
        state.application = state.application or g.find("UnityEngine", "Application")
        if not state.application then return true end
        return g.invoke(state.application, "get_isFocused", none) == true
    end)
    return ok and focused == true
end

local function is_typing(state, g)
    local ok, typing = pcall(function()
        state.event_system = state.event_system or g.find("UnityEngine.EventSystems", "EventSystem")
        if not state.event_system then return false end
        local current = g.invoke(state.event_system, "get_current", none)
        if not is_unity_alive(state, g, current) then return false end
        local selected = g.invoke(current, "get_currentSelectedGameObject", none)
        if not is_unity_alive(state, g, selected) then return false end
        if state.input_types == nil then
            state.input_types = {}
            for _, spec in ipairs({{"TMPro", "TMP_InputField"}, {"UnityEngine.UI", "InputField"}}) do
                local t = g.find(spec[1], spec[2])
                if t then state.input_types[#state.input_types + 1] = g.reflection_type(t) end
            end
        end
        for _, typ in ipairs(state.input_types) do
            local field = g.invoke(selected, "GetComponent", type_arg, typ)
            if is_unity_alive(state, g, field) and g.invoke(field, "get_isFocused", none) == true then
                return true
            end
        end
        return false
    end)
    return ok and typing == true
end

local function is_ui_open(scene)
    local g = scene.g
    scene.ui = scene.ui or g.find("Azur.Gameplay.UI", "UIManager")
    if not scene.ui then return false end
    local ok_top, is_top = pcall(g.invoke, scene.ui, "IsPageInStackTop", str_arg, "pageMainCity")
    if ok_top and is_top == false then return true, "pageMainCity_not_top" end
    local ok_tip, tip_open = pcall(g.invoke, scene.ui, "IsPageOpeningOrOpened", str_arg, "pageCommonTip")
    if ok_tip and tip_open == true then return true, "pageCommonTip_open" end
    return false
end

local function prune_weakened(state)
    for eid, rec in pairs(state.weakened_bosses) do
        if state.clock - (rec.at or 0) > weakened_ttl then
            state.weakened_bosses[eid] = nil
        end
    end
end

local function finish_summary(state, ctx, active)
    local parts = {}
    if active.killed > 0 then
        parts[#parts + 1] = ("已击杀 %d 只"):format(active.killed)
    end
    if #active.weakened > 0 then
        parts[#parts + 1] = ("【%s】已压至可星结血量（再按 Alt+右键 击杀）"):format(table.concat(active.weakened, "、"))
    end
    if #active.already_catchable > 0 then
        parts[#parts + 1] = ("【%s】已可星结（再按 Alt+右键 击杀）"):format(table.concat(active.already_catchable, "、"))
    end
    if #active.protected > 0 then
        parts[#parts + 1] = ("已保留特殊奇波 %d 只"):format(#active.protected)
    end
    if active.held and #active.held > 0 then
        parts[#parts + 1] = ("【%s】为防误杀已停手，尚未确认可星结"):format(table.concat(active.held, "、"))
    end
    if active.lost then
        parts[#parts + 1] = ("【%s】转阶段等待超时，未确认击杀"):format(table.concat(active.lost, "、"))
    end
    if #active.no_damage > 0 then
        parts[#parts + 1] = ("【%s】未受击（请靠近触发战斗后重试）"):format(table.concat(active.no_damage, "、"))
    end
    if active.wave_empty then
        parts[#parts + 1] = ("已重扫 %d 米，仍未发现存活的换波目标"):format(actions.kill_range)
    elseif #parts == 0 then
        parts[1] = ("附近 %d 米内没有可处理的怪物/奇波"):format(actions.kill_range)
    end
    local msg = "快捷击杀(Alt+右键) · " .. table.concat(parts, " · ")
    set_message(state, msg, message_duration)
    if ctx and ctx.log then
        if active.killed > 0 or #active.weakened > 0 or #active.no_damage > 0 or active.held or active.lost then
            ctx.log(msg)
        elseif #active.queue == 0 then
            local extra = ""
            if active.scan_stats then
                local st = active.scan_stats
                local rej = {}
                for reason, n in pairs(st.rejects or {}) do rej[#rej + 1] = reason .. "=" .. tostring(n) end
                table.sort(rej)
                extra = (" (units=%d, entities=%d, stale_belong=%d, rejects=[%s], samples=[%s])"):format(
                    st.world_units or 0, st.entity_monsters or 0, st.stale_belong or 0,
                    table.concat(rej, ","), table.concat(st.samples or {}, "; "))
            end
            log_diag(state, ctx, msg .. extra)
        end
    end
end

local function scan_hotkey(scene, resume)
    return actions.find_loaded_kibos_in_range(scene, actions.kill_range, nil, nil, resume, nil, true)
end

-- A BREAK can invalidate the old aliveProperty or temporarily hide the model.
-- Never select by name or proximity. A rebuilt entity must occupy the same
-- world group slot with the same config. Never transfer a confirmed kill.
local function find_next_phase(candidates, old)
    local replacement
    for _, m in ipairs(candidates) do
        if m.cfg_id == old.cfg_id and m.is_kibo ~= false then
            if m.entity_id == old.entity_id then return m end
            if old.is_boss and old.cfg_id and old.wmid and old.wmid > 0 and old.slot ~= nil and old.slot >= 0
                and m.wmid == old.wmid and m.slot == old.slot then
                replacement = m
            end
        end
    end
    return replacement
end

local function finish_kill(state, active, item)
    active.killed = active.killed + 1
    state.weakened_bosses[item.member.entity_id] = nil
    item.done = true
end

local function wait_for_phase(state, ctx, scene, active, item, reason)
    if actions.death_confirmed(scene, item.member) then return finish_kill(state, active, item) end
    local name = item.member.name or "奇波"
    if not item.phase_since then
        item.phase_since = state.clock
        item.confirm_until, item.held = nil, nil
        ctx.log(("快捷击杀(Alt+右键) · 【%s】%s，等待转阶段"):format(name, reason))
    end
    local m = item.member
    if not m.is_boss and item.mode == "kill" and m.in_battle then
        item.awaiting = actions.damage_snapshot(scene.g, m)
    end
    set_message(state, ("快捷击杀(Alt+右键) · 等待【%s】转阶段或确认死亡"):format(name))
end

-- The second press is already confirmed for this entity. A short loss of
-- catch eligibility or damage response must not consume that press. Use one
-- timeout even when the game alternates between several waiting states.
local function wait_for_finish(state, ctx, active, item, hp, reason)
    local name = item.member.name or "Boss"
    if not item.finish_since then
        item.finish_since = state.clock
        ctx.log(("快捷击杀(Alt+右键) · 【%s】等待自动补击 · HP %.0f · %s"):format(name, hp, reason))
    end
    local elapsed = state.clock - item.finish_since
    if elapsed >= (item.engaged and actions.boss_wait_timeout or phase_lock_timeout) then
        active.lost = active.lost or {}
        active.lost[#active.lost + 1] = name
        item.done = true
        return
    end
    if elapsed >= 0.25 then item.retry_at = state.clock + 0.05 end
    set_message(state, ("快捷击杀(Alt+右键) · 【%s】等待自动补击（%.1f 秒），无需再按"):format(name, elapsed))
end

-- Templates describe the species. A challenge can reuse the same Boss
-- with catching disabled. Re-evaluate on every press and every new phase.
local function catch_mode(scene, m, allowed, confirmed)
    if m.is_kibo == false then return "kill" end
    if allowed == false then return "kill", nil, "场景禁止星结" end
    local reject = actions.check_catch_reject(scene, m.data)
    if reject == actions.catch_reject_mythical_limit then
        return "kill", reject, "目标不可星结或次数已用尽"
    end
    if reject == actions.catch_reject_none then
        if m.is_boss or confirmed then return "ready", reject end
    elseif reject == actions.catch_reject_hp_above or m.is_boss or confirmed or m.catch_ratio then
        return "weaken", reject
    end
    return "kill", reject
end

local function wait_for_damage(state, active, item)
    local m = item.member
    item.probing_since = nil
    item.no_damage_since = item.no_damage_since or state.clock
    local timeout = m.is_boss and actions.boss_wait_timeout or (item.ever_damaged and phase_lock_timeout or no_damage_timeout)
    if item.ever_damaged or m.is_boss then
        if not item.recovery then item.retry_at = actions.phase_retry_at(state.clock, item.no_damage_since) end
        local reason = item.ever_damaged and "转阶段/锁血中，等待解除后" or "等待出场或解除无敌后"
        set_message(state, ("快捷击杀(Alt+右键) · 【%s】%s继续%s"):format(
            m.name or "奇波", reason, item.mode == "weaken" and "压血" or "击杀"))
    end
    if state.clock - item.no_damage_since >= timeout then
        active.no_damage[#active.no_damage + 1] = m.name or "奇波"
        item.done = true
    end
end

-- The scanner already verified this live, bound, fighting slot. Reconcile
-- its prediction immediately without touching the managed damage records.
local function reconcile_damage(state, ctx, item)
    local m = item.member
    m.stale_damage = m.hp - m.pending_total
    if not item.recovery then
        item.recovery = {low = m.hp, progress_at = state.clock}
        ctx.log(("快捷击杀(Alt+右键) · 【%s】预测血量不一致，按实际血量补击 · eid=%s · 预测 %.0f · 实际 %.0f"):format(
            m.name, tostring(m.entity_id), m.pending_total, m.hp))
    end
end

local function step_item(state, ctx, scene, active, item, hits, deadline, phase_scan)
    if item.retry_at and state.clock < item.retry_at then
        return
    end
    item.retry_at = nil

    local m = item.member
    local g = scene.g
    if m.is_kibo ~= false and actions.death_confirmed(scene, m) then
        return finish_kill(state, active, item)
    end
    if m.is_boss then
        local switching, resumed = actions.boss_transition(scene, m, item, state.clock)
        if switching then
            item.recheck_after_intro = true
            set_message(state, ("快捷击杀(Alt+右键) · 等待【%s】出场或转阶段"):format(m.name or "Boss"))
            return
        elseif resumed then
            item.no_damage_since, item.probing_since, item.finish_since = nil, nil, nil
            if item.phase_since then item.phase_since = state.clock end
        end
    end
    if item.phase_since then
        if state.clock - item.phase_since >= phase_lock_timeout then
            active.lost = active.lost or {}
            active.lost[#active.lost + 1] = m.name or "Boss"
            item.done = true
            return
        end
        if item.awaiting and actions.damage_unchanged(g, m, item.awaiting) then return end
        -- A press already refreshed the roster. Between presses a single
        -- resume scan also reads every live sibling in the same world group.
        local live = m
        if active.recheck_range or not m.pending_total then
            if not phase_scan.list then
                phase_scan.list = scan_hotkey(scene, m)
                phase_scan.wmid = m.wmid
            elseif not m.wmid or m.wmid ~= phase_scan.wmid or (not item.awaiting and not m.pending_total) then
                return
            end
            live = find_next_phase(phase_scan.list, m)
        end
        if not live then return end
        if item.confirmed_kill and live.entity_id ~= m.entity_id then
            item.mode, item.confirmed_kill, item.finish_since = "weaken", nil, nil
        end
        item.awaiting = nil
        live.pending_recovery = m.pending_recovery
        live.pressed_at, live.weaken_logged = m.pressed_at, m.weaken_logged
        item.member, m = live, live
    end
    -- The variant may become visible after the hotkey queued this Boss.
    if actions.is_protected_special(g, m) then
        state.weakened_bosses[m.entity_id] = nil
        active.protected[#active.protected + 1] = m.name or "特殊奇波"
        item.done = true
        return
    end
    if m.pending_total and not m.stale_damage and item.mode == "kill" then
        reconcile_damage(state, ctx, item)
    elseif not m.pending_total then
        item.recovery = nil
    end
    local ok_hp, cur_hp, actual_hp = pcall(actions.kill_hp, g, m)
    if not ok_hp or type(cur_hp) ~= "number" or cur_hp <= 0 then
        if m.is_kibo ~= false then
            return wait_for_phase(state, ctx, scene, active, item, cur_hp == 0 and "血量归零" or "血量暂不可读")
        end
        if ok_hp and type(cur_hp) == "number" then return finish_kill(state, active, item) end
        item.done = true
        return
    end

    if active.recheck_range and m.d2 then
        local in_range = actions.still_in_kill_range(scene, m)
        if not in_range then
            if item.mode == "weaken" or (m.is_kibo ~= false and m.is_boss) then
                return wait_for_phase(state, ctx, scene, active, item, in_range == false and "暂时超出范围" or "位置暂不可读")
            end
            item.done = true
            return
        end
    end
    -- A scene may temporarily disable catching during the opening cinematic.
    if item.recheck_after_intro then
        item.recheck_after_intro = nil
        if item.mode == "kill" and not item.phase_since and not item.confirmed_kill then
            local mode = catch_mode(scene, m, actions.catch_allowed(scene), false)
            if mode ~= "kill" then item.mode = "weaken" end
        end
    end
    if item.phase_since then
        local mode, reject, restriction = catch_mode(scene, m, actions.catch_allowed(scene), item.confirmed_kill)
        if restriction then
            item.mode, item.confirmed_kill, item.finish_since = "kill", nil, nil
        elseif not item.confirmed_kill and mode ~= "kill" then
            item.mode = "weaken"
        end
        if item.mode == "weaken" and reject ~= actions.catch_reject_none and reject ~= actions.catch_reject_hp_above then
            return
        end
        if not m.stale_damage then
            ctx.log(("快捷击杀(Alt+右键) · 【%s】转阶段结束，等待 %.2f 秒，血量 %.0f/%.0f"):format(
                m.name or "Boss", state.clock - item.phase_since, cur_hp, m.max_hp or 0))
        end
        item.phase_since, item.no_damage_since, item.probing_since = nil, nil, nil
        item.ever_damaged = true
    end

    if item.confirmed_kill then
        local reject = actions.check_catch_reject(scene, m.data)
        -- A reset can update HP before the catch flag. Revoke the previous
        -- confirmation on recovery, but wait through a transient rejection.
        if cur_hp > item.confirmed_hp then
            item.mode, item.confirmed_kill, item.ever_damaged = "weaken", nil, nil
            item.no_damage_since, item.probing_since, item.finish_since = nil, nil, nil
        elseif reject ~= actions.catch_reject_none then
            return wait_for_finish(state, ctx, active, item, cur_hp, "星结状态 " .. tostring(reject))
        end
    end

    if item.mode == "weaken" then
        local reject = actions.check_catch_reject(scene, m.data)
        -- Wait briefly after local catchable HP is reached so any server HP rollback is detected
        -- and re-weakened automatically (never stopping while Boss still says 血量过高，无法星结).
        if item.confirm_until then
            if state.clock < item.confirm_until then
                set_message(state, ("快捷击杀(Alt+右键) · 正在确认【%s】可星结血量..."):format(m.name or "Boss"))
                return
            end
            item.confirm_until = nil
            if reject == actions.catch_reject_none then
                state.weakened_bosses[m.entity_id] = {name = m.name, cfg_id = m.cfg_id, map_id = scene.map_id, at = state.clock}
                active.weakened[#active.weakened + 1] = m.name or "Boss"
                local pct = m.max_hp and m.max_hp > 0 and (cur_hp * 100 / m.max_hp) or 0
                ctx.log(("快捷击杀(Alt+右键) · 【%s】已压至可星结血量(%.1f%%, rej=%s)，再次按 Alt+右键 击杀 · 零伤 %d 次 · 飘字及分帧等待 %.0f ms"):format(
                    m.name or "Boss", pct, tostring(reject), m.zero_hits or 0, (m.text_wait or 0) * 1000))
                item.done = true
                return
            end
            if item.held or (item.confirm_retries or 0) >= max_weaken_confirm_retries then
                state.weakened_bosses[m.entity_id] = nil
                active.held = active.held or {}
                active.held[#active.held + 1] = m.name or "Boss"
                item.done = true
                return
            end
            item.confirm_retries = (item.confirm_retries or 0) + 1
            item.gentle = true
        elseif reject == actions.catch_reject_none then
            if actions.flush_battle_info then actions.flush_battle_info(scene) end
            item.confirm_until = state.clock + weaken_confirm_delay
            set_message(state, ("快捷击杀(Alt+右键) · 正在确认【%s】可星结血量..."):format(m.name or "Boss"))
            return
        end
        local wres = actions.weaken_for_catch(scene, m, item.gentle, ctx.log, deadline, hits)
        if wres == "map_changed" then
            M.reset(state, scene)
            return
        elseif wres == "ready" or wres == "unsafe" then
            -- A hit can exhaust a bar within this batch. Do not latch an
            -- unsafe stop if the next frame already shows the new bar.
            if wres == "unsafe" then
                local ok, after = pcall(g.invoke, m.ap, "get_TotalHp", none)
                if not ok or type(after) ~= "number" or after <= 0 then
                    return wait_for_phase(state, ctx, scene, active, item, "受击后血量暂不可用")
                end
                if (item.ever_damaged or after < cur_hp) and m.max_hp
                    and after > m.max_hp * math.max(0.12, m.catch_ratio or 0)
                    and actions.check_catch_reject(scene, m.data) ~= actions.catch_reject_hp_above then
                    return wait_for_phase(state, ctx, scene, active, item, "星结状态变化")
                end
            end
            item.held = wres == "unsafe"
            if actions.flush_battle_info then actions.flush_battle_info(scene) end
            item.confirm_until = state.clock + weaken_confirm_delay
            set_message(state, ("快捷击杀(Alt+右键) · 正在确认【%s】可星结血量..."):format(m.name or "Boss"))
            return
        elseif wres == "weakened" then
            item.ever_damaged = true
            item.no_damage_since = nil
            item.probing_since = nil
            set_message(state, ("快捷击杀(Alt+右键) · 正在将【%s】压至可星结血量，确认可星结后会停手"):format(m.name or "Boss"))
            return
        elseif wres == "waiting_text" then
            return
        elseif wres == "probing" then
            item.probing_since = item.probing_since or state.clock
            set_message(state, ("快捷击杀(Alt+右键) · 正在加载角色技能，准备压血【%s】"):format(m.name or "Boss"))
            if state.clock - item.probing_since >= probing_timeout then
                active.no_damage[#active.no_damage + 1] = m.name or "Boss"
                item.done = true
            end
            return
        else
            return wait_for_damage(state, active, item)
        end
    end

    -- With a frozen prediction, damage can arrive between updates instead
    -- of during InjectElement. Count progress only at a new low, so a
    -- rollback to the same HP cannot indefinitely renew the timeout.
    local recovery = item.recovery
    if recovery and actual_hp then
        if actual_hp < recovery.low then
            recovery.low, recovery.progress_at = actual_hp, state.clock
            item.no_damage_since, item.probing_since = nil, nil
        elseif state.clock - recovery.progress_at >= phase_lock_timeout then
            active.no_damage[#active.no_damage + 1] = m.name
            item.done = true
            return
        end
    end
    local res = actions.burst_kill(scene, m, hits, true, m.is_kibo == false, ctx.log, deadline)
    if item.finish_since and (res == "damaged" or res == "pending_death" or res == "killed") then
        ctx.log(("快捷击杀(Alt+右键) · 【%s】已自动恢复伤害 · 等待 %.2f 秒"):format(
            m.name or "Boss", state.clock - item.finish_since))
        item.finish_since = nil
    end
    if res == "map_changed" then
        M.reset(state, scene)
        return
    elseif res == "pending_death" then
        return wait_for_phase(state, ctx, scene, active, item, "血量耗尽，死亡尚未同步")
    elseif res == "killed" then
        return finish_kill(state, active, item)
    elseif res == "protected" then
        active.protected[#active.protected + 1] = m.name or "特殊奇波"
        item.done = true
        return
    elseif res == "damaged" then
        item.ever_damaged = true
        item.no_damage_since = nil
        item.probing_since = nil
        set_message(state, ("快捷击杀(Alt+右键) · 正在击杀【%s】"):format(m.name or "奇波"))
        return
    elseif item.confirmed_kill then
        return wait_for_finish(state, ctx, active, item, cur_hp, tostring(res))
    elseif res == "waiting_sync" then
        item.awaiting, item.phase_since = m.pending_recovery, state.clock
        set_message(state, ("快捷击杀(Alt+右键) · 正在补击【%s】"):format(m.name or "奇波"))
        return
    elseif res == "waiting_text" then
        return
    elseif res == "probing" then
        item.probing_since = item.probing_since or state.clock
        set_message(state, ("快捷击杀(Alt+右键) · 正在加载角色技能，准备击杀【%s】"):format(m.name or "怪物"))
        if state.clock - item.probing_since >= probing_timeout then
            active.no_damage[#active.no_damage + 1] = m.name or "怪物"
            item.done = true
        end
        return
    else
        return wait_for_damage(state, active, item)
    end
end

local function step_active(state, ctx, scene, started)
    local active = state.active
    local phase_scan = {}
    actions.combat_batch(scene, active, active.queue, function(item, hits, deadline)
        if not item.done then step_item(state, ctx, scene, active, item, hits, deadline, phase_scan) end
        return state.active == active
    end, started)
    if state.active ~= active then return end
    local pending = {}
    for _, item in ipairs(active.queue) do
        if not item.done then pending[#pending + 1] = item end
    end
    if #pending == 0 then
        finish_summary(state, ctx, active)
        state.active = nil
    else
        active.queue = pending
        active.recheck_range = true
    end
end

local function on_hotkey(state, ctx, scene, retry)
    state.wave_retry = nil
    -- A press always reads the current wave, even while older entities
    -- are waiting for death sync. Carry the outstanding batch for a matching
    -- live slot, so repeated presses cannot duplicate unacknowledged hits.
    local previous = state.active
    local ongoing = {}
    if previous then
        for _, item in ipairs(previous.queue) do
            if item.awaiting or item.recovery or item.mode == "weaken" or item.confirmed_kill
                or (item.member.is_boss and item.phase_since) then
                ongoing[item.member.entity_id] = item
            end
        end
    end
    prune_weakened(state)
    local pressed_at = actions.combat_time(scene)
    local kibos, scan_stats = scan_hotkey(scene)
    local queue, already_catchable, protected = {}, {}, {}
    local allowed = actions.catch_allowed(scene)

    for _, m in ipairs(kibos) do
        m.pressed_at = pressed_at
        local is_kibo = m.is_kibo ~= false
        local item = ongoing[m.entity_id]
        ongoing[m.entity_id] = nil
        if actions.is_protected_special(scene.g, m) then
            state.weakened_bosses[m.entity_id] = nil
            protected[#protected + 1] = m.name or "特殊奇波"
        elseif m.pending_total and item and (item.awaiting or item.recovery)
            and item.member.cfg_id == m.cfg_id and item.member.wmid == m.wmid and item.member.slot == m.slot then
            m.pending_recovery = item.member.pending_recovery
            item.member = m
            queue[#queue + 1] = item
        elseif not is_kibo then
            queue[#queue + 1] = {member = m, mode = "kill"}
        else
            local rec = state.weakened_bosses[m.entity_id]
            local confirmed = rec and rec.map_id == scene.map_id and rec.cfg_id == m.cfg_id and rec.name == m.name
            state.weakened_bosses[m.entity_id] = nil
            local mode, reject, restriction = catch_mode(scene, m, allowed, confirmed)
            if restriction then
                if m.is_boss then
                    ctx.log(("快捷击杀(Alt+右键) · 【%s】%s，直接击杀 · 地图 %s"):format(
                        m.name or "Boss", restriction, tostring(scene.map_id)))
                end
                queue[#queue + 1] = {member = m, mode = "kill"}
            elseif item and (item.mode == "weaken" or item.confirmed_kill)
                and item.member.cfg_id == m.cfg_id and item.member.name == m.name
                and item.member.is_kibo == m.is_kibo then
                -- A press during weakening cannot queue an execution.
                item.member, item.retry_at, item.phase_since = m, nil, nil
                queue[#queue + 1] = item
            elseif mode == "weaken" then
                if reject ~= actions.catch_reject_hp_above then
                    ctx.log(("快捷击杀(Alt+右键) · 【%s】星结状态待确认 · 地图 %s · 场景允许 %s · 拒绝码 %s"):format(
                        m.name or "Boss", tostring(scene.map_id), tostring(allowed), tostring(reject)))
                end
                queue[#queue + 1] = {member = m, mode = "weaken"}
            elseif mode == "ready" then
                if confirmed and not retry then
                    ctx.log(("快捷击杀(Alt+右键) · 二次按键确认击杀【%s】 · HP %.0f"):format(m.name or "Boss", m.hp))
                    queue[#queue + 1] = {member = m, mode = "kill", confirmed_kill = true, confirmed_hp = m.hp}
                else
                    state.weakened_bosses[m.entity_id] = {name = m.name, cfg_id = m.cfg_id, map_id = scene.map_id, at = state.clock}
                    already_catchable[#already_catchable + 1] = m.name or "Boss"
                end
            else
                queue[#queue + 1] = {member = m, mode = "kill"}
            end
        end
    end

    if previous then
        -- A missing Boss can still be between bars. Keep its bounded
        -- recovery only if the slot hasn't already acquired a new entity.
        for _, item in pairs(ongoing) do
            local old = item.member
            if not item.awaiting and not item.recovery and item.phase_since and not actions.death_confirmed(scene, old) then
                local replaced = false
                for _, m in ipairs(kibos) do
                    if old.wmid and old.slot ~= nil and old.wmid == m.wmid and old.slot == m.slot then
                        replaced = true
                        break
                    end
                end
                if not replaced then queue[#queue + 1] = item end
            end
        end
        ctx.log(("快捷击杀(Alt+右键) · 已重新扫描 %d 米 · 当前目标 %d · 待处理 %d"):format(
            actions.kill_range, #kibos, #queue))
    end
    local active = {
        queue = queue,
        killed = 0,
        weakened = {},
        already_catchable = already_catchable,
        protected = protected,
        no_damage = {},
        scan_stats = scan_stats
    }
    if #queue == 0 then
        state.active = nil
        -- During a wave change only corpses with stale EnemyUnits may be
        -- visible. Watch for roster changes; expiry only cancels the watch.
        -- A delayed scan cannot authorize a Boss execution.
        if #kibos == 0 and (retry or (scan_stats and (scan_stats.stale_belong or 0) > 0
            and scan_stats.rejects and (scan_stats.rejects.hp or 0) > 0)) then
            retry = retry or {map_id = scene.map_id, expires = state.clock + 1}
            retry.revision = actions.wave_revision(scene)
            retry.empty = active
            state.wave_retry = retry
            set_message(state, "快捷击杀(Alt+右键) · 正在等待换波，自动重新扫描", 1)
            return
        end
        finish_summary(state, ctx, active)
        return
    end
    state.active = active
    state.map_id = scene.map_id
    -- The entire queue can finish in step_active, before main sees active.
    state.attack_map = scene.map_id
    step_active(state, ctx, scene, pressed_at)
end

function M.update(state, ctx, scene, dt, busy, enabled)
    if not state then return end
    -- A cinematic can hide the HUD for longer than a damage or phase timeout.
    -- Keep the wall-time cancellation bound separate from the combat clock.
    local pause_boss = false
    if state.active and scene and (scene.mode == "story" or scene.mode == "hidden") then
        for _, item in ipairs(state.active.queue) do
            if item.member.is_boss then
                pause_boss = true
                item.recheck_after_intro = true
            end
        end
    end
    state.clock = (state.clock or 0) + (pause_boss and 0 or (dt or 0))
    if state.message_until and state.clock >= state.message_until then
        state.message, state.message_until = nil, nil
    end

    if enabled == nil then
        enabled = not ctx.setting or ctx.setting("kibo_alt_kill", true) == true
    end

    local alt_down = false
    if ctx.key_down then
        alt_down = ctx.key_down(VK_MENU) == true or ctx.key_down(VK_LMENU) == true or ctx.key_down(VK_RMENU) == true
    end
    local right_down = ctx.key_down and ctx.key_down(VK_RBUTTON) == true or false
    local combo_down = alt_down and right_down

    if not enabled then
        state.wave_retry = nil
        if state.active then
            state.active = nil
            state.map_id = nil
            set_message(state, nil)
        end
        state.right_down = right_down
        state.combo_down = combo_down
        return
    end

    local in_world = ctx.world_ready() and scene and scene.map_id and scene.map_id > 0
    local world_ok = in_world and scene.mode == "world"
    if state.active then
        local in_same_map = in_world and (not state.map_id or scene.map_id == state.map_id)
        if not in_same_map or scene.mode == "map" then
            state.active = nil
            state.map_id = nil
            set_message(state, nil)
        elseif not world_ok then
            -- Boss phase-transition animations/cutscenes may temporarily hide pageMainCity;
            -- pause briefly instead of cancelling so killing resumes automatically right after.
            state.active.paused_for = (state.active.paused_for or 0) + (dt or 0)
            local limit = pause_boss and 2 * actions.boss_wait_timeout or pause_cancel_timeout
            if state.active.paused_for >= limit then
                state.active = nil
                state.map_id = nil
                set_message(state, nil)
            end
        else
            state.active.paused_for = nil
        end
    end

    if alt_down and not state.alt_down and not right_down and not state.active and world_ok
        and not busy and not ctx.key_down(VK_CONTROL) and is_focused(state, scene.g)
        and not is_ui_open(scene) and not is_typing(state, scene.g) then
        pcall(actions.prepare_party, scene)
    end
    state.alt_down = alt_down
    local triggered = combo_down and not state.combo_down
    state.right_down = right_down
    state.combo_down = combo_down

    if triggered and ctx.key_down then
        state.wave_retry = nil
        local ctrl_down = ctx.key_down(VK_CONTROL) == true
        if ctrl_down then
            -- Ignore Ctrl+Alt+RightClick.
        elseif not world_ok then
            log_diag(state, ctx, ("快捷击杀(Alt+右键) · 未触发(非世界界面: ready=%s, map=%s, mode=%s)"):format(
                tostring(ctx.world_ready()), tostring(scene and scene.map_id), tostring(scene and scene.mode)))
        else
            local ui_blocked, ui_reason = is_ui_open(scene)
            if ui_blocked then
                log_diag(state, ctx, ("快捷击杀(Alt+右键) · 未触发(UI遮挡: %s)"):format(tostring(ui_reason)))
            elseif not is_focused(state, scene.g) then
                log_diag(state, ctx, "快捷击杀(Alt+右键) · 未触发(游戏窗口未聚焦)")
            elseif is_typing(state, scene.g) then
                log_diag(state, ctx, "快捷击杀(Alt+右键) · 未触发(输入框输入中)")
            else
                on_hotkey(state, ctx, scene)
                return
            end
        end
    end

    local retry = state.wave_retry
    if retry then
        if not world_ok or scene.map_id ~= retry.map_id
            or is_ui_open(scene) or not is_focused(state, scene.g) or is_typing(state, scene.g) then
            state.wave_retry = nil
            set_message(state, nil)
        elseif state.clock >= retry.expires then
            state.wave_retry = nil
            retry.empty.wave_empty = true
            finish_summary(state, ctx, retry.empty)
        elseif not retry.revision or actions.wave_revision(scene) ~= retry.revision then
            on_hotkey(state, ctx, scene, retry)
        end
    elseif state.active and world_ok then
        step_active(state, ctx, scene)
    end
end

return M
