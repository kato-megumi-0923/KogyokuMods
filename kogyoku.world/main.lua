-- main.lua
-- 大世界探索采集（kogyoku.world）主循环：
-- 专注大世界探索与采集：一键收蛋（含孵蛋窝）、一键开箱（紫箱/全箱）、按具体物资精准一键采集（支持跨大世界轮采）、
-- 精选大世界/大地图标记及 Alt+左键地图传送；奇波刷怪与 Alt+右键快捷击杀已统一归口至 kogyoku.capture。

local startup = {
    "stars", "exploration_points", "playable_chests", "object_cache", "egg_filter",
    "world", "icons", "hud", "map", "object_query", "visibility", "collect_placement",
    "collect_actions", "collect_combat", "collect_battle", "gather_catalog", "cross_world"
}
local daily_job = require("daily_job")
local modules, step, revision, loaded_this_tick, context = {}
local world, hud, map, targets, object_query, visibility, one_click, map_teleport, gather_catalog, runner_lock, egg_filter

local function budget_exceeded(reason)
    local text = tostring(reason)
    return text:find("Lua callback exceeded CPU budget", 1, true) ~= nil
        or text:find("Lua callback exceeded wall-clock guard", 1, true) ~= nil
        or text:find("Lua callback exceeded its 100 ms execution budget", 1, true) ~= nil
end

local function prepare(name, immediate)
    if modules[name] ~= nil then return modules[name] end
    if loaded_this_tick then return end
    local ctx = context
    loaded_this_tick = true
    local ok, result = pcall(require, name)
    if not ok then
        local reason = "初始化 · 加载失败 " .. name .. " · " .. tostring(result)
        if step then
            if budget_exceeded(result) then
                reason = "初始化 · 加载 " .. name .. " 超时，请进入大世界后重载模组 · " .. tostring(result)
            end
            error(reason, 0)
        end
        ctx.log(reason)
        modules[name] = false
        return false
    end
    modules[name] = result
    ctx.log("初始化 · 加载完成 " .. name)
    if immediate then return result end
end

local enabled = {}
local M = {manages_status = true}
local scene, overlay, map_overlay, scan_in, draw_in, range_in, radius, show_map, last, retry, clock, last_view
local nearby_exploration, nearby_radius, enabled_mask, map_alt_teleport, marker_egg_filter
local queue, collector, map_tp, catalog_state
local active_daily = daily_job.new_state()
local DAILY_POLL_GAP = 0.40
local DAILY_REPORT_GAP = 1.0
local global_reconnect_wait = {
    active = false,
    started_at = 0,
    next_poll_at = 0,
    base_success_count = 0,
}
local GLOBAL_RECONNECT_POLL_GAP = 1.2
local GLOBAL_RECONNECT_WAIT_MAX = 105.0
local lua_mgr_cache = nil

local function read_global_reconnect(g)
    if type(g) ~= "table" or type(g.find) ~= "function" or type(g.invoke) ~= "function" then
        return nil
    end
    lua_mgr_cache = lua_mgr_cache or g.find("Lens.Framework.Managers", "LuaManager")
    if not lua_mgr_cache then return nil end
    local ok_s, started = pcall(g.invoke, lua_mgr_cache, "IsLuaStarted", {})
    if not ok_s or not started then return nil end
    local code = [[
      local st = package.loaded["__kogyoku_reconnect"]
      if type(st) ~= "table" then return "0|idle|0" end
      return (st.active and "1" or "0") .. "|" .. tostring(st.phase or "idle") .. "|" .. tostring(tonumber(st.success_count) or 0)
    ]]
    local ok_d, arr = pcall(g.invoke, lua_mgr_cache, "DoString", { "System.String" }, code)
    if not ok_d or arr == nil then return nil end
    local ok_v, val = pcall(g.invoke, arr, "GetValue", { "System.Int32" }, 0)
    if not ok_v or type(val) ~= "string" then return nil end
    local a, ph, sc = val:match("^([01])|([^|]*)|(%d+)$")
    if not a then return nil end
    return { active = (a == "1"), phase = ph or "idle", success_count = tonumber(sc) or 0 }
end

local function daily_finish(ctx, state_name, summary, err_msg)
    if active_daily.id == "" then return end
    local jid = active_daily.id
    daily_job.write_result(active_daily, ctx, jid, state_name, "", "", summary or "", err_msg or "")
    active_daily.id = ""
    active_daily.overrides = nil
    active_daily.eff_ctx = nil
    active_daily.started = false
    active_daily.dispatched = false
end

local function poll_and_sync_daily(ctx)
    if not queue or not one_click then return end
    if clock >= active_daily.next_poll_at then
        active_daily.next_poll_at = clock + DAILY_POLL_GAP
        local job = daily_job.poll_file(ctx, active_daily.id)
        if job then
            local sig = job.id .. ":" .. job.action
            if sig ~= active_daily.last_cmd_sig then
                active_daily.last_cmd_sig = sig
                if job.action == "stop" then
                    if active_daily.id == job.id then
                        one_click.stop(queue, ctx, scene)
                        daily_finish(ctx, "stopped", "收到一键每日停止指令", "")
                    end
                elseif job.action == "start" then
                    one_click.stop(queue, ctx, scene)
                    active_daily.id = job.id
                    active_daily.overrides = job.options or {}
                    active_daily.eff_ctx = daily_job.wrap_ctx(ctx, active_daily.overrides)
                    active_daily.started = false
                    active_daily.dispatched = false
                    active_daily.total_done = 0
                    active_daily.total_failed = 0
                    active_daily.last_result_sig = ""
                    active_daily.next_report_at = 0
                    local actions = daily_job.resolve_world_actions(active_daily.eff_ctx)
                    if #actions == 0 then
                        daily_finish(ctx, "done", "方案未勾选蛋/宝箱/采集大类，已跳过", "")
                        return
                    end
                    local enqueued = 0
                    for _, act in ipairs(actions) do
                        if one_click.enqueue_direct(queue, active_daily.eff_ctx, act) then
                            enqueued = enqueued + 1
                        end
                    end
                    if enqueued == 0 then
                        daily_finish(ctx, "error", "", "未能入队任何采集任务")
                        return
                    end
                    active_daily.dispatched = true
                    daily_job.write_result(active_daily, ctx, job.id, "accepted", "queued",
                        string.format("已接收一键每日采集任务（共 %d 项队列）", enqueued), "", "")
                    if ctx and ctx.log then
                        ctx.log(string.format("一键每日 · 接单 id=%s actions=%s", job.id, table.concat(actions, ",")))
                    end
                end
            end
        end
    end

    if active_daily.id == "" or not active_daily.dispatched then return end
    local busy = (queue.active ~= nil) or (#(queue.pending or {}) > 0) or (queue.travel and queue.travel.active == true)
    if busy then
        if queue.active or (queue.travel and queue.travel.active) then
            active_daily.started = true
        end
        if clock >= active_daily.next_report_at then
            active_daily.next_report_at = clock + DAILY_REPORT_GAP
            local parts = {}
            local qs = one_click.status(queue)
            if qs and qs ~= "" then parts[#parts + 1] = qs end
            if collector and collector.message and collector.message ~= "" then
                parts[#parts + 1] = collector.message
            end
            local prog_text = table.concat(parts, " · ")
            if prog_text == "" then prog_text = "正在执行大世界探索采集…" end
            local ph = (scene and scene.map_id) and ("world_" .. tostring(scene.map_id)) or "running"
            daily_job.write_result(active_daily, ctx, active_daily.id, "running", ph, prog_text, prog_text, "")
        end
    else
        local msg = tostring((collector and collector.message) or queue.notice or "本轮大世界采集已完成")
        if msg:find("已停止", 1, true) and not msg:find("全部", 1, true) then
            if msg:find("拦截", 1, true) or msg:find("异常", 1, true) or msg:find("失败", 1, true) then
                daily_finish(ctx, "error", msg, msg)
            else
                daily_finish(ctx, "stopped", msg, "")
            end
        else
            daily_finish(ctx, "done", msg, "")
        end
    end
end

-- 共享单帧预算（留出宿主 100 ms 预算余量），供落点采样与全图扫描平滑让出
local frame_budget = 0.050
local frame
local function frame_now()
    if not frame or not frame.g or not frame.g.find then return nil end
    if frame.time_class == nil then
        frame.time_class = frame.g.find("UnityEngine", "Time") or false
    end
    if not frame.time_class then return nil end
    local ok, t = pcall(frame.g.invoke, frame.time_class, "get_realtimeSinceStartup", {})
    return ok and type(t) == "number" and t or nil
end

local function out_of_time()
    if not frame then return false end
    if frame.spent then return true end
    if not frame.deadline then return false end
    local now = frame_now()
    frame.spent = not now or now >= frame.deadline
    return frame.spent
end

local function count_message(counts)
    local message = (" · 宝箱 %d · 奇波蛋 %d"):format(counts.chest, counts.egg)
    if enabled.mimic then message = message .. (" · 宝箱怪 %d"):format(counts.mimic or 0) end
    if enabled.egg_nest then message = message .. (" · 产蛋点 %d"):format(counts.egg_nest) end
    if enabled.special_kibo then message = message .. (" · 特殊奇波 %d"):format(counts.special_kibo) end
    if enabled.wumi then message = message .. (" · 乌咪 %d"):format(counts.wumi) end
    if enabled.star then message = message .. (" · 星瞳 %d"):format(counts.star) end
    return message
end

local function is_automation_running()
    return (queue and (queue.active ~= nil or (queue.pending and #queue.pending > 0) or (queue.travel and queue.travel.active)))
        or (collector and collector.running)
end

local function report(ctx, state, message)
    if is_automation_running() then
        if state == "waiting_world" then
            state = "loading"
        elseif state == "active" or state == "hidden" or state == "paused" then
            state = "running"
        end
    end
    local queue_status = one_click.status(queue)
    if queue_status then message = message .. "\r\n" .. queue_status end
    local active = queue.active and queue.active.worker
    if active and active.message then message = message .. "\r\n" .. active.message end
    for _, item in ipairs({collector, map_tp or false}) do
        if item and item ~= active and item.message then message = message .. "\r\n" .. item.message end
    end
    if queue and one_click and one_click.sync_state then
        one_click.sync_state(queue, ctx)
    end
    if state .. message ~= last then
        ctx.report(state, message)
        last = state .. message
    end
end

local function clear_map()
    if map_overlay then map.clear(map_overlay) end
    map_overlay = nil
end

local function reset()
    if scene and world and world.flush_gather_cooldown then
        pcall(world.flush_gather_cooldown, scene)
        if scene.collection then pcall(world.flush_gather_cooldown, scene.collection) end
    end
    if overlay then hud.clear(overlay) end
    clear_map()
    scene, overlay = nil, nil
    scan_in, draw_in, range_in = 0, 0, 0
end

local ok_bm, build_meta = pcall(require, "build_meta")
local BUILD_VERSION = (ok_bm and type(build_meta) == "table" and type(build_meta.full) == "string" and build_meta.full ~= "")
    and build_meta.full or "dev"

function M.on_start(ctx)
    context, revision, step, last = ctx, ctx.setting("revision", ""), 0, nil
    frame = {g = ctx.game, expired = out_of_time}
    if ctx and type(ctx.log) == "function" then
        ctx.log("插件版本：kogyoku.world " .. BUILD_VERSION)
    end
    ctx.report("starting", "正在初始化大世界探索采集")
end

local function initialize(ctx)
    if not queue then
        targets = prepare("targets", true)
        if not targets then return end
        gather_catalog = prepare("gather_catalog", true)
        if not gather_catalog then return end
        if not prepare("cross_world", true) then return end
        runner_lock = prepare("runner_lock", true)
        if not runner_lock then return end
        one_click = prepare("one_click", true)
        if not one_click then return end
        queue = one_click.new(ctx, revision)
    end
    one_click.capture(queue, ctx, scene)
    one_click.sync_state(queue, ctx)
    if step == 0 then
        if loaded_this_tick then return end
        if not ctx.world_ready() then
            local status = one_click.status(queue) or "等待进入大世界"
            if status ~= last then ctx.report("waiting_world", status); last = status end
            return
        end
        step = 1
        ctx.report("starting", "正在加载大世界模块")
        return
    end
    while startup[step] do
        if not prepare(startup[step]) then return end
        step = step + 1
    end
    world, hud, map, egg_filter = modules.world, modules.hud, modules.map, modules.egg_filter
    object_query, visibility = modules.object_query, modules.visibility
    collector = queue.collector
    catalog_state = gather_catalog.new()
    map_tp = map_teleport and map_teleport.new()
    step = nil
    ctx.log("初始化 · 常驻模块就绪")
    radius, last, retry, clock, last_view, enabled_mask, map_alt_teleport =
        targets.default_range, nil, 0, 0, -10, nil, false
    reset()
end

local function wait_for_world(ctx)
    if scene then scene.collect_allowed = false end
    hud.set_alpha(overlay, 0)
    map.hide(map_overlay)
    if scene then scene.scan, scene.scanning = nil, false end
    if clock - last_view > 2 then
        if scene then reset() end
        report(ctx, "waiting_world", "等待进入大世界")
    end
    draw_in = 0.15
end

local function map_error(ctx, err)
    clear_map()
    scene.map_error = true
    ctx.log("地图点位 · " .. tostring(err))
    report(ctx, "hidden", "暂时无法显示地图点位")
end

local function draw_map(ctx)
    hud.set_alpha(overlay, 0)
    if not show_map then
        map.hide(map_overlay)
        report(ctx, "hidden", "大地图已打开")
        return
    end
    if scene.map_error then
        report(ctx, "hidden", "暂时无法显示地图点位")
        return
    end
    local ok, counts, current_map = pcall(function()
        map_overlay = map_overlay or map.new(ctx.game)
        return map.draw(map_overlay, scene, world.player(scene), radius, enabled, marker_egg_filter)
    end)
    if ok then
        report(ctx, "active", "大地图" .. count_message(counts))
        return current_map
    else
        map_error(ctx, counts)
    end
end

local function draw_world(ctx)
    local ok, value = pcall(visibility.alpha, scene)
    if not ok then scene.guide = nil end
    local alpha = ok and value or 0
    scene.collect_allowed = alpha > 0
    if alpha <= 0 then
        hud.set_alpha(overlay, 0)
        report(ctx, "hidden", "世界引导层已隐藏")
        return
    end
    local view_ok, camera, player, mounted = pcall(world.view, scene)
    if view_ok and camera and player then
        overlay = overlay or hud.new(ctx.game)
        local world_radius = nearby_exploration and nearby_radius or radius
        local counts = hud.draw(overlay, scene.units, camera, player, world_radius, enabled, scene.guide,
                                nearby_exploration, marker_egg_filter)
        hud.set_alpha(overlay, alpha)
        last_view = clock
        local prefix = ("%s · 范围 %d 米"):format(mounted and "骑乘" or "步行", world_radius)
        report(ctx, "active", prefix .. count_message(counts))
    elseif clock - last_view > 2 then
        if overlay then hud.clear(overlay); overlay = nil end
        report(ctx, "paused", view_ok and "等待角色位置与活动相机" or tostring(camera))
    end
    return true
end

local function update_view(ctx, dt)
    clock = clock + dt
    draw_in, scan_in, range_in = draw_in - dt, scan_in - dt, range_in - dt
    local drew_world, entered_map = false, false
    if scene then
        local mode = visibility.mode(scene)
        if scene.mode ~= mode then
            scene.mode, scene.map_error, draw_in = mode, nil, 0
            if mode == "map" then entered_map, scan_in = true, 0 end
        end
    end
    if draw_in <= 0 then
        draw_in = 0.12
        if not ctx.world_ready() then
            wait_for_world(ctx)
            return
        end
        scene = scene or world.new(ctx.game)
        local map_id = world.map_id(scene)
        if not map_id or map_id <= 0 then
            wait_for_world(ctx)
            return
        end
        if scene.map_id and scene.map_id ~= map_id then
            if map_tp then map_teleport.reset(map_tp, ctx) end
            gather_catalog.invalidate(catalog_state)
            reset()
            last_view = -10
            scene = world.new(ctx.game)
        end
        scene.map_id = map_id
        scene.frame = frame
        scene.collection = scene.collection or world.new_collection(scene)
        scene.collection.frame = frame
        scene.collect_allowed = false
        scene.mode = scene.mode or visibility.mode(scene)
        last_view = scene.mode == "map" and clock or last_view
        local settings_tick = false
        if range_in <= 0 then
            settings_tick = true
            radius = targets.range(ctx.setting("range_m", targets.default_range))
            nearby_exploration = ctx.setting("nearby_exploration", true)
            nearby_radius = targets.range(ctx.setting("nearby_range_m", targets.default_nearby_range),
                                          targets.default_nearby_range)
            local map_setting = ctx.setting("show_map", true)
            if map_setting ~= show_map then scene.map_error = nil end
            show_map = map_setting
            map_alt_teleport = ctx.setting("map_alt_teleport", false)
            -- 精选常用探索标记
            marker_egg_filter = egg_filter and egg_filter.from_marker_settings(ctx) or nil
            enabled.chest = ctx.setting("show_chest", true)
            enabled.mimic = ctx.setting("show_mimic", true)
            enabled.egg = ctx.setting("show_egg", true) and (not marker_egg_filter or marker_egg_filter.enabled)
            enabled.star = ctx.setting("show_star", false)
            enabled.special_kibo = ctx.setting("show_special_kibo", true)
            scene.special_kibo_enabled = enabled.special_kibo == true
            for _, kind in ipairs(targets.exploration_kinds) do
                if kind == "egg_nest" then
                    enabled[kind] = ctx.setting("show_egg_nest", false)
                elseif kind == "wumi" then
                    enabled[kind] = ctx.setting("show_wumi", false)
                else
                    enabled[kind] = false
                end
            end
            local mask = targets.enabled_mask(enabled)
            if mask ~= enabled_mask then
                scene.scan, scan_in, enabled_mask = nil, 0, mask
            end
            range_in = 0.5
        end
        if scene.has_special_kibo and (entered_map or settings_tick) then
            pcall(world.prune_special_kibo, scene)
        end
        if (scene.mode == "world" or scene.mode == "map" and show_map)
            and (enabled.chest or enabled.mimic or enabled.egg or enabled.star or enabled.wumi) then
            pcall(world.prune_pickups, scene, enabled)
        end
        if (scene.mode == "world" or scene.mode == "map" and show_map)
            and enabled.egg_nest and world.prune_waiting_nest then
            pcall(world.prune_waiting_nest, scene)
        end
        local visible
        if scene.mode == "map" then
            visible = draw_map(ctx)
        else
            map.hide(map_overlay)
            if scene.mode == "world" then
                visible = draw_world(ctx)
                drew_world = true
            else
                hud.set_alpha(overlay, 0)
                report(ctx, "hidden", scene.mode == "story" and "剧情播放中" or "主界面已隐藏")
            end
        end
        local scanning = enabled_mask ~= 0 and not not visible
        if scanning and not scene.scanning then scan_in = 0 end
        if not scanning then scene.scan = nil end
        scene.scanning = scanning
    end
    if not scene or not scene.scanning then return end
    if scene.mode == "map" then
        local ok, err = pcall(map.flush, map_overlay)
        if not ok then map_error(ctx, err) end
    else
        if overlay and not drew_world then
            local ok, camera = pcall(world.camera, scene)
            if ok then hud.follow(overlay, camera) end
        end
        hud.flush(overlay)
    end
end

local function update_markers(ctx)
    if not scene or not scene.scanning then return end
    if scene.scan or scan_in <= 0 then
        local ok, finished = pcall(function()
            if not scene.scan then
                world.begin_scan(scene, enabled)
                scan_in = 1.5
            end
            if scene.scan then return world.scan_step(scene) end
        end)
        if not ok then
            scene.scan, scan_in = nil, 0.5
            if not scene.scan_error then ctx.log("刷新目标时重试 · " .. tostring(finished)) end
            scene.scan_error = scene.scan_error or clock
            if clock - scene.scan_error > 5 then
                scene.units = {}
                scene.has_special_kibo = false
                report(ctx, "error", "暂时无法读取本地图的收集物")
            end
        elseif finished then
            scene.scan_error = nil
            if finished.special_kibo_error and finished.special_kibo_error ~= scene.special_kibo_error then
                ctx.log("特殊奇波 · " .. tostring(finished.special_kibo_error))
            end
            scene.special_kibo_error = finished.special_kibo_error
            local queried, reason = pcall(object_query.update, ctx, scene, finished, clock, enabled)
            if not queried and not scene.query_error then
                scene.query_error = true
                ctx.log("查询点位状态 · " .. tostring(reason))
            end
        end
    end
end

local function update_collection(ctx, dt)
    if not collector.api then return end
    local collection = scene and scene.collection
    local in_world = scene and scene.mode == "world"
    local in_battle = collector.running and in_world and visibility.in_battle(scene)
    local allowed = in_world and scene.collect_allowed and not in_battle
    if collection then collection.mode, collection.in_battle = scene.mode, not not in_battle end
    local pause_reason = scene and (scene.mode == "story" and "剧情播放中" or scene.mode == "map" and "大地图已打开"
        or (in_battle and "战斗中" or "等待世界界面"))
    collector.api.tick(collector, ctx, collection, dt, allowed, pause_reason)
    if not collection then return end
    if not collector.running then collection.gather_points = nil end
    if not collector.running or not allowed then
        collection.scan, collection.scan_at = nil, nil
        return
    end
    if not collection.scan and clock < (collection.scan_at or 0) then return end

    local current = collector.current
    local required_scan = current and current.rebind_scan or (not current and collector.await_scan)
    local prioritize = required_scan and (collection.scan_generation or 0) <= required_scan
    if collector.mode.options.gather and not prioritize then
        if object_query and object_query.query_gather_unknowns then
            pcall(object_query.query_gather_unknowns, ctx, collection, collector.attempted, clock)
        end
        return
    end
    local ok, finished = pcall(function()
        if not collection.scan then
            world.begin_scan(collection, collector.mode.options)
            collection.scan_at = clock + 1.5
        end
        if collection.scan then return world.scan_step(collection) end
    end)
    if not ok then
        collection.scan, collection.scan_at = nil, clock + 0.5
        if not collection.scan_error then ctx.log("刷新收集目标时重试 · " .. tostring(finished)) end
        collection.scan_error = true
    elseif finished then
        collection.scan_error = nil
        if not collector.mode.options.gather and object_query and object_query.update
            and finished.unknown and next(finished.unknown) then
            pcall(object_query.update, ctx, collection, finished, clock, collector.mode.options)
        end
    end
    return prioritize
end

local function retry_collector_frame(ctx, reason)
    if not budget_exceeded(reason) then return false end
    if not (collector and collector.running) then return false end
    if not collector.budget_retry then
        collector.budget_retry = true
        ctx.log("自动收集帧超时，保留当前进度并在下一帧重试 · " .. tostring(reason))
    end
    return true
end

local function update(ctx, dt)
    local loading, flow = world.game_loading(ctx.game)
    if loading then
        local active = queue.active
        one_click.capture(queue, ctx, scene)
        if scene and scene.own_transfer then
            if active and not queue.active and ctx.setting("action", "") == "collect_stop" then
                scene.own_transfer.stopped = true
            end
            local ok, cancelled = pcall(world.cancel_stalled_transfer, scene, flow, dt)
            if not ok then
                scene.own_transfer = nil
                ctx.log("一键操作 · 无法核实传送状态，停止自动处理 · " .. tostring(cancelled))
            elseif cancelled then
                ctx.log("一键操作 · 同地图传送停滞超过 60 秒，已请求中断")
            end
        end
        report(ctx, "waiting_world", "等待游戏加载完成")
        return true
    end
    if scene and loading == false then scene.own_transfer = nil end
    dt = math.min(dt, 1)
    poll_and_sync_daily(ctx)

    -- 全局断线重连协同：当 kogyoku.reconnect 正在处理网络重连弹窗时主动暂停采集推进，恢复稳定后再继续
    local world_busy = (collector and collector.running) or (queue and queue.travel and queue.travel.active)
    if global_reconnect_wait.active then
        if not world_busy or (clock - global_reconnect_wait.started_at) >= GLOBAL_RECONNECT_WAIT_MAX then
            global_reconnect_wait.active = false
        elseif clock >= global_reconnect_wait.next_poll_at then
            global_reconnect_wait.next_poll_at = clock + GLOBAL_RECONNECT_POLL_GAP
            local gr = read_global_reconnect(ctx.game)
            if not gr or not gr.active or gr.phase == "idle" or gr.phase == "fatal" then
                if ctx.world_ready() and (not gr or gr.success_count > global_reconnect_wait.base_success_count or (clock - global_reconnect_wait.started_at) >= 3.0) then
                    global_reconnect_wait.active = false
                    if ctx and ctx.log then ctx.log("大世界探索采集 · 全局断线重连已恢复，继续采集") end
                end
            end
        end
        if global_reconnect_wait.active then
            clock = clock + dt
            report(ctx, "running", "等待全局断线重连完成…")
            return true
        end
    elseif world_busy and clock >= global_reconnect_wait.next_poll_at then
        global_reconnect_wait.next_poll_at = clock + GLOBAL_RECONNECT_POLL_GAP
        local gr = read_global_reconnect(ctx.game)
        if gr and gr.active and gr.phase ~= "idle" and gr.phase ~= "fatal" then
            global_reconnect_wait.active = true
            global_reconnect_wait.started_at = clock
            global_reconnect_wait.base_success_count = gr.success_count
            if ctx and ctx.log then ctx.log("大世界探索采集 · 检测到全局断线重连中，暂缓推进采集") end
            clock = clock + dt
            report(ctx, "running", "等待全局断线重连完成…")
            return true
        end
    end

    one_click.poll(queue, ctx, scene, prepare, dt)
    if queue.clear_gather_cache_requested then
        queue.clear_gather_cache_requested = false
        local entries, files = 0, 0
        if scene and world and world.clear_gather_cooldown then
            entries, files = world.clear_gather_cooldown(scene)
        end
        if catalog_state then gather_catalog.invalidate(catalog_state) end
        local note = ("已清除已采缓存（%d 条记录 / %d 个缓存文件），下次采集将重新全图扫描"):format(entries, files)
        queue.notice, queue.notice_ttl = note, 6
        if ctx and ctx.log then ctx.log("大世界探索采集 · " .. note) end
    end
    if queue.refresh_requested then
        queue.refresh_requested = false
        gather_catalog.invalidate(catalog_state)
    end
    update_view(ctx, dt)
    if scene and scene.map_id and scene.collection then
        local point_ok, point_err = pcall(world.export_gather_points_step, scene, ctx)
        if not point_ok and not scene.point_export_error then
            scene.point_export_error = true
            ctx.log("点位坐标导出 · " .. tostring(point_err))
        end
    end
    local drawn_units = scene and scene.units
    if map_alt_teleport and not map_tp and map_teleport ~= false then
        map_teleport = prepare("map_teleport", true)
        if map_teleport then map_tp = map_teleport.new() end
    end
    if map_tp then
        local ok, err = pcall(map_teleport.update, map_tp, ctx, scene, dt, map_alt_teleport,
                              collector.running or (queue.travel and queue.travel.active))
        if not ok then
            map_teleport.reset(map_tp, ctx)
            ctx.log("大地图传送 · " .. tostring(err))
        end
    end
    local was_collecting = collector and collector.running == true
    local ok, prioritize = pcall(update_collection, ctx, dt)
    if not ok then
        if retry_collector_frame(ctx, prioritize) then return false end
        one_click.stop(queue, ctx, scene)
        collector.message = "接口异常，自动收集已停止"
        ctx.log("自动收集 · " .. tostring(prioritize))
    end
    if was_collecting and collector and not collector.running and catalog_state then
        gather_catalog.invalidate(catalog_state)
    end
    local active_gathering = collector.running and collector.mode.options.gather
        and scene and scene.mode == "world" and scene.collect_allowed
    if not ok or (not prioritize and not active_gathering) then
        update_markers(ctx)
        -- 空闲帧同步本地化物资名录与当前地图剩余点位数（写出 catalog.json 供 UI checklist 渲染）
        if scene and scene.map_id and not (queue.travel and queue.travel.active) then
            local cat_ok, cat_err = pcall(gather_catalog.step, catalog_state, ctx, scene)
            if not cat_ok and not scene.catalog_error then
                scene.catalog_error = true
                ctx.log("物资清单 · " .. tostring(cat_err))
            end
        end
    end
    if scene and scene.units ~= drawn_units then draw_in = 0 end
    return true
end

function M.on_tick(ctx, dt)
    loaded_this_tick = false
    if frame then
        frame.spent = false
        local now = frame_now()
        frame.deadline = now and (now + frame_budget) or nil
    end
    if step then
        initialize(ctx)
        if step then return end
    end
    if retry > 0 then retry = retry - dt; return end
    local ok, err = pcall(update, ctx, dt)
    if not ok then
        if retry_collector_frame(ctx, err) then return end
        one_click.stop(queue, ctx, scene)
        reset()
        retry = 3
        local reason = "等待接口恢复 · " .. tostring(err)
        if last ~= "error" .. reason then ctx.log(reason) end
        report(ctx, "error", reason)
    elseif err then
        collector.budget_retry = nil
    end
end

function M.on_stop(ctx)
    ctx = ctx or context
    global_reconnect_wait.active = false
    lua_mgr_cache = nil
    if active_daily.id ~= "" then
        daily_finish(ctx, "stopped", "模组已停用", "")
    end
    if queue then
        one_click.stop(queue, ctx, scene)
        one_click.sync_state(queue, ctx, true)
    end
    if map_tp then map_teleport.reset(map_tp, ctx) end
    if runner_lock then runner_lock.release(scene, ctx and ctx.game, runner_lock.OWNER) end
    reset()
    queue, context, step, map_tp, catalog_state = nil, nil, nil, nil, nil
    return true
end

return M
