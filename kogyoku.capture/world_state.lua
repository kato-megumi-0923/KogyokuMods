-- 游戏桥接、世界与扫描状态、汇报和队伍复活
local M = {}

function M.init(deps)
  local run, world, runtime = deps.run, deps.world, deps.runtime
  local planner, results, config = deps.planner, deps.results, deps.config
  local stop_run, get_status_inputs = deps.stop_run, deps.get_status_inputs
  local BRIDGE_SRC, RELOAD_SENTINEL = deps.BRIDGE_SRC, deps.RELOAD_SENTINEL
  local BRIDGE_VER = tonumber(BRIDGE_SRC:match("M%._ver%s*=%s*(%d+)")) or 41
  local CLEANUP_EVERY_TPS = deps.CLEANUP_EVERY_TPS
  local PROTECT_SNAPSHOT_GAP_ACTIVE = 3.0
  local PROTECT_SNAPSHOT_GAP_IDLE = 15.0
  local REVIVE_CHECK_GAP = 0.8
  local REVIVE_OUT_TIMEOUT = 25.0
  local REVIVE_COOLDOWN = 8.0

  local mythical_weekly_spent = {} -- [uid_str] = week_key（按北京时间周一 04:00 重置）
  local mythical_weekly_loaded = false
  local cached_week_key = ""
  local next_week_key_check = 0

  -- ---- 游戏 xLua 桥接调用 ----
  local function lua_exec(g, code)
    runtime.lua_mgr = runtime.lua_mgr or g.find("Lens.Framework.Managers", "LuaManager")
    if not runtime.lua_mgr then return nil end
    local ok_s, started = pcall(g.invoke, runtime.lua_mgr, "IsLuaStarted", {})
    if not ok_s or not started then return nil end
    local ok_d, arr = pcall(g.invoke, runtime.lua_mgr, "DoString", { "System.String" }, code)
    if not ok_d or arr == nil then return nil end
    local ok_v, val = pcall(g.invoke, arr, "GetValue", { "System.Int32" }, 0)
    if not ok_v then return nil end
    return val
  end

  local function install_bridge(g)
    local res = lua_exec(g, BRIDGE_SRC)
    if res == "ok" then
      runtime.helper_ready = true
      return true
    end
    runtime.helper_ready = false
    return false
  end

  local function ensure_bridge(g)
    if runtime.helper_ready then return true end
    return install_bridge(g)
  end

  -- 单次 DoString 调用桥接函数：仅在游戏重载清空 package.loaded 或版本升级时才重新安装并重试一次，
  -- 避免每次调用额外发一次版本探测 DoString。
  local function call_bridge(g, expr)
    if not runtime.helper_ready and not install_bridge(g) then return nil end
    local code = 'local M=package.loaded["__kogyoku_capture"]; if not M or M._ver~=' .. BRIDGE_VER .. ' then return "' .. RELOAD_SENTINEL .. '" end; return M.' .. expr
    local res = lua_exec(g, code)
    if res == RELOAD_SENTINEL then
      runtime.helper_ready = false
      if install_bridge(g) then
        res = lua_exec(g, code)
      else
        return nil
      end
    end
    if res == RELOAD_SENTINEL then return nil end
    return res
  end

  -- 查询当前地图工作奇波固定点位的服务器刷新状态，返回 { [map_id] = true }（仅已刷新点位）
  local function query_work_ready(g, world_id, route)
    local ids_csv = planner.work_live_query_ids(route)
    if ids_csv == "" then return {} end
    local raw = call_bridge(g, string.format("work_live_points(%d,%q)", world_id, ids_csv))
    return planner.parse_work_live_points(raw)
  end

  local function maybe_cleanup_assets(g, ctx, force)
    if not runtime.helper_ready or not g then return end
    if not force and runtime.tp_since_cleanup < CLEANUP_EVERY_TPS then return end
    local res = call_bridge(g, string.format("cleanup_assets(%s)", force and "true" or "false"))
    if res == "started" then
      local n = runtime.tp_since_cleanup
      runtime.tp_since_cleanup = 0
      if ctx and type(ctx.log) == "function" then
        ctx.log(string.format("资源回收 · 已触发异步卸载未使用流式资产（累计传送 %d 次）", n))
      end
    end
  end

  local function read_memory_stats(g)
    if not runtime.helper_ready or not g then return nil end
    local raw = call_bridge(g, "memory_stats()")
    if type(raw) ~= "string" or raw == "" then return nil end
    local f = {}
    for part in (raw .. "|"):gmatch("([^|]*)|") do
      f[#f + 1] = part
    end
    if #f < 6 then return nil end
    return {
      gfx_mb = tonumber(f[1]) or 0,
      vram_total_mb = tonumber(f[2]) or 0,
      unity_alloc_mb = tonumber(f[3]) or 0,
      unity_res_mb = tonumber(f[4]) or 0,
      mono_mb = tonumber(f[5]) or 0,
      source = f[6] or "none",
    }
  end

  local function resolve_vram_threshold_mb(mem, opts)
    local manual_gb = tonumber(opts and opts.vram_reload_gb) or 0
    if manual_gb > 0 then
      return manual_gb * 1024.0, true
    end
    local total = tonumber(mem and mem.vram_total_mb) or 0
    if total > 0 then
      local auto_mb = total * 0.72
      if auto_mb < 3584.0 then auto_mb = 3584.0 end
      if auto_mb > 9216.0 then auto_mb = 9216.0 end
      return auto_mb, false
    end
    return 6144.0, false
  end

  local function format_mem_source(src)
    if src == "gfx_driver" then return "显存" end
    if src == "texture_mem" then return "贴图显存" end
    if src == "unity_reserved" then return "引擎内存" end
    return "显存"
  end

  local function flush_audit(g, ctx)
    local text = call_bridge(g, "upkeep_audit()")
    if type(text) ~= "string" then return end
    for line in text:gmatch("[^\r\n]+") do
      local id, kind, eid, name, card, score, detail, cards_spec, pet_guid =
        line:match("^@result\t([^\t]+)\t([^\t]+)\t([^\t]*)\t([^\t]*)\t([^\t]*)\t([^\t]*)\t([^\t]*)\t([^\t]*)\t(.*)$")
      if not id then
        id, kind, eid, name, card, score, detail, cards_spec =
          line:match("^@result\t([^\t]+)\t([^\t]+)\t([^\t]*)\t([^\t]*)\t([^\t]*)\t([^\t]*)\t([^\t]*)\t(.*)$")
      end
      if not id then
        id, kind, eid, name, card, score, detail =
          line:match("^@result\t([^\t]+)\t([^\t]+)\t([^\t]*)\t([^\t]*)\t([^\t]*)\t([^\t]*)\t(.*)$")
      end
      if id then
        results.event(id, kind, eid, name, card, score, detail, cards_spec, pet_guid)
      else
        ctx.log((line:gsub("卡ID=(%d+)", function(card_id)
          return "卡=" .. (config.card_names[tonumber(card_id)] or "未知") .. "(" .. card_id .. ")"
        end)))
      end
    end
  end

  -- ---- 世界状态解析 ----
  local function refresh_world(g)
    local raw = call_bridge(g, "world_state()")
    if type(raw) ~= "string" or raw == "" then
      world.valid = false
      return false
    end
    local f = {}
    for part in (raw .. "|"):gmatch("([^|]*)|") do
      f[#f + 1] = part
    end
    if #f < 9 then
      world.valid = false
      return false
    end
    world.id = tonumber(f[1]) or 0
    world.loading = (tonumber(f[2]) or 0) == 1
    world.aoi_paused = (tonumber(f[11]) or 0) == 1
    world.valid = (tonumber(f[3]) or 0) == 1 and world.id > 0 and not world.loading
    world.x = tonumber(f[4]) or 0
    world.y = tonumber(f[5]) or 0
    world.z = tonumber(f[6]) or 0
    world.uid = tonumber(f[7]) or 0
    world.cur_ball = tonumber(f[8]) or 0
    local cards = {}
    for cid_s, cnt_s in tostring(f[9] or ""):gmatch("(%d+):(%d+)") do
      cards[tonumber(cid_s)] = tonumber(cnt_s)
    end
    world.cards = cards
    world.player_lv = math.max(0, math.floor(tonumber(f[10]) or 0))
    return world.valid
  end

  local function route_has_non_boss(route)
    if type(route) ~= "table" then return false end
    for _, st in ipairs(route) do
      if st.kind ~= "b" then return true end
    end
    return false
  end

  -- 仅巡回首领（珍稀首领，可搭配周限幻兽，不含特殊奇波/补图鉴/指定奇波）时启用今日清次与冷却快刷节奏
  local function is_boss_clear_tour(mode, opts)
    if mode == "boss" then return true end
    return mode == "tour" and opts ~= nil and opts.tour_boss == true
      and not opts.tour_special and not opts.tour_dex and not opts.tour_species
  end

  -- 仅巡回补图鉴（不含其他巡回目标）时启用不限轮数、双图补满即停节奏
  local function is_dex_only_tour(mode, opts)
    if mode == "dex" then return true end
    return mode == "tour" and opts ~= nil and opts.tour_dex == true
      and not opts.tour_special and not opts.tour_boss and not opts.tour_mythical and not opts.tour_species
  end

  -- 当前运行是否包含首领目标（用于首领尸体快检等）
  local function has_boss_in_run(mode, opts)
    if mode == "boss" then return true end
    return mode == "tour" and opts ~= nil and (opts.tour_boss == true or opts.tour_mythical == true)
  end

  -- 当前模式下实际生效的抓后自动放生模式（补图鉴单独读 dex_release_mode，与其他模式彻底解耦）
  local function effective_release_mode(mode, opts)
    if mode == "grind" then return 0 end
    if is_dex_only_tour(mode, opts) then
      return tonumber(opts and opts.dex_release_mode) or 0
    end
    return tonumber(opts and opts.release_mode) or 0
  end

  -- 为附近/巡回星结/全图/补图鉴/首领模式同步「小玉自动放生（全工种动态工作保护线）」配置
  local function sync_upkeep_job_policy(mode, opts, rel_mode)
    if mode == "work" then return end
    local boss_work_top = (mode == "boss" or (mode == "tour" and opts and opts.tour_boss))
      and (opts and opts.boss_catch_work_top)
    if boss_work_top
      or ((mode == "tour" or mode == "boss" or mode == "nearby" or mode == "route" or mode == "dex") and rel_mode == 1) then
      run.result_job_spec = "1,2,3,4,5,6,7,9,11"
      run.result_other_work_mode = "auto"
    else
      run.result_job_spec = ""
      run.result_other_work_mode = "auto"
    end
  end

  -- 确认游戏场景、坐标与 AOI 区块流式加载已完全就绪（非 loading 且非 AOI 暂停且不在传送态）
  local function scene_fully_settled()
    return world.valid and (not world.loading) and (not world.aoi_paused) and (not run.tp_holding)
  end

  -- 批量查询当前账号未满图鉴物种（仅 dex 模式调用，返回 "ok:..." 或 "unavailable"）
  local function query_dex_incomplete(g)
    if not runtime.helper_ready or not g then return "" end
    local csv = planner.world_species_csv(0)
    if csv == "" then return "" end
    return tostring(call_bridge(g, string.format("dex_incomplete_pets(%q)", csv)) or "")
  end

  local function refresh_scan(g, ctx, force_diag)
    local raw = call_bridge(g, "scan_monsters(256)")
    runtime.last_monsters = planner.parse_monsters(raw)
    local expected_cleared = run.active and (run.stop_throws or 0) > 0
    if ctx and ((#runtime.last_monsters == 0 and not runtime.logged_empty_scan and not expected_cleared) or force_diag) then
      runtime.logged_empty_scan = (#runtime.last_monsters == 0)
      local diag = call_bridge(g, "scan_diag()")
      if type(diag) == "string" and diag ~= "" then
        ctx.log("扫描诊断 · " .. diag)
      end
    elseif #runtime.last_monsters > 0 then
      runtime.logged_empty_scan = false
    end
    -- 写出简要扫描结果供外部查看
    if ctx and type(ctx.write_state) == "function" then
      local lines = {}
      for i = 1, math.min(40, #runtime.last_monsters) do
        local m = runtime.last_monsters[i]
        lines[#lines + 1] = string.format(
          '{"eid":%d,"pet":%d,"name":"%s","special":%d,"boss":%s,"hostile":%s,"catchable":%s,"in_dex":%s,"hp":%.0f,"max_hp":%.0f,"dist":%.1f,"x":%.1f,"y":%.1f,"z":%.1f}',
          m.eid, m.pet_id, m.name:gsub('"', ""), m.special,
          m.is_boss and "true" or "false", m.hostile ~= false and "true" or "false",
          m.catchable and "true" or "false",
          m.in_dex and "true" or "false", m.hp, m.max_hp,
          m.dist, m.x, m.y, m.z
        )
      end
      local hdr = string.format('{"schema":1,"world":%d,"player_lv":%d,"player":{"x":%.1f,"y":%.1f,"z":%.1f},"items":[',
        world.id, world.player_lv or 0, world.x, world.y, world.z)
      local payload = hdr .. table.concat(lines, ",") .. "]}"
      if payload ~= runtime.last_scan_json then
        runtime.last_scan_json = payload
        pcall(ctx.write_state, "scan.json", payload)
      end
    end
  end

  local function write_score_recommendation(g, ctx, opts)
    if type(ctx.write_state) ~= "function" or opts.mode ~= "work" then return end
    local level = math.max(0, math.floor(tonumber(world.player_lv) or 0))
    local max_v, min_v = 0, 0
    if level > 0 then
      max_v, min_v = planner.work_recommended_score(opts.work_jobs or opts.work_job, level)
    end
    local by_job_parts = {}
    local auto_by_job_parts = {}
    if level > 0 then
      for _, jid in ipairs(planner.WORK_JOBS) do
        local jm = planner.work_recommended_score(jid, level)
        if jm > 0 then
          by_job_parts[#by_job_parts + 1] = string.format('"%d":%d', jid, jm)
        end
        local am = planner.work_auto_min_score(jid, level)
        if am > 0 then
          auto_by_job_parts[#auto_by_job_parts + 1] = string.format('"%d":%d', jid, am)
        end
      end
    end
    local jobs_json = {}
    for i, jid in ipairs(opts.work_jobs or { opts.work_job }) do
      jobs_json[i] = tostring(jid)
    end
    local content = string.format(
      '{"schema":1,"job":%d,"jobs":[%s],"player_level":%d,"maximum":%d,"min_maximum":%d,"max_maximum":%d,"by_job":{%s},"auto_by_job":{%s}}',
      opts.work_job or 0, table.concat(jobs_json, ","), level, min_v > 0 and min_v or max_v, min_v, max_v,
      table.concat(by_job_parts, ","), table.concat(auto_by_job_parts, ","))
    if content ~= runtime.last_score_recommendation then
      runtime.last_score_recommendation = content
      pcall(ctx.write_state, "score-recommendation.json", content)
    end
    if runtime.elapsed >= runtime.next_protect_snapshot then
      runtime.next_protect_snapshot = runtime.elapsed + (run.active and PROTECT_SNAPSHOT_GAP_ACTIVE or PROTECT_SNAPSHOT_GAP_IDLE)
      local spec = planner.work_max_spec(level)
      local snap = call_bridge(g, string.format("work_protect_snapshot(%q,%d)", spec, level))
      if type(snap) == "string" and snap ~= "" and snap ~= runtime.last_work_protect_snapshot then
        runtime.last_work_protect_snapshot = snap
        pcall(ctx.write_state, "work-protect-lines.json", snap)
      end
    end
  end

  local MYTHICAL_WEEKLY_FILE = "mythical-weekly.txt"

  local function current_week_key(g, force)
    if not runtime.helper_ready then return cached_week_key end
    if force or cached_week_key == "" or runtime.elapsed >= next_week_key_check then
      local k = call_bridge(g, "weekly_reset_key()")
      if type(k) == "string" and k ~= "" and k ~= RELOAD_SENTINEL then
        if cached_week_key ~= "" and cached_week_key ~= k then
          -- 已跨过北京时间周一 04:00 重置点：自动恢复新一周的幻域兽星结资格
          run.mythical_exhausted = false
        end
        cached_week_key = k
      end
      next_week_key_check = runtime.elapsed + 30.0
    end
    return cached_week_key
  end

  local function ensure_mythical_weekly_loaded(g)
    if mythical_weekly_loaded or not runtime.helper_ready then return end
    local raw = call_bridge(g, string.format("read_state_file(%q)", MYTHICAL_WEEKLY_FILE))
    if type(raw) ~= "string" or raw == RELOAD_SENTINEL then return end
    mythical_weekly_loaded = true
    for line in raw:gmatch("[^\r\n]+") do
      local uid_s, wk = line:match("^([0-9]+)\t([^\t]+)")
      if uid_s and wk and wk ~= "" then
        mythical_weekly_spent[uid_s] = wk
      end
    end
  end

  local function is_mythical_spent_this_week(g)
    ensure_mythical_weekly_loaded(g)
    local wk = current_week_key(g)
    local uid = tonumber(world.uid) or 0
    if uid > 0 and wk ~= "" then
      if mythical_weekly_spent[tostring(uid)] == wk then
        return true
      end
    end
    return run.mythical_exhausted == true
  end

  local function mark_mythical_spent_this_week(g, ctx, reason)
    ensure_mythical_weekly_loaded(g)
    local wk = current_week_key(g, true)
    local uid = tonumber(world.uid) or 0
    local uid_s = uid > 0 and tostring(uid) or ""
    local already = (uid_s ~= "" and wk ~= "" and mythical_weekly_spent[uid_s] == wk)
    run.mythical_exhausted = true
    if uid_s ~= "" and wk ~= "" then
      mythical_weekly_spent[uid_s] = wk
      if ctx and type(ctx.write_state) == "function" then
        local lines = {}
        for u, w in pairs(mythical_weekly_spent) do
          if w == wk then
            lines[#lines + 1] = string.format("%s\t%s\t%s", u, w, tostring(reason or ""))
          end
        end
        table.sort(lines)
        pcall(ctx.write_state, MYTHICAL_WEEKLY_FILE, table.concat(lines, "\n") .. (#lines > 0 and "\n" or ""))
      end
    end
    if not already and ctx and ctx.log then
      ctx.log(string.format("幻域兽周限记录 · 本周星结次数已用尽 账号=%s 周次=%s(周一04:00重置) 原因=%s，本周后续直接击杀",
        uid_s ~= "" and uid_s or "未知", wk ~= "" and wk or "当前周", tostring(reason or "")))
    end
  end

  local function report(ctx, state, text)
    local key = state .. "|" .. text
    if key ~= runtime.last_report then
      runtime.last_report = key
      ctx.report(state, text)
    end
  end

  local function format_countdown(sec)
    sec = math.max(0, math.ceil(tonumber(sec) or 0))
    local h = math.floor(sec / 3600)
    local m = math.floor((sec % 3600) / 60)
    local s = sec % 60
    if h > 0 then
      return string.format("%d小时%d分%02d秒", h, m, s)
    elseif m > 0 then
      return string.format("%d分%02d秒", m, s)
    end
    return string.format("%d秒", s)
  end

  local function begin_map_round(wid, route)
    if wid and wid > 0 then
      run.map_round_started[wid] = runtime.elapsed
      if route and route[1] then
        run.map_first_stop[wid] = { x = route[1].x, y = route[1].y, z = route[1].z }
      end
    end
  end

  local function release_mode_tag(mode, opts)
    if not opts or mode == "grind" then return nil end
    local rm = effective_release_mode(mode, opts)
    if rm == 1 then return "放生: 小玉自动" end
    if rm == 2 then return "放生: 全部" end
    return "放生: 关"
  end

  local function status_summary(note_override)
    local kibo_hk, grind_state, cached_opts = get_status_inputs()
    local hk_msg = (kibo_hk and kibo_hk.message and kibo_hk.message ~= "") and kibo_hk.message or nil
    local function append_hk(base)
      if hk_msg then return base .. "\r\n" .. hk_msg end
      return base
    end
    local function append_rel(base, mode)
      local tag = release_mode_tag(mode, cached_opts)
      if tag and not base:find("放生:", 1, true) then
        return base .. " · " .. tag
      end
      return base
    end
    if run.active and run.mode == "grind" then
      local base = (grind_state.message and grind_state.message ~= "") and grind_state.message
        or (note_override and note_override ~= "" and note_override)
        or "一键刷怪 · 运行中"
      return append_hk(base)
    end
    if run.active then
      local note = note_override ~= nil and note_override or run.note
      if run.phase == "respawn_wait" then
        local s = "巡回中 · " .. (note ~= "" and note or "等待野怪刷新")
        if run.caught > 0 then
          s = s .. string.format(" · 已抓 %d", run.caught)
        end
        return append_hk(append_rel(s, run.mode))
      end
      if run.phase == "reload_out" or run.phase == "reload_back" then
        local s = "巡回中 · " .. (note ~= "" and note or "跨图清理显存缓存中…")
        if run.caught > 0 then
          s = s .. string.format(" · 已抓 %d", run.caught)
        end
        return append_hk(append_rel(s, run.mode))
      end
      if run.phase == "revive_out" or run.phase == "revive_back" or run.phase == "revive_return" then
        local s = "巡回中 · " .. (note ~= "" and note or "队伍回主城复活中…")
        if run.caught > 0 then
          s = s .. string.format(" · 已抓 %d", run.caught)
        end
        return append_hk(append_rel(s, run.mode))
      end
      local parts = {}
      if #run.route > 0 then
        local cur_stop = math.max(1, math.min(run.stop_idx, #run.route))
        if is_boss_clear_tour(run.mode, cached_opts) and run.boss_clear_all then
          parts[#parts + 1] = string.format("首领清次中 · 第 %d 轮 · 站点 %d/%d", run.pass_done + 1, cur_stop, #run.route)
        elseif is_dex_only_tour(run.mode, cached_opts) then
          parts[#parts + 1] = string.format("补图鉴中 · 第 %d 轮 · 站点 %d/%d", run.pass_done + 1, cur_stop, #run.route)
        elseif run.mode == "work" and run.boss_filler_active then
          parts[#parts + 1] = string.format("轮间插空首领 · 站点 %d/%d", cur_stop, #run.route)
        else
          local cur_pass = math.min(run.pass_done + 1, math.max(1, run.max_passes))
          parts[#parts + 1] = string.format("巡回中 · 第 %d/%d 轮 · 站点 %d/%d", cur_pass, run.max_passes, cur_stop, #run.route)
        end
      else
        parts[#parts + 1] = "星结中"
      end
      if run.caught > 0 then
        parts[#parts + 1] = string.format("已抓 %d", run.caught)
      end
      if note ~= "" then
        parts[#parts + 1] = note
      end
      return append_hk(append_rel(table.concat(parts, " · "), run.mode))
    end
    local idle_mode = cached_opts and cached_opts.mode or nil
    local note = note_override ~= nil and note_override or run.note
    if note ~= "" then
      return append_hk(append_rel(note, idle_mode))
    end
    if hk_msg then return hk_msg end
    return append_rel("大世界已就绪", idle_mode)
  end

  -- ---- 队伍角色阵亡自动回主城复活 ----
  local function read_party_health(g)
    local raw = call_bridge(g, "party_health()")
    if type(raw) ~= "string" or raw == "" then
      return { known = false, total = 0, dead = 0, alive = 0 }
    end
    local t_s, d_s, a_s = raw:match("^(%d+)|(%d+)|(%d+)$")
    local total = tonumber(t_s) or 0
    local dead = tonumber(d_s) or 0
    local alive = tonumber(a_s) or 0
    return { known = total > 0, total = total, dead = dead, alive = alive }
  end

  local function maybe_start_party_revive(g, ctx, opts)
    if not run.active or run.revive then return false end
    if run.phase == "reload_out" or run.phase == "reload_back"
      or run.phase == "revive_out" or run.phase == "revive_back" or run.phase == "revive_return"
      or run.phase == "map_wait" then
      return false
    end
    if not world.valid or world.loading or world.aoi_paused then return false end
    if runtime.elapsed < (run.revive_cooldown_until or 0) then return false end
    if runtime.elapsed < (run.next_revive_check or 0) then return false end
    run.next_revive_check = runtime.elapsed + REVIVE_CHECK_GAP

    local h = read_party_health(g)
    if not h.known or h.dead <= 0 then return false end

    pcall(call_bridge, g, "tp_cancel()")
    pcall(call_bridge, g, "catch_stop()")
    run.tp_holding = false
    run.current_target = nil
    run.approach_target_uuid = nil

    local revive_wid = tonumber(call_bridge(g, string.format("pick_revive_city(%d)", world.id))) or 0
    if revive_wid <= 0 then
      stop_run(g, string.format("检测到队伍角色阵亡(%d/%d)，但未找到可用复活传送点，已自动停止", h.dead, h.total), opts.keep_one_hp, ctx)
      return true
    end
    local res = call_bridge(g, string.format("transfer_map(%d)", revive_wid))
    if res ~= "ok" then
      stop_run(g, string.format("检测到队伍角色阵亡(%d/%d)，前往%s复活失败(%s)，已自动停止",
        h.dead, h.total, config.world_display_name(revive_wid), tostring(res)), opts.keep_one_hp, ctx)
      return true
    end

    local resume_phase = (run.mode == "nearby" or run.once_mode) and "work" or "travel"
    run.revive = {
      origin_world = world.id,
      origin_x = world.x,
      origin_y = world.y,
      origin_z = world.z,
      revive_world = revive_wid,
      same_map = (revive_wid == world.id),
      resume_phase = resume_phase,
      started = runtime.elapsed,
      deadline = runtime.elapsed + REVIVE_OUT_TIMEOUT,
      arrived_at = 0,
      back_started = 0,
      retried_back = false,
      dead = h.dead,
      total = h.total,
    }
    run.phase = "revive_out"
    local dest_label = (revive_wid == world.id)
      and (config.world_display_name(revive_wid) .. "主城传送点")
      or config.world_display_name(revive_wid)
    run.note = string.format("队伍角色阵亡(%d/%d)，正在前往%s复活…", h.dead, h.total, dest_label)
    ctx.log(string.format("队伍自动复活 · 检测到角色阵亡(%d/%d) 模式=%s 地图=%s(%d)→%s(%d)",
      h.dead, h.total, tostring(run.mode), config.world_display_name(world.id), world.id,
      dest_label, revive_wid))
    return true
  end

  local function finish_party_revive(g, ctx, rv)
    local resume = (rv and rv.resume_phase) or "travel"
    run.revive = nil
    run.revive_cooldown_until = runtime.elapsed + REVIVE_COOLDOWN
    run.next_revive_check = runtime.elapsed + REVIVE_CHECK_GAP
    if resume == "work" and rv and rv.origin_x and rv.origin_y and rv.origin_z
      and (rv.origin_x * rv.origin_x + rv.origin_y * rv.origin_y + rv.origin_z * rv.origin_z) > 1.0 then
      local res = call_bridge(g, string.format("tp_start(%.2f,%.2f,%.2f,8.0)", rv.origin_x, rv.origin_y, rv.origin_z))
      if res == "ok" then
        run.tp_holding = true
        run.phase = "revive_return"
        run.note = "全队已复活，正在返回阵亡前位置…"
        ctx.log(string.format("队伍自动复活 · 全队已复活，正在返回阵亡前坐标=(%.2f,%.2f,%.2f)",
          rv.origin_x, rv.origin_y, rv.origin_z))
        return
      end
    end
    run.phase = resume
    run.note = string.format("已返回%s，继续巡回", config.world_display_name(rv and rv.origin_world or world.id))
    ctx.log(string.format("队伍自动复活 · 全队已在%s复活，恢复%s（第%d轮 站点%d/%d）",
      config.world_display_name(rv and rv.origin_world or world.id), tostring(run.mode),
      run.pass_done + 1, math.max(1, run.stop_idx), #run.route))
  end

  return {
    ensure_bridge = ensure_bridge,
    call_bridge = call_bridge,
    query_work_ready = query_work_ready,
    maybe_cleanup_assets = maybe_cleanup_assets,
    read_memory_stats = read_memory_stats,
    resolve_vram_threshold_mb = resolve_vram_threshold_mb,
    format_mem_source = format_mem_source,
    flush_audit = flush_audit,
    refresh_world = refresh_world,
    route_has_non_boss = route_has_non_boss,
    is_boss_clear_tour = is_boss_clear_tour,
    is_dex_only_tour = is_dex_only_tour,
    has_boss_in_run = has_boss_in_run,
    effective_release_mode = effective_release_mode,
    sync_upkeep_job_policy = sync_upkeep_job_policy,
    scene_fully_settled = scene_fully_settled,
    query_dex_incomplete = query_dex_incomplete,
    refresh_scan = refresh_scan,
    write_score_recommendation = write_score_recommendation,
    is_mythical_spent_this_week = is_mythical_spent_this_week,
    mark_mythical_spent_this_week = mark_mythical_spent_this_week,
    report = report,
    format_countdown = format_countdown,
    begin_map_round = begin_map_round,
    status_summary = status_summary,
    read_party_health = read_party_health,
    maybe_start_party_revive = maybe_start_party_revive,
    finish_party_revive = finish_party_revive,
  }
end

return M
