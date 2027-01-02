-- 一键刷怪的双图轮次。只保存点位编号和时间，每次选点仍使用当前地图的扫描结果。
local M = {}
local REFRESH, RECHECK, RETRY = 600, 5, 30
local names = {[100] = "新芽山谷", [101] = "弗利斯城邦"}

local function log(ctx, text)
    if ctx and ctx.log then ctx.log("一键刷怪 · " .. text) end
end

local function map_data(r, map)
    if not r.maps[map] then
        r.maps[map] = {order = {}, points = {}, soft = {}, hard = {}}
    end
    return r.maps[map]
end

function M.reset(state)
    state.round_complete = false
    state.grind_round = {number = 1, maps = {}, visited = {}, empty_confirmed = {}, checked = {}, empty = 0, count = 0, now = 0}
    local data = map_data(state.grind_round, state.map_id)
    data.soft, data.hard = state.cooldowns, state.hard_cooldowns
end

-- 宿主给出 Unix 秒，包含加载和暂停耗时。旧宿主没有 now 时使用刷怪时钟。
function M.tick(state, ctx)
    local r = state.grind_round
    r.now = ctx.now and ctx.now() or state.clock
    if not state.options.dual_map and not state.dual_switch and r.enabled then
        M.reset(state)
        state.waiting_respawn = false
        return
    end
    r.enabled = (state.options.dual_map or state.dual_switch ~= nil) and names[state.map_id] ~= nil
        and type(state.options.transfer_world) == "function"
end

local function next_round(r)
    r.number = r.number + 1
    r.first, r.until_at, r.poll_at, r.check_at, r.check_gen = nil, nil, nil, nil, nil
    r.empty, r.visited, r.empty_confirmed, r.checked, r.poll_gen, r.has_known_due = 0, {}, {}, {}, nil, nil
end

-- 只有真实结算才能取消空图确认。元素兜底的击杀不改变指定系列的路线和计时。
function M.credit(state, id, killed)
    local r = state.grind_round
    if not r or not r.enabled or state.hybrid_fallback then return end
    if r.until_at then next_round(r) end
    r.empty, r.empty_confirmed, r.check_at, r.check_gen = 0, {}, nil, nil
    if not killed then return end
    r.first = r.first or r.now
    if not id then return end
    local data = map_data(r, state.map_id)
    local point = data.points[id]
    if not point then
        point = {id = id}
        data.points[id] = point
        data.order[#data.order + 1] = point
        r.count = r.count + 1
        r.origin = r.origin or state.map_id
    end
    if point.round ~= r.number then
        point.round, point.killed_at, point.due = r.number, r.now, r.now + REFRESH
    end
end

function M.kill(state, id, server_due)
    state.killed = state.killed + 1
    state.consecutive_load_stalls = 0
    M.credit(state, id, true)
    local respawn = state.options and state.options.respawn
    if id and respawn and respawn.on_kill and not state.hybrid_fallback then
        respawn.on_kill(state.map_id, id, server_due)
    end
end

function M.replaying(state)
    local r = state.grind_round
    return r and r.enabled and not state.hybrid_fallback and r.count > 0
        and (r.number > 1 or r.until_at ~= nil)
end

-- 每 12 组重扫可能把已经处理完的点位重新放回列表。记录本次访问已处理的组，
-- 新的同步结果可覆盖静态空点；真正清完的旧组留到下一轮，避免长路线一直绕回头。
function M.finished(state, cur)
    local r = state.grind_round
    if not r.enabled or state.hybrid_fallback or r.until_at then return end
    local point = map_data(r, state.map_id).points[cur.id]
    if point and point.round == r.number then point.done = r.number end
    r.checked[cur.id] = true
end

function M.available(state, id)
    local r = state.grind_round
    if not r or not r.enabled or state.hybrid_fallback or r.until_at then return true end
    local point = map_data(r, state.map_id).points[id]
    return not point or point.done ~= r.number
end

-- 时间只用于预计刷新，已同步的活怪优先。旧点位未同步时，不能仅凭静态表提前飞过去。
function M.allow_static(state, id)
    local r = state.grind_round
    if not r or not r.enabled or state.hybrid_fallback then return true end
    if r.until_at or r.checked[id] then return false end
    local point = map_data(r, state.map_id).points[id]
    return not point or (point.due <= r.now and point.round ~= r.number)
end

function M.pick(state, scene, on_cooldown, unconfirmed)
    if not M.replaying(state) then return end
    local r = state.grind_round
    local targets = scene.kibo_targets or {}
    for _, point in ipairs(map_data(r, scene.map_id).order) do
        local entry = targets[point.id]
        if entry and entry.has_kill and M.available(state, point.id)
            and (entry.no_server_data == true) == (unconfirmed == true)
            and (not unconfirmed or M.allow_static(state, point.id)) and not on_cooldown(state, point.id) then
            return entry
        end
    end
end

local function rescan(state, scene, actions)
    state.await_scan = scene.kibo_scan_generation or 0
    scene.kibo_targets, scene.kibo_nearby = nil, nil
    actions.begin_scan(scene)
end

local function queue_switch(state, target, progress, returning)
    local label = returning and "返回路线起点" or "双图刷新确认"
    local text = ("%s · 前往%s"):format(label, names[target])
    state.dual_switch = {from = state.map_id, target = target, target_name = names[target],
        started_at = state.clock, text = text}
    progress(state, text)
end

local function can_visit(state, target)
    local check = state.options.can_switch_world
    return not check or check(target)
end

local function restart(state, ctx, scene, actions, progress)
    local r = state.grind_round
    next_round(r)
    state.waiting_respawn, state.waiting_since = false, nil
    state.hybrid_fallback, state.hybrid_check_at, state.hybrid_checking = nil, nil, nil
    local text = ("开始第 %d 轮 · 已记录 %d 个击杀点位"):format(r.number, r.count)
    log(ctx, text)
    if r.origin and r.origin ~= scene.map_id and can_visit(state, r.origin) then
        queue_switch(state, r.origin, progress, true)
    else
        progress(state, text)
        rescan(state, scene, actions)
    end
end

local function countdown(state, progress)
    local r = state.grind_round
    local left = math.max(0, math.ceil(r.until_at - r.now))
    local reason = (r.first or r.has_known_due) and "等待首批奇波刷新" or "本轮无击杀，等待重查"
    local text = ("双图暂无目标 · %s（%02d:%02d）"):format(reason, left // 60, left % 60)
    if state.last_status_text ~= text then progress(state, text) end
end

-- 双图刷新倒计时生效时直接刷新倒计时文案，避免从界面/弹窗暂停恢复或分帧重扫时被单图正计时覆写。
function M.show_countdown(state, progress)
    local r = state and state.grind_round
    if not r or not r.enabled or not r.until_at or state.element_options then
        return false
    end
    countdown(state, progress)
    return true
end

-- 等待期间只对本图的新扫描结果开放选点，不使用远端缓存触发跨图。
function M.before_pick(state, ctx, scene, actions, progress)
    local r = state.grind_round
    if not r.enabled or not r.until_at or state.late_deaths or state.late_catches then return false end
    if r.now >= r.until_at then
        restart(state, ctx, scene, actions, progress)
        return true
    end
    if state.element_options then return false end
    if r.poll_gen and (scene.kibo_scan_generation or 0) > r.poll_gen then
        r.poll_gen = nil
        return false
    elseif r.now >= r.poll_at then
        r.poll_at = r.now + 10
        r.poll_gen = scene.kibo_scan_generation or 0
        rescan(state, scene, actions)
    end
    countdown(state, progress)
    return true
end

local function finish(state, ctx, scene, actions, session, progress, known_due, known_origin, skipped_switch)
    local r = state.grind_round
    local respawn = state.options and state.options.respawn
    if respawn and respawn.flush then pcall(respawn.flush, true) end
    if state.options.once then
        state.round_complete = true
        progress(state, skipped_switch and "双图目标均在刷新冷却中，本轮完成" or "双图已确认，本轮完成")
        return true
    end
    local cur_due = scene and scene.kibo_cooled_due
    if cur_due and cur_due <= r.now then cur_due = nil end
    local due
    if known_due and known_due > r.now then
        due = known_due
        r.has_known_due = true
        if known_origin then r.origin = known_origin end
    elseif r.first then
        due = r.first + REFRESH
        if cur_due and cur_due < due then
            due = cur_due
        end
    elseif cur_due then
        due = cur_due
        r.has_known_due = true
        r.origin = r.origin or scene.map_id
    else
        due = r.now + REFRESH
    end
    r.until_at = due
    r.poll_at, r.poll_gen = r.now + 10, nil
    local reason_log = skipped_switch and "按冷却表免切图等待刷新"
        or (r.first and "按首杀时间刷新" or (r.has_known_due and "按已知冷却时间刷新" or "无击杀，十分钟后复查"))
    log(ctx, ("第 %d 轮结束 · 记录 %d 个点位 · %s · 剩余 %d 秒"):format(
        r.number, r.count, reason_log,
        math.max(0, math.ceil(r.until_at - r.now))))
    if r.now >= r.until_at then
        restart(state, ctx, scene, actions, progress)
        return true
    end
    if state.element_options then return false end
    state.waiting_respawn, state.waiting_since = true, state.clock
    session.waiting(state)
    countdown(state, progress)
    return true
end

-- 一次空图确认 = 当前地图无目标且等待 5 秒完成一次新扫描；双图均已确认空（无需再切回刚确认过的当前地图）即结束本轮。
-- 传送失败、跳过空点、扫描分组计数回绕均不影响确认状态。
function M.exhausted(state, ctx, scene, actions, session, progress)
    local r = state.grind_round
    if not r.enabled or state.hybrid_fallback then return false end
    if r.until_at then
        if state.element_options then return false end
        state.waiting_respawn = true
        countdown(state, progress)
        return true
    end
    r.empty_confirmed = r.empty_confirmed or {}
    local target = scene.map_id == 100 and 101 or 100
    local cur_due = scene and scene.kibo_cooled_due
    local function other_all_cooled()
        if not can_visit(state, target) or not actions or not actions.inspect_other_map_respawn then
            return nil
        end
        local ok_o, other = pcall(actions.inspect_other_map_respawn, scene, target, state.options)
        if ok_o and other and other.all_cooled and other.min_due and other.min_due > r.now then
            return other
        end
        return nil
    end
    -- 重启快速通道：本轮尚无击杀且本图与另一张图目标全部记录在冷却中时，免等待、免切图直接进入首批刷新倒计时。
    if r.count == 0 and r.empty == 0 and cur_due and cur_due > r.now then
        local other = other_all_cooled()
        if other then
            local min_due, min_map = cur_due, scene.map_id
            if other.min_due < min_due then
                min_due, min_map = other.min_due, target
            end
            return finish(state, ctx, scene, actions, session, progress, min_due, min_map, true)
        end
    end
    if not r.check_at then
        if not can_visit(state, target) then return false end
        r.check_at = state.clock + RECHECK
    end
    if state.clock < r.check_at then
        progress(state, ("等待%s点位同步，准备复查"):format(names[scene.map_id]))
        return true
    end
    if not r.check_gen then
        r.check_gen = scene.kibo_scan_generation or 0
        rescan(state, scene, actions)
        return true
    end
    if (scene.kibo_scan_generation or 0) <= r.check_gen then return true end
    r.visited[scene.map_id] = true
    r.empty_confirmed[scene.map_id] = true
    -- 1. 另一张图在本次无击杀窗口内已确认空，现在本图也确认空 -> 无需再切回另一张图，直接结束本轮。
    if r.empty_confirmed[target]
        or (not state.options.once and r.first and r.now >= r.first + REFRESH and r.visited[target]) then
        return finish(state, ctx, scene, actions, session, progress)
    end
    -- 2. 本轮刚清完另一张图，且冷却表确认另一张图全部目标仍处于冷却中 -> 省去切回另一张图复查，直接进倒计时。
    if r.visited[target] then
        local other = other_all_cooled()
        if other then
            local latest_due = scene and scene.kibo_cooled_due
            local min_due, min_map = other.min_due, target
            if latest_due and latest_due > r.now and latest_due < min_due then
                min_due, min_map = latest_due, scene.map_id
            end
            return finish(state, ctx, scene, actions, session, progress, min_due, min_map, true)
        end
    end
    if not can_visit(state, target) then return false end
    queue_switch(state, target, progress, false)
    return true
end

local function arrive(state, ctx, scene, actions, progress, ds)
    local r = state.grind_round
    local old = map_data(r, ds.from)
    old.soft, old.hard = state.cooldowns, state.hard_cooldowns
    local data = map_data(r, ds.target)
    state.cooldowns, state.hard_cooldowns = data.soft, data.hard
    state.dual_switch, state.map_id = nil, scene.map_id
    r.empty, r.check_at, r.check_gen, r.checked = r.empty + 1, nil, nil, {}
    state.waiting_respawn, state.waiting_since = false, nil
    state.waiting_text_sec, state.waiting_base_text = nil, nil
    state.hybrid_fallback, state.hybrid_check_at, state.hybrid_checking = nil, nil, nil
    state.paused_by_ui, state.consecutive_load_stalls = nil, 0
    state.special_records, state.special_order = {}, {}
    state.scan_in = 0
    scene.kibo_scan, scene.kibo_boss_watch = nil, nil
    state.diff_origin, state.diff_max = nil, nil
    state.diff_boosted, state.diff_unsupported = false, false
    if state.options.max_diff_on_special and actions.get_world_difficulty_info then
        local ok, info = pcall(actions.get_world_difficulty_info, scene, scene.map_id)
        if ok and info and info.cur and info.max then
            state.diff_origin, state.diff_max = info.cur, info.max
        elseif ok and info == nil then
            state.diff_unsupported = true
        end
    end
    log(ctx, ("双图轮替已到达%s（地图 %d）"):format(ds.target_name, ds.target))
    progress(state, "已切换至" .. ds.target_name .. "，正在扫描奇波")
    rescan(state, scene, actions)
end

function M.step_switch(state, ctx, scene, actions, progress)
    local ds = state.dual_switch
    if scene.map_id == ds.target then
        arrive(state, ctx, scene, actions, progress, ds)
        return
    end
    local reason = "等待超时"
    if not ds.sent then
        ds.sent, ds.started_at = true, state.clock
        local ok, result = pcall(state.options.transfer_world, ds.target)
        if ok and result == "ok" then
            log(ctx, ("双图轮替：地图 %d -> %s（%d）· %s"):format(ds.from, ds.target_name, ds.target, ds.text))
            progress(state, ds.text)
            return
        end
        reason = tostring(result)
    elseif state.clock - ds.started_at < 45 then
        return
    end
    state.dual_switch = nil
    local r = state.grind_round
    r.check_at, r.check_gen = state.clock + RETRY, nil
    log(ctx, ("双图轮替切图失败（目标 %d）：%s，30 秒后重试"):format(ds.target, reason))
end

return M
