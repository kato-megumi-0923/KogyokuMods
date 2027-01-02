local targets = require("targets")
local egg_filter = require("egg_filter")
local gather_catalog = require("gather_catalog")
local cross_world = require("cross_world")
local runner_lock = require("runner_lock")
local M = {}

local labels = {
    egg_start = "收蛋",
    chest_start = "开箱",
    purple_chest_start = "开箱",
    gather_start = "采集",
    explore_start = "探索",
}

local cancel_targets = {
    egg_cancel = "egg_start",
    chest_cancel = "chest_start",
    gather_cancel = "gather_start",
    explore_cancel = "explore_start",
}

local function normalize_action_id(action)
    if action == "purple_chest_start" then return "chest_start" end
    return tostring(action or "")
end

local function read_mode(ctx, action)
    if action == "egg_start" then
        local filter = egg_filter.from_settings(ctx)
        local has_target = filter.wild_enabled or filter.nests_enabled
        return {
            options = {egg = has_target, egg_nest = filter.nests_enabled},
            egg_filter = filter,
            name = egg_filter.describe(filter),
            completed = has_target and "当前地图符合筛选条件的奇波蛋已全部收集"
                or "未勾选任何奇波蛋星级或产蛋窝，请先在设置中选择",
        }
    elseif action == "chest_start" or action == "purple_chest_start" then
        local scope = ctx.setting("chest_scope", "purple")
        local only_purple = scope ~= "all"
        local want_mimic = ctx.setting("collect_mimics", true) == true
        return {
            options = {chest = true, mimic = want_mimic},
            chest_type = only_purple and "purple" or nil,
            name = only_purple and (want_mimic and "每日紫宝箱与宝箱怪" or "每日紫宝箱")
                or (want_mimic and "全部未开宝箱与宝箱怪" or "全部未开宝箱"),
            completed = only_purple
                and (want_mimic and "当前地图已识别的紫宝箱与宝箱怪已全部清理" or "当前地图已识别的紫宝箱已全部开启")
                or (want_mimic and "当前地图已识别的宝箱与宝箱怪已全部清理" or "当前地图已识别的宝箱已全部开启"),
        }
    elseif action == "explore_start" then
        local want_wumi = ctx.setting("explore_wumi", true) == true
        local want_star = ctx.setting("explore_star", true) == true
        local parts = {}
        if want_wumi then parts[#parts + 1] = "乌咪" end
        if want_star then parts[#parts + 1] = "星瞳" end
        local has_target = #parts > 0
        local desc = has_target and table.concat(parts, "与") or "探索目标"
        return {
            options = {wumi = want_wumi, star = want_star},
            name = desc,
            empty = has_target and ("当前地图没有已发现的未收集" .. desc)
                or "未勾选任何探索目标（乌咪 / 星瞳），请先在「探索收集」页勾选",
            completed = has_target and ("当前地图已识别的" .. desc .. "已全部收集")
                or "未勾选任何探索目标（乌咪 / 星瞳），请先在「探索收集」页勾选",
        }
    end
    if action ~= "gather_start" then return end
    local categories = {
        gather_items = ctx.setting("gather_items", true),
        gather_shrubs = ctx.setting("gather_shrubs", false),
        gather_trees = ctx.setting("gather_trees", true),
        gather_mining = ctx.setting("gather_mining", true),
        gather_attack = ctx.setting("gather_attack", true),
    }
    local selected = gather_catalog.parse_selection(ctx.setting("gather_selected", ""))
    local raw_speed = tostring(ctx.setting("gather_speed_mode", "") or ""):lower()
    local speed_mode
    if raw_speed == "green" or raw_speed == "normal" or raw_speed == "turbo" then
        speed_mode = raw_speed
    elseif ctx.setting("slow_gather", false) == true then
        speed_mode = "green"
    else
        speed_mode = "normal"
    end
    local any_cat = categories.gather_items or categories.gather_shrubs
        or categories.gather_trees or categories.gather_mining or categories.gather_attack
    local tracked_only = not any_cat and not selected
    return {
        options = {
            gather = categories,
            gather_selected = selected,
            gather_speed_mode = speed_mode,
            gather_speed_locked = ctx._daily_override and speed_mode or nil,
        },
        name = selected and not any_cat and "指定物资" or "野外采集物",
        tracked_only = tracked_only,
        completed = tracked_only and "当前地图追踪资源的采集点已处理完毕"
            or "当前地图所选野外物资已全部采集",
    }
end

local function release_lock_if_held(q, ctx, scene)
    if not q or not q.lock_held then return end
    q.lock_held = false
    runner_lock.release(scene, ctx and ctx.game, runner_lock.OWNER)
end

function M.new(ctx, revision)
    return {
        revision = revision or ctx.setting("revision", ""),
        pending = {},
        collector = {running = false, module = "auto_collect"},
        travel = cross_world.new(),
        refresh_requested = false,
        clear_gather_cache_requested = false,
        lock_held = false,
        notice = nil,
        notice_ttl = 0,
        last_queue_json = nil,
    }
end

local function cancel_pending(q, target_action)
    if not q or not target_action then return false end
    for i = #q.pending, 1, -1 do
        if normalize_action_id(q.pending[i].action) == target_action then
            table.remove(q.pending, i)
            return true
        end
    end
    return false
end

local function set_notice(q, text, ttl)
    q.notice = text
    q.notice_ttl = text and (ttl or 6) or 0
end

function M.stop(q, ctx, scene)
    q.active, q.pending = nil, {}
    cross_world.cancel(q.travel)
    if q.collector.running then q.collector.api.stop(q.collector, "一键操作已停止") end
    release_lock_if_held(q, ctx, scene)
end

local function enqueue(q, ctx, action)
    if action == "refresh_catalog" then
        q.refresh_requested = true
        return
    end
    if action == "clear_gather_cache" then
        q.clear_gather_cache_requested = true
        q.refresh_requested = true
        set_notice(q, "已请求清除已采点位缓存，正在重新扫描物资清单", 6)
        return
    end
    if action == "kibo_start" then
        local msg = "一键奇波已迁至「奇波刷怪星结（一键刷怪）」，请前往该插件启动"
        set_notice(q, msg, 8)
        if ctx and ctx.log then ctx.log("大世界探索采集 · " .. msg) end
        return
    end
    local cancel_id = cancel_targets[action]
    if cancel_id then
        cancel_pending(q, cancel_id)
        return
    end
    local norm = normalize_action_id(action)
    if not labels[action] then return end
    if q.active and normalize_action_id(q.active.action) == norm then return end
    if q.travel and q.travel.active and q.travel.job and normalize_action_id(q.travel.job.action) == norm then return end
    for _, job in ipairs(q.pending) do
        if normalize_action_id(job.action) == norm then return end
    end
    local job = {
        action = action,
        cross_world = ctx.setting("cross_world", false) == true,
        visited = {},
        worker = q.collector,
        options = read_mode(ctx, action),
    }
    q.pending[#q.pending + 1] = job
end

-- enqueue_direct 供一键每日 RunOnce Job 通过内存覆写 ctx 直接入队，绝不读写 options.ini。
function M.enqueue_direct(q, ctx, action)
    if not q or not ctx or not action then return false end
    local before = #q.pending
    enqueue(q, ctx, action)
    return #q.pending > before
end

function M.capture(q, ctx, scene)
    -- 仅当当前地图任务正常完成时，才推进跨图轮采或后续排队任务
    if q.active and not q.active.worker.running then
        local finished_job = q.active
        q.active = nil
        if finished_job.worker.completed then
            local cur_map = finished_job.worker.map_id or (scene and scene.map_id)
            if cur_map then finished_job.visited[cur_map] = true end
            if finished_job.cross_world and finished_job.worker == q.collector then
                local next_map = cross_world.next_map(finished_job.action, cur_map, finished_job.visited)
                if next_map then
                    cross_world.start(q.travel, next_map, finished_job)
                    return
                end
            end
        else
            ctx.log(("一键任务停止 · %s"):format(tostring(finished_job.worker.message or "未知原因")))
            q.pending = {}
            cross_world.cancel(q.travel)
        end
    end
    if not q.active and #q.pending == 0 and not (q.travel and q.travel.active) then
        release_lock_if_held(q, ctx, scene)
    end
    local revision = ctx.setting("revision", "")
    if revision ~= q.revision then
        q.revision = revision
        local action = ctx.setting("action", "")
        if action == "collect_stop" then return M.stop(q, ctx, scene) end
        if action == "collect_start" then
            local want_egg = ctx.setting("task_egg", true) == true
            local want_chest = ctx.setting("task_chest", true) == true
            local want_gather = ctx.setting("task_gather", true) == true
            local want_explore = ctx.setting("task_explore", false) == true
            local added = 0
            if want_egg then enqueue(q, ctx, "egg_start"); added = added + 1 end
            if want_chest then enqueue(q, ctx, "chest_start"); added = added + 1 end
            if want_gather then enqueue(q, ctx, "gather_start"); added = added + 1 end
            if want_explore then enqueue(q, ctx, "explore_start"); added = added + 1 end
            if added == 0 then
                set_notice(q, "请先在顶部勾选至少一项任务（收蛋 / 开箱 / 采集 / 探索）后再启动", 6)
            end
            return
        end
        enqueue(q, ctx, action)
    end
end

function M.poll(q, ctx, scene, prepare, dt)
    if q.notice_ttl and q.notice_ttl > 0 then
        q.notice_ttl = q.notice_ttl - (dt or 0)
        if q.notice_ttl <= 0 then
            q.notice, q.notice_ttl = nil, 0
        end
    end
    M.capture(q, ctx, scene)
    if q.travel and q.travel.active then
        local status = cross_world.update(q.travel, ctx, scene, dt or 0)
        if status == "pending" then return end
        if status == "failed" then
            -- 单张地图跨图失败时不直接放弃整轮：标记该图已尝试，继续下一张未访问地图。
            local job = q.travel.job
            local failed_map = q.travel.target_map
            if job and failed_map then
                job.visited[failed_map] = true
                local next_map = cross_world.next_map(job.action, failed_map, job.visited)
                if next_map then
                    ctx.log(("跨图轮采 · 跳过 %s，改去 %s"):format(tostring(failed_map), tostring(next_map)))
                    cross_world.start(q.travel, next_map, job)
                    return
                end
            end
            ctx.log(("跨图轮采 · 无法继续下一张地图，一键任务停止 · %s"):format(tostring(q.travel.message or "")))
            q.pending = {}
            release_lock_if_held(q, ctx, scene)
            return
        end
        if status == "arrived" then
            local resumed = q.travel.job
            q.travel.job = nil
            if resumed and scene and scene.collection then
                local ok_lock, busy = runner_lock.acquire(scene, ctx and ctx.game, runner_lock.OWNER)
                if not ok_lock then
                    local msg = ("跨图续跑被拦截：%s正在运行，请先停止后再试"):format(runner_lock.display_name(busy))
                    set_notice(q, msg, 8)
                    if ctx and ctx.log then ctx.log("互斥锁 · " .. msg) end
                    q.pending = {}
                    q.lock_held = false
                    return
                end
                q.lock_held = true
                q.active = resumed
                resumed.worker.api.start(resumed.worker, resumed.options, scene.collection)
                return true
            end
        end
    end

    local job = q.pending[1]
    if not job then return end
    if q.active then return end
    if not ctx.world_ready() then return end

    local ok_lock, busy = runner_lock.acquire(scene, ctx and ctx.game, runner_lock.OWNER)
    if not ok_lock then
        local msg = ("启动被拦截：%s正在运行，请先停止后再试"):format(runner_lock.display_name(busy))
        set_notice(q, msg, 8)
        if ctx and ctx.log then ctx.log("互斥锁 · " .. msg) end
        q.pending = {}
        return
    end
    q.lock_held = true

    local worker = job.worker
    prepare = prepare or require
    worker.api = worker.api or prepare(worker.module)
    if worker.api == nil then return end
    if not worker.api then
        worker.message = labels[job.action] .. " · 模块加载失败，请检查日志并重载模组"
        q.pending = {}
        release_lock_if_held(q, ctx, scene)
        return
    end

    set_notice(q, nil)
    q.active = table.remove(q.pending, 1)
    worker.api.start(worker, job.options, scene and scene.collection)
    return true
end

function M.status(q)
    if q.travel and q.travel.active and q.travel.message then
        return q.travel.message
    end
    if not q.active and #q.pending == 0 then
        return q.notice
    end
    local names = {}
    if q.active then
        local nm = labels[q.active.action]
        if q.active.cross_world then nm = nm .. "（跨图）" end
        names[1] = nm
    end
    for _, job in ipairs(q.pending) do
        local nm = labels[job.action]
        if job.cross_world then nm = nm .. "（跨图）" end
        names[#names + 1] = nm
    end
    return (q.active and "执行队列 · " or "等待进入大世界 · ") .. table.concat(names, " → ")
end

local function json_str(s)
    s = tostring(s or ""):gsub("\\", "\\\\"):gsub('"', '\\"')
    return '"' .. s .. '"'
end

function M.sync_state(q, ctx, force_empty)
    if not ctx or type(ctx.write_state) ~= "function" then return end
    local active_id = ""
    local traveling = false
    local pending_parts = {}
    if not force_empty and q then
        if q.active then
            active_id = normalize_action_id(q.active.action)
        elseif q.travel and q.travel.active and q.travel.job then
            active_id = normalize_action_id(q.travel.job.action)
            traveling = true
        end
        for _, job in ipairs(q.pending or {}) do
            local aid = normalize_action_id(job.action)
            if aid ~= "" then
                pending_parts[#pending_parts + 1] = json_str(aid)
            end
        end
    end
    local payload = string.format(
        '{"schema":1,"active":%s,"pending":[%s],"traveling":%s}',
        json_str(active_id),
        table.concat(pending_parts, ","),
        traveling and "true" or "false"
    )
    if q and not force_empty and q.last_queue_json == payload then
        return
    end
    if q then q.last_queue_json = payload end
    pcall(ctx.write_state, "queue.json", payload)
end

return M
