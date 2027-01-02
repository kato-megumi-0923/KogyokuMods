-- 配置、热键与地图提示
local M = {}

function M.init(deps)
  local planner, world, run = deps.planner, deps.world, deps.run

  local card_names = {
    [1000001] = "普通", [1000002] = "奇特", [1000003] = "珍贵", [1000004] = "闪耀",
    [1000005] = "鎏光", [1000006] = "卓然", [1000007] = "精美", [1000008] = "出众",
    [1000009] = "无瑕", [1000091] = "幻彩",
  }

  -- ---- 配置读取 ----
  local function cfg_bool(ctx, key, def)
    local v = ctx.setting(key, def)
    if type(v) == "boolean" then return v end
    local s = tostring(v or ""):lower()
    if s == "true" or s == "1" then return true end
    if s == "false" or s == "0" then return false end
    return def == true
  end

  local function cfg_num(ctx, key, def, lo, hi)
    local n = tonumber(ctx.setting(key, def)) or def
    if lo and n < lo then n = lo end
    if hi and n > hi then n = hi end
    return n
  end

  local function cfg_str(ctx, key, def)
    local v = ctx.setting(key, def)
    if v == nil then return def or "" end
    return tostring(v)
  end

  -- 小玉工具箱 ShortcutRecorder 保存的是 mygo 平台键码（F1=16..F12=27、0=40..9=49、A=50..Z=75），
  -- 而 AzurLuaHost 的 key_down 吃的是 Windows 虚拟键码；这里做统一映射并兼容旧版 VK 数值。
  local PLATFORM_KEY_TO_VK = {
    [16] = 0x70, [17] = 0x71, [18] = 0x72, [19] = 0x73, [20] = 0x74, [21] = 0x75,
    [22] = 0x76, [23] = 0x77, [24] = 0x78, [25] = 0x79, [26] = 0x7A, [27] = 0x7B,
    [28] = 0xBD, [29] = 0xBB, [30] = 0xBC, [31] = 0xBE, [32] = 0xBF, [33] = 0xBA,
    [34] = 0xDE, [35] = 0xDB, [36] = 0xDD, [37] = 0xDC, [38] = 0xC0, [39] = 0x5D,
  }

  local function parse_vk(raw)
    local s = tostring(raw or ""):upper():gsub("%s+", "")
    if s == "" or s == "NONE" or s == "UNBOUND" then return 0 end
    local n = tonumber(s)
    if n and n > 0 and n < 256 then
      n = math.floor(n)
      if PLATFORM_KEY_TO_VK[n] then return PLATFORM_KEY_TO_VK[n] end
      if n >= 40 and n <= 49 then return 0x30 + (n - 40) end
      if n >= 50 and n <= 75 then return 0x41 + (n - 50) end
      return n
    end
    local map = {
      F1 = 0x70, F2 = 0x71, F3 = 0x72, F4 = 0x73, F5 = 0x74, F6 = 0x75,
      F7 = 0x76, F8 = 0x77, F9 = 0x78, F10 = 0x79, F11 = 0x7A, F12 = 0x7B,
      ["END"] = 0x23, HOME = 0x24, INSERT = 0x2D, DELETE = 0x2E,
    }
    if map[s] then return map[s] end
    if #s == 1 then
      local b = s:byte(1)
      if (b >= 65 and b <= 90) or (b >= 48 and b <= 57) then return b end
    end
    return 0
  end

  -- 热键状态读取（支持 <key>_vk + ctrl/alt/shift 修饰键）
  local function read_hotkey(ctx, key, def_vk)
    local vk = parse_vk(cfg_str(ctx, key .. "_vk", cfg_str(ctx, key, tostring(def_vk or ""))))
    return {
      vk = vk,
      ctrl = cfg_bool(ctx, key .. "_ctrl", false),
      alt = cfg_bool(ctx, key .. "_alt", false),
      shift = cfg_bool(ctx, key .. "_shift", false),
    }
  end

  local function hotkey_pressed(ctx, hk)
    if not hk or hk.vk <= 0 or type(ctx.key_down) ~= "function" then return false end
    if ctx.key_down(hk.vk) ~= true then return false end
    if hk.ctrl and ctx.key_down(0x11) ~= true then return false end
    if hk.alt and ctx.key_down(0x12) ~= true then return false end
    if hk.shift and ctx.key_down(0x10) ~= true then return false end
    return true
  end

  local function read_opts(ctx)
    local work_jobs = planner.parse_work_jobs(cfg_str(ctx, "work_job", "1"))
    if #work_jobs == 0 then work_jobs = { 1 } end
    local work_job_spec = planner.format_work_jobs(work_jobs)

    -- 平滑兼容旧版 6 模式配置：将旧 route / boss / dex 自动映射为新版多选 tour 模式
    local raw_mode = cfg_str(ctx, "mode", "tour")
    local mode = raw_mode
    local has_explicit_tour = (ctx.setting("tour_special", nil) ~= nil)
      or (ctx.setting("tour_boss", nil) ~= nil)
      or (ctx.setting("tour_mythical", nil) ~= nil)
      or (ctx.setting("tour_dex", nil) ~= nil)
      or (ctx.setting("tour_species", nil) ~= nil)

    local tour_special = cfg_bool(ctx, "tour_special", true)
    local tour_boss = cfg_bool(ctx, "tour_boss", true)
    local tour_mythical = cfg_bool(ctx, "tour_mythical", true)
    local tour_dex = cfg_bool(ctx, "tour_dex", false)
    local tour_species = cfg_bool(ctx, "tour_species", false)
    local legacy_myth = cfg_bool(ctx, "boss_include_mythical", false)
    local kw_raw = cfg_str(ctx, "keywords", "")

    if raw_mode == "route" or raw_mode == "boss" or raw_mode == "dex" then
      mode = "tour"
      if not has_explicit_tour then
        if raw_mode == "boss" then
          tour_special, tour_boss, tour_mythical, tour_dex, tour_species = false, true, legacy_myth, false, false
        elseif raw_mode == "dex" then
          tour_special, tour_boss, tour_mythical, tour_dex, tour_species = false, false, false, true, false
        else
          tour_special = true
          tour_boss = false
          tour_mythical = false
          tour_dex = false
          tour_species = (kw_raw ~= "")
        end
      end
    end

    local kibo_stop_mode = cfg_str(ctx, "kibo_stop_mode", "loop")
    if kibo_stop_mode ~= "once" and kibo_stop_mode ~= "timed" then
      kibo_stop_mode = "loop"
    end

    return {
      mode = mode,
      tour_special = tour_special,
      tour_boss = tour_boss,
      tour_mythical = tour_mythical,
      tour_dex = tour_dex,
      tour_species = tour_species,
      rarity_filter = cfg_str(ctx, "rarity_filter", "special"),
      keywords = kw_raw,
      range = cfg_num(ctx, "range", 45, 5, 120),
      require_catchable = cfg_bool(ctx, "require_catchable", true),
      always_catch_special = cfg_bool(ctx, "always_catch_special", true),
      press_hp = cfg_bool(ctx, "press_hp", false),
      max_tries = cfg_num(ctx, "max_tries", 4, 1, 20),
      catch_limit = cfg_num(ctx, "catch_limit", 0, 0, 9999),
      -- 选卡与制卡（normal_ball/special_ball 为旧版单卡配置，仅在未设置优先级列表时兼容回退）
      normal_card_priority = cfg_str(ctx, "normal_card_priority", ""),
      special_card_priority = cfg_str(ctx, "special_card_priority", ""),
      custom_shiny_species = cfg_str(ctx, "custom_shiny_species", ""),
      custom_shiny_card_priority = cfg_str(ctx, "custom_shiny_card_priority", ""),
      normal_ball = cfg_num(ctx, "normal_ball", 0, 0, 9999999),
      special_ball = cfg_num(ctx, "special_ball", 0, 0, 9999999),
      fallback_hand_card = cfg_bool(ctx, "fallback_hand_card", false),
      shiny_prismatic = cfg_bool(ctx, "shiny_prismatic", false),
      auto_craft = cfg_bool(ctx, "auto_craft", false),
      craft_target = cfg_num(ctx, "craft_target", 50, 0, 999),
      -- 巡回与首领
      settle_sec = cfg_num(ctx, "settle_sec", 2.0, 0.5, 10.0),
      stay_sec = cfg_num(ctx, "stay_sec", 8.0, 2.0, 60.0),
      max_passes = cfg_num(ctx, "max_passes", 3, 1, 99),
      respawn_wait_sec = math.floor(cfg_num(ctx, "respawn_wait_sec", 600, 0, 7200)),
      dual_map = cfg_bool(ctx, "dual_map", true),
      auto_map_reload_vram = cfg_bool(ctx, "auto_map_reload_vram", true),
      vram_reload_gb = cfg_num(ctx, "vram_reload_gb", 0.0, 0.0, 32.0),
      boss_targets = cfg_str(ctx, "boss_targets", ""),
      boss_clear_all = cfg_bool(ctx, "boss_clear_all", true),
      boss_kill_normal = cfg_bool(ctx, "boss_kill_normal", true),
      boss_catch_work_top = cfg_bool(ctx, "boss_catch_work_top", true),
      boss_max_diff = cfg_bool(ctx, "boss_max_diff", true),
      boss_include_mythical = (mode == "tour") and tour_mythical or legacy_myth,
      -- 工作奇波与自动放生（支持多选工种与分工作筛选线，编号含 1..7, 9, 11）
      work_job = work_jobs[1] or 1,
      work_jobs = work_jobs,
      work_job_spec = work_job_spec,
      work_score_mode = (cfg_str(ctx, "work_score_mode", "auto") == "manual") and "manual" or "auto",
      work_job_scores = cfg_str(ctx, "work_job_scores", ""),
      work_min_score = cfg_num(ctx, "work_min_score", 60, 1, 100),
      protect_other_work_mode = cfg_str(ctx, "protect_other_work_mode", "auto"),
      protect_other_work_score = math.floor(cfg_num(ctx, "protect_other_work_score", 0, 0, 100)),
      work_player_lv = world.player_lv or 0,
      release_mode = cfg_num(ctx, "release_mode", 0, 0, 2),
      dex_release_mode = cfg_num(ctx, "dex_release_mode", 0, 0, 2),
      protect_s_count = math.floor(cfg_num(ctx, "protect_s_count", 0, 0, 6)),
      protect_ss_count = math.floor(cfg_num(ctx, "protect_ss_count", 0, 0, 6)),
      protect_sss_count = math.floor(cfg_num(ctx, "protect_sss_count", 0, 0, 6)),
      protect_rank_group = math.floor(cfg_num(ctx, "protect_rank_group", 7, 3, 7)),
      protect_rank_group_count = math.floor(cfg_num(ctx, "protect_rank_group_count", 1, 0, 6)),
      -- 常驻锁 1 血（KeepOneHp）与大世界快捷击杀
      keep_one_hp = cfg_bool(ctx, "keep_one_hp", false),
      keep_hp_radius = cfg_num(ctx, "keep_hp_radius", 35, 5, 100),
      keep_hp_boss = cfg_bool(ctx, "keep_hp_boss", true),
      keep_hp_special_only = cfg_bool(ctx, "keep_hp_special_only", false),
      kibo_alt_kill = cfg_bool(ctx, "kibo_alt_kill", true),
      -- 刷怪（grind）配置（支持停止条件 + 双图轮刷 + 新版多选 kibo_series / kibo_elements）
      kibo_stop_mode = kibo_stop_mode,
      kibo_stop_minutes = math.floor(cfg_num(ctx, "kibo_stop_minutes", 20, 5, 240)),
      kibo_keep_flash = cfg_bool(ctx, "kibo_keep_flash", true),
      kibo_max_diff_on_special = cfg_bool(ctx, "kibo_max_diff_on_special", false),
      kibo_kill_boss = cfg_bool(ctx, "kibo_kill_boss", true),
      kibo_mute = cfg_bool(ctx, "kibo_mute", true),
      kibo_hybrid_fallback = cfg_bool(ctx, "kibo_hybrid_fallback", false),
      kibo_series_present = (ctx.setting("kibo_series", nil) ~= nil),
      kibo_series = cfg_str(ctx, "kibo_series", ""),
      kibo_series_1 = cfg_str(ctx, "kibo_series_1", "none"),
      kibo_series_2 = cfg_str(ctx, "kibo_series_2", "none"),
      kibo_series_3 = cfg_str(ctx, "kibo_series_3", "none"),
      kibo_elements_raw = ctx.setting("kibo_elements", nil),
      kibo_elems = {
        [1] = cfg_bool(ctx, "kibo_elem_1", true),
        [2] = cfg_bool(ctx, "kibo_elem_2", true),
        [3] = cfg_bool(ctx, "kibo_elem_3", true),
        [4] = cfg_bool(ctx, "kibo_elem_4", true),
        [5] = cfg_bool(ctx, "kibo_elem_5", true),
        [6] = cfg_bool(ctx, "kibo_elem_6", true),
        [7] = cfg_bool(ctx, "kibo_elem_7", true),
        [8] = cfg_bool(ctx, "kibo_elem_8", true),
        [9] = cfg_bool(ctx, "kibo_elem_9", true),
      },
      -- 快捷键（默认 F10=121 避开全局 HUD 的 F8，F6=117 速抓最近一只）
      hk_toggle = read_hotkey(ctx, "hotkey_toggle", 121),
      hk_once = read_hotkey(ctx, "hotkey_catch_once", 117),
      hk_hp = read_hotkey(ctx, "hotkey_keep_hp", 0),
    }
  end

  local WORLD_NAMES = { [100] = "新芽山谷", [101] = "弗利斯城邦", [200] = "夏露露村" }

  local function world_display_name(wid)
    return WORLD_NAMES[wid] or string.format("当前场景(地图%d)", wid or 0)
  end

  local function format_no_route_note(opts, after_transfer)
    local cur_name = after_transfer and "切换地图后" or world_display_name(world.id)
    if run.mode == "work" then
      local label = planner.format_work_thresholds_label(
        run.result_jobs, run.result_thresholds, opts.work_score_mode ~= "manual")
      if label == "" then label = run.result_threshold_spec or "" end
      local avail = {}
      for _, wid in ipairs({ 100, 101 }) do
        if wid ~= world.id then
          local probe = {}
          for k, v in pairs(opts) do probe[k] = v end
          probe.work_player_lv = world.player_lv or 0
          if #planner.build_route(wid, "work", 0, 0, 0, probe) > 0 then
            avail[#avail + 1] = WORLD_NAMES[wid]
          end
        end
      end
      local hint = ""
      if #avail > 0 then
        hint = "，请手动前往" .. table.concat(avail, "或")
      end
      if label ~= "" then
        return string.format("%s没有符合「%s」的工作奇波点位（星识Lv.%d）%s",
          cur_name, label, world.player_lv or 0, hint)
      end
      return cur_name .. "未找到符合条件的工作奇波点位" .. hint
    end
    if not WORLD_NAMES[world.id] and not after_transfer then
      return cur_name .. "未找到匹配点位，请先前往新芽山谷或弗利斯城邦"
    end
    return after_transfer and "切换地图后未找到匹配点位" or (cur_name .. "未找到匹配点位")
  end

  return {
    cfg_str = cfg_str,
    hotkey_pressed = hotkey_pressed,
    read_opts = read_opts,
    card_names = card_names,
    world_display_name = world_display_name,
    format_no_route_note = format_no_route_note,
  }
end

return M
