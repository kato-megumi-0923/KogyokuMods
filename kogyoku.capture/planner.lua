-- planner.lua
-- 统一路线规划器与目标筛选器，整合 RouteCapture / BossKibo / WorkKibo / RarityScan / CaptureBook

local M = {}

local points_cache = nil
local work_cache = nil

local function load_points()
  if not points_cache then
    local ok, data = pcall(require, "data_points")
    points_cache = (ok and type(data) == "table") and data or {}
  end
  return points_cache
end

local function load_work()
  if not work_cache then
    local ok, data = pcall(require, "data_work")
    work_cache = (ok and type(data) == "table") and data or {}
  end
  return work_cache
end

-- 检查目标大世界是否存在匹配一键刷怪筛选条件（指定系列或元素）的刷新点。
function M.has_grind_targets(world_id, pet_ids, elements, any_elem)
  local wid = tonumber(world_id)
  if not wid then return false end
  local pts = load_points()
  local has_pet_filter = type(pet_ids) == "table" and next(pet_ids) ~= nil
  for i = 1, #pts do
    local p = pts[i]
    if p[1] == wid then
      if has_pet_filter then
        if pet_ids[p[6]] then return true end
      else
        if any_elem and type(elements) == "table" then
          local es = tostring(p[8] or "")
          for tok in es:gmatch("%d+") do
            if elements[tonumber(tok)] then return true end
          end
        end
      end
    end
  end
  return false
end

-- 解析关键词/多选值列表（支持中英文逗号、空格、分号；自动忽略工具箱清空占位符 "none"）
function M.parse_keywords(raw)
  local terms = {}
  local s = tostring(raw or "")
  if s == "" then return terms end
  s = s:gsub("，", ","):gsub("、", ","):gsub("；", ","):gsub("　", " ")
  for token in s:gmatch("[^,%s;|]+") do
    local lt = token:lower()
    if lt ~= "" and lt ~= "none" then
      terms[#terms + 1] = lt
    end
  end
  return terms
end

-- 幻域兽（每周全图共限星结 1 次、大世界 100% 普通形态无异色/闪光/星彩）：阿玛尔蒂亚、柯瑞夏
M.MYTHICAL_BOSS_PETS = {
  [500364] = true,
  [500537] = true,
}

-- 顶配工作首领兜底集合（星识 Lv.60+ 世界 4+ 达全图顶配档：炎鬃霸主燃火93、环影猴手工88、蓝晶刺采矿83、雷冠牦采矿83）
M.TOP_WORK_BOSS_FALLBACK = {
  [500814] = true,
  [500131] = true,
  [500715] = true,
  [500082] = true,
}

function M.is_mythical_boss(pet_id)
  return M.MYTHICAL_BOSS_PETS[tonumber(pet_id) or 0] == true
end

function M.is_top_work_boss(pet_id, player_lv)
  local pid = tonumber(pet_id) or 0
  if pid <= 0 then return false end
  if M.MYTHICAL_BOSS_PETS[pid] then return false end
  local lv = math.max(0, math.floor(tonumber(player_lv) or 0))
  if lv <= 0 then
    return M.TOP_WORK_BOSS_FALLBACK[pid] == true
  end
  for _, row in ipairs(load_work()) do
    if row[2] == pid then
      local jid = row[1]
      local _, max_score = M.work_score_range(row[3], row[4], lv)
      local auto_top = M.work_auto_min_score(jid, lv)
      if auto_top > 0 and max_score >= auto_top then
        return true
      end
    end
  end
  return false
end

function M.boss_keywords(opts)
  opts = opts or {}
  -- 首领模式只读专属白名单 boss_targets，彻底隔离附近/全图星结模式残留的 keywords
  return M.parse_keywords(opts.boss_targets)
end

-- 幻域兽（阿玛尔蒂亚 / 柯瑞夏）是否纳入当前首领巡回：
-- 1) 白名单模式（#keywords > 0）：严格按是否命中「只刷指定首领」白名单决定；
-- 2) 全首领模式（#keywords == 0）：由独立开关 opts.boss_include_mythical 决定（默认关）。
function M.boss_mythical_allowed(pet_id, name, keywords, opts)
  if not M.is_mythical_boss(pet_id) then return true end
  if keywords and #keywords > 0 then
    return M.matches_keywords(keywords, name, pet_id)
  end
  return opts and opts.boss_include_mythical == true
end

function M.boss_daily_allowed(terms)
  if not terms or #terms == 0 then return true end
  for _, kw in ipairs(terms) do
    if kw == "daily" or kw == "affix" or kw:find("每日", 1, true) then
      return true
    end
  end
  return false
end

function M.matches_keywords(terms, name, pet_id)
  if not terms or #terms == 0 then return true end
  local lname = tostring(name or ""):lower()
  local pid_s = tostring(pet_id or 0)
  for _, kw in ipairs(terms) do
    if kw ~= "daily" and kw ~= "affix" then
      if lname:find(kw, 1, true) or (pid_s ~= "0" and pid_s == kw) then
        return true
      end
    end
  end
  return false
end

-- 与工具箱「图鉴 · 家园配置」一致：按已解锁世界等级给工种评分区间加下限/上限。
-- 依据官方概率公示（世界 1 为基准）：世界 2 +2/+3，世界 3 +9/+11，世界 4–7 封顶 +15/+18；
-- 世界 2/3/4 的接取门槛为星识 Lv.25/50/60，故按星识等级分档。
function M.labor_world_bonus(player_lv)
  local lv = tonumber(player_lv) or 0
  if lv >= 60 then return 15, 18 end
  if lv >= 50 then return 9, 11 end
  if lv >= 25 then return 2, 3 end
  return 0, 0
end

function M.work_score_range(lo, hi, player_lv)
  local min_b, max_b = M.labor_world_bonus(player_lv)
  local min_v = math.min(100, (tonumber(lo) or 0) + min_b)
  local max_v = math.min(100, (tonumber(hi) or 0) + max_b)
  return min_v, max_v
end

M.WORK_JOBS = {1, 2, 3, 4, 5, 6, 7, 9, 11}
local WORK_JOB_VALID = {}
for _, jid in ipairs(M.WORK_JOBS) do WORK_JOB_VALID[jid] = true end

-- 解析目标工种列表：兼容单数字、逗号/空格分隔字符串或数字数组；按 M.WORK_JOBS 顺序去重返回 (list, set)。
function M.parse_work_jobs(raw)
  local found = {}
  if type(raw) == "number" then
    local id = math.floor(raw)
    if WORK_JOB_VALID[id] then found[id] = true end
  elseif type(raw) == "table" then
    for _, v in ipairs(raw) do
      local id = tonumber(v)
      if id then
        id = math.floor(id)
        if WORK_JOB_VALID[id] then found[id] = true end
      end
    end
  elseif type(raw) == "string" then
    for tok in raw:gmatch("%d+") do
      local id = tonumber(tok)
      if id then
        id = math.floor(id)
        if WORK_JOB_VALID[id] then found[id] = true end
      end
    end
  end
  local list = {}
  for _, jid in ipairs(M.WORK_JOBS) do
    if found[jid] then list[#list + 1] = jid end
  end
  return list, found
end

function M.format_work_jobs(raw)
  local list = M.parse_work_jobs(raw)
  local parts = {}
  for i, jid in ipairs(list) do parts[i] = tostring(jid) end
  return table.concat(parts, ",")
end

function M.work_recommended_score(job_spec, player_lv)
  local list = M.parse_work_jobs(job_spec)
  if #list == 0 then return 0, 0, {} end
  local by_job = {}
  local work_rows = load_work()
  local best_max, best_min = 0, math.huge
  for _, jid in ipairs(list) do
    local best = 0
    for _, row in ipairs(work_rows) do
      if row[1] == jid then
        local _, maximum = M.work_score_range(row[3], row[4], player_lv)
        if maximum > best then best = maximum end
      end
    end
    by_job[jid] = best
    if best > best_max then best_max = best end
    if best > 0 and best < best_min then best_min = best end
  end
  if best_min == math.huge then best_min = 0 end
  return best_max, best_min, by_job
end

function M.work_max_spec(player_lv)
  local lv = math.max(0, math.floor(tonumber(player_lv) or 0))
  if lv <= 0 then return "" end
  local parts = {}
  for _, jid in ipairs(M.WORK_JOBS) do
    local best = M.work_recommended_score(jid, lv)
    if best > 0 then
      parts[#parts + 1] = string.format("%d:%d", jid, best)
    end
  end
  return table.concat(parts, ",")
end

local spawn_counts_cache = nil

-- 统计各物种在全图（100/101 等）的非 NPC 真实野外刷怪点数量
local function get_spawn_counts()
  if not spawn_counts_cache then
    spawn_counts_cache = {}
    for _, row in ipairs(load_points()) do
      if row[2] ~= "w" then
        local pid = row[6]
        if pid then
          spawn_counts_cache[pid] = (spawn_counts_cache[pid] or 0) + 1
        end
      end
    end
  end
  return spawn_counts_cache
end

-- 方案 A：按各工种真实野外可刷高档自动计算筛选门槛。
-- 从该工种野外可刷最高档往下累加真实刷怪点数，取首个累计点位 >= 3 的档位上限；
-- 既精准锁定顶配主力（浇水 88、采矿 83、照料 93 等），又自动避开理论上限无野外点或仅 1 个首领点的死档（如耕作 83、燃火 88、伐木 78）。
function M.work_auto_min_score(job_id, player_lv)
  local jid = tonumber(job_id) or 0
  local lv = math.max(0, math.floor(tonumber(player_lv) or 0))
  if jid <= 0 or lv <= 0 then return 0 end
  local spawns = get_spawn_counts()
  local tiers = {}
  local tier_keys = {}
  local best_any = 0
  for _, row in ipairs(load_work()) do
    if row[1] == jid then
      local _, maximum = M.work_score_range(row[3], row[4], lv)
      if maximum > best_any then best_any = maximum end
      local cnt = spawns[row[2]] or 0
      if cnt > 0 then
        if not tiers[maximum] then
          tiers[maximum] = 0
          tier_keys[#tier_keys + 1] = maximum
        end
        tiers[maximum] = tiers[maximum] + cnt
      end
    end
  end
  if #tier_keys == 0 then return best_any end
  table.sort(tier_keys, function(a, b) return a > b end)
  local acc = 0
  for _, hi in ipairs(tier_keys) do
    acc = acc + (tiers[hi] or 0)
    if acc >= 3 then
      return hi
    end
  end
  return tier_keys[#tier_keys]
end

-- 解析按工种单独配置的分数线（如 "5:83,6:88,7:83"）
function M.parse_work_job_scores(raw)
  local map = {}
  if type(raw) == "table" then
    for k, v in pairs(raw) do
      local jid = tonumber(k)
      local sc = tonumber(v)
      if jid and WORK_JOB_VALID[math.floor(jid)] and sc and sc >= 1 then
        map[math.floor(jid)] = math.min(100, math.floor(sc))
      end
    end
    return map
  end
  if type(raw) ~= "string" or raw == "" then return map end
  for js, ss in raw:gmatch("(%d+)%s*:%s*(%d+)") do
    local jid, sc = tonumber(js), tonumber(ss)
    if jid and WORK_JOB_VALID[jid] and sc and sc >= 1 then
      map[jid] = math.min(100, math.floor(sc))
    end
  end
  return map
end

M.WORK_JOB_NAMES = {
  [1] = "燃火", [2] = "手工", [3] = "伐木", [4] = "元素",
  [5] = "耕作", [6] = "浇水", [7] = "采矿", [9] = "照料", [11] = "锻造",
}

function M.format_work_thresholds(work_jobs, thresholds)
  local list = M.parse_work_jobs(work_jobs)
  local parts = {}
  for _, jid in ipairs(list) do
    local sc = thresholds and tonumber(thresholds[jid]) or 0
    if sc and sc > 0 then
      parts[#parts + 1] = string.format("%d:%d", jid, math.floor(sc))
    end
  end
  return table.concat(parts, ",")
end

function M.format_work_thresholds_label(work_jobs, thresholds, is_auto)
  local list = M.parse_work_jobs(work_jobs)
  local parts = {}
  for _, jid in ipairs(list) do
    local sc = thresholds and tonumber(thresholds[jid]) or 0
    if sc and sc > 0 then
      local name = M.WORK_JOB_NAMES[jid] or ("工种" .. tostring(jid))
      if is_auto then
        parts[#parts + 1] = string.format("%s %d档", name, math.floor(sc))
      else
        parts[#parts + 1] = string.format("%s≥%d", name, math.floor(sc))
      end
    end
  end
  return table.concat(parts, "、")
end

-- 计算每个已选工种实际生效的筛选/固定留存门槛表 { [jid] = score }。
-- score_mode == "auto"：按方案 A 自动取各工种野外可刷高档；
-- score_mode == "manual"：优先用 work_job_scores 中对应工种分数；未单独保存的工种与工具箱 UI 展示保持一致，
-- 优先回退当前世界可刷高档，星识等级未就绪时再回退 fallback_min_score（兼容老配置）。
function M.resolve_work_thresholds(work_jobs, player_lv, score_mode, job_scores_raw, fallback_min_score)
  local list = M.parse_work_jobs(work_jobs)
  local out = {}
  local lv = math.max(0, math.floor(tonumber(player_lv) or 0))
  local manual_map = M.parse_work_job_scores(job_scores_raw)
  local fb = tonumber(fallback_min_score) or 0
  if score_mode == "manual" then
    for _, jid in ipairs(list) do
      local sc = manual_map[jid]
      if not sc or sc <= 0 then
        local auto_sc = lv > 0 and M.work_auto_min_score(jid, lv) or 0
        if auto_sc > 0 then
          sc = auto_sc
        else
          sc = fb > 0 and fb or 60
        end
      end
      out[jid] = math.max(1, math.min(100, math.floor(sc)))
    end
  else
    for _, jid in ipairs(list) do
      if lv > 0 then
        out[jid] = M.work_auto_min_score(jid, lv)
      else
        out[jid] = fb > 0 and math.floor(fb) or 0
      end
    end
  end
  return out
end

-- 获取指定工种（支持单选或多选）的奇波 pet_id 集合。
-- player_lv 为实时星识等级；min_score_or_map 支持统一数字或按工种映射表 { [jid] = score }。
function M.work_pet_set(job_spec, player_lv, min_score_or_map)
  local set = {}
  local list, job_set = M.parse_work_jobs(job_spec)
  if #list == 0 then return set end
  local lv = tonumber(player_lv) or 0
  local is_map = type(min_score_or_map) == "table"
  local scalar_threshold = (not is_map) and (tonumber(min_score_or_map) or 0) or 0
  for _, row in ipairs(load_work()) do
    local jid = row[1]
    if job_set[jid] then
      local lo, hi = tonumber(row[3]) or 0, tonumber(row[4]) or 0
      local threshold = is_map and (tonumber(min_score_or_map[jid]) or 0) or scalar_threshold
      local keep = true
      if threshold > 0 and lv > 0 then
        local _, max_score = M.work_score_range(lo, hi, lv)
        keep = max_score >= threshold
      end
      if keep then
        local prev = set[row[2]]
        if not prev or hi > prev.hi then
          set[row[2]] = { lo = lo, hi = hi, size = row[5], name = row[6] }
        end
      end
    end
  end
  return set
end

-- 距离平方（水平+垂直）
local function dist2(ax, ay, az, bx, by, bz)
  local dx, dy, dz = ax - bx, ay - by, az - bz
  return dx * dx + dy * dy + dz * dz
end

-- 解析 boss_live_points() 返回的 TSV（兼容旧 4 列与新 10 列格式）
function M.parse_live_bosses(raw)
  local fixed, daily = {}, {}
  if type(raw) ~= "string" or raw == "" then return fixed, daily end
  for line in raw:gmatch("[^\r\n]+") do
    local f = {}
    for col in (line .. "\t"):gmatch("([^\t]*)\t") do
      f[#f + 1] = col
    end
    local lx, ly, lz = tonumber(f[1]), tonumber(f[2]), tonumber(f[3])
    if lx and ly and lz then
      local is_daily = (f[4] == "1")
      local has_ext = (#f >= 8)
      local alive = (not has_ext) or (tonumber(f[5]) == 1)
      local remain = has_ext and (tonumber(f[6]) or 0) or (is_daily and 1 or 5)
      local max_daily = has_ext and (tonumber(f[7]) or (is_daily and 1 or 5)) or (is_daily and 1 or 5)
      local cooldown = has_ext and (tonumber(f[8]) or 0) or 0
      local enemy_id = has_ext and (tonumber(f[9]) or 0) or 0
      local name = (has_ext and f[10] and f[10] ~= "") and f[10] or (is_daily and "每日首领" or "")
      local rec = {
        x = lx, y = ly, z = lz,
        daily = is_daily,
        alive = alive,
        remain = remain,
        max_daily = max_daily,
        cooldown = cooldown,
        enemy_id = enemy_id,
        name = name,
      }
      if is_daily then
        daily[#daily + 1] = rec
      else
        fixed[#fixed + 1] = rec
      end
    end
  end
  return fixed, daily
end

local function find_nearest_boss(list, x, y, z, r2)
  local best, best_d = nil, r2
  for _, p in ipairs(list) do
    local d = dist2(p.x, p.y, p.z, x, y, z)
    if d <= best_d then
      best = p
      best_d = d
    end
  end
  return best
end

-- 统计当前地图目标首领的实时存活/冷却/剩余挑战次数情况（用于首领巡回连刷清次与自动收工）
function M.boss_route_summary(world_id, opts, live_boss_raw)
  opts = opts or {}
  local pts = load_points()
  local keywords = M.boss_keywords(opts)
  local live_fixed, live_daily = M.parse_live_bosses(live_boss_raw)
  local has_live_fixed = (#live_fixed > 0)
  local has_live = (has_live_fixed or #live_daily > 0)
  local out = {
    alive_count = 0,
    cooling_count = 0,
    exhausted_count = 0,
    total_bosses_left = 0,
    total_remain = 0,
    min_cooldown = 0,
    has_live_data = has_live,
  }
  local seen = {}
  local function record_boss(rec)
    if rec.remain <= 0 then
      out.exhausted_count = out.exhausted_count + 1
      return
    end
    out.total_bosses_left = out.total_bosses_left + 1
    out.total_remain = out.total_remain + rec.remain
    if rec.alive then
      out.alive_count = out.alive_count + 1
    else
      out.cooling_count = out.cooling_count + 1
      if rec.cooldown > 0 and (out.min_cooldown == 0 or rec.cooldown < out.min_cooldown) then
        out.min_cooldown = rec.cooldown
      end
    end
  end
  for _, row in ipairs(pts) do
    if row[1] == world_id and row[2] == "b" then
      local pet_id, name = row[6], row[9]
      local is_myth = M.is_mythical_boss(pet_id)
      local include_row
      if opts.mode == "tour" then
        if is_myth then
          include_row = (opts.tour_mythical == true) and not (opts.mythical_exhausted and not opts.boss_kill_normal)
        else
          include_row = (opts.tour_boss == true) and M.matches_keywords(keywords, name, pet_id)
        end
      else
        -- 兼容旧 boss 模式：全首领模式受独立开关 boss_include_mythical 控制，白名单模式按勾选决定
        include_row = M.boss_mythical_allowed(pet_id, name, keywords, opts) and M.matches_keywords(keywords, name, pet_id)
      end
      if include_row then
        if has_live_fixed then
          local rec = find_nearest_boss(live_fixed, row[3], row[4], row[5], 18 * 18)
          if rec and not seen[rec] then
            seen[rec] = true
            record_boss(rec)
          end
        else
          out.alive_count = out.alive_count + 1
          out.total_bosses_left = out.total_bosses_left + 1
          out.total_remain = out.total_remain + 5
        end
      end
    end
  end
  for _, dp in ipairs(live_daily) do
    if dp.alive and dp.remain > 0 and (M.boss_daily_allowed(keywords) or M.matches_keywords(keywords, dp.name, 0)) then
      record_boss(dp)
    end
  end
  return out
end

-- 获取指定大地图（world_id == 0 或 nil 表示 100+101 双大世界）全部野外非 NPC 物种 ID 逗号串，供补图鉴批量查询进度
function M.world_species_csv(world_id)
  local wid = tonumber(world_id) or 0
  local seen, list = {}, {}
  for _, row in ipairs(load_points()) do
    local w = row[1]
    local match_w = (wid > 0 and w == wid) or (wid <= 0 and (w == 100 or w == 101))
    if match_w and row[2] ~= "w" then
      local pid = tonumber(row[6]) or 0
      if pid > 0 and not seen[pid] then
        seen[pid] = true
        list[#list + 1] = tostring(pid)
      end
    end
  end
  return table.concat(list, ",")
end

-- 解析 game_bridge.dex_incomplete_pets() 返回字符串（"ok:500023,500214" / "ok:" / "unavailable"）
-- 返回 (has_data, incomplete_set, count)
function M.parse_dex_incomplete(raw)
  if type(raw) ~= "string" then return false, nil, 0 end
  local body = raw:match("^ok:(.*)$")
  if body == nil then return false, nil, 0 end
  local set, cnt = {}, 0
  for tok in body:gmatch("%d+") do
    local pid = tonumber(tok)
    if pid and pid > 0 and not set[pid] then
      set[pid] = true
      cnt = cnt + 1
    end
  end
  return true, set, cnt
end

-- 按最近邻贪心规划巡回点位
-- mode: "route" | "boss" | "work" | "dex"
-- live_boss_raw（可选）：传入游戏实机首领状态 TSV，所有巡回模式均自动跳过今日 0/5 耗尽或冷却中的首领点；
-- dex_incomplete_raw（可选）：补图鉴模式传入当前账号未满图鉴物种（"ok:..."），仅规划未满图鉴物种点位。
function M.build_route(world_id, mode, px, py, pz, opts, live_boss_raw, dex_incomplete_raw)
  opts = opts or {}
  local pts = load_points()
  local keywords = (mode == "boss") and M.boss_keywords(opts) or M.parse_keywords(opts.keywords)
  local boss_kw = (mode == "boss" or mode == "tour") and M.boss_keywords(opts) or {}
  local work_set = nil
  if mode == "work" then
    local thresholds = opts.work_thresholds
    if not thresholds and opts.work_score_mode then
      thresholds = M.resolve_work_thresholds(
        opts.work_jobs or opts.work_job, opts.work_player_lv,
        opts.work_score_mode, opts.work_job_scores, opts.work_min_score)
    end
    work_set = M.work_pet_set(opts.work_jobs or opts.work_job, opts.work_player_lv, thresholds or opts.work_min_score)
  end
  local has_dex_filter, dex_set = false, nil
  if mode == "dex" or (mode == "tour" and opts.tour_dex) then
    has_dex_filter, dex_set = M.parse_dex_incomplete(dex_incomplete_raw ~= nil and dex_incomplete_raw or opts.dex_incomplete_raw)
  end
  local candidates = {}

  -- 解析游戏实机首领状态（仅当有 live_fixed 时才按固定首领实时数据过滤，避免单只每日首领误删全部固定首领）
  local live_fixed, live_daily = M.parse_live_bosses(live_boss_raw)
  local has_live_fixed = (#live_fixed > 0)

  for _, row in ipairs(pts) do
    if row[1] == world_id then
      local kind = row[2]
      local pet_id = row[6]
      local name = row[9]
      local keep = false
      local boss_rec = nil
      if mode == "tour" then
        if kind ~= "w" then
          local is_myth = M.is_mythical_boss(pet_id)
          if is_myth then
            if opts.tour_mythical and not (opts.mythical_exhausted and not opts.boss_kill_normal) then
              keep = true
            end
          elseif kind == "b" then
            if opts.tour_boss and M.matches_keywords(boss_kw, name, pet_id) then
              keep = true
            elseif opts.tour_dex and ((not has_dex_filter) or (dex_set and dex_set[pet_id] == true)) then
              keep = true
            elseif opts.tour_species and #keywords > 0 and M.matches_keywords(keywords, name, pet_id) then
              keep = true
            elseif opts.tour_special then
              keep = true
            end
          else
            if opts.tour_special then
              keep = true
            elseif opts.tour_dex and ((not has_dex_filter) or (dex_set and dex_set[pet_id] == true)) then
              keep = true
            elseif opts.tour_species and M.matches_keywords(keywords, name, pet_id) then
              keep = true
            end
          end
        end
      elseif mode == "boss" then
        if kind == "b" then
          keep = M.boss_mythical_allowed(pet_id, name, keywords, opts) and M.matches_keywords(keywords, name, pet_id)
        end
      elseif mode == "work" then
        -- kind == "w" 在游戏 world_spawner 表中全部为 basicType=1 的 NPC/场景装饰奇波，非野怪刷怪点、不可星结
        -- 工作奇波模式不受其他模式隐藏残留的 keywords 过滤影响
        keep = (kind ~= "w") and work_set[pet_id] ~= nil
      elseif mode == "dex" then
        if kind ~= "w" then
          keep = (not has_dex_filter) or (dex_set[pet_id] == true)
        end
      else
        -- route 模式：全图野怪刷怪点（f/r/b）按关键词过滤，排除 kind == "w" 的 NPC 摆件点位；
        -- 未显式指定幻域兽时跳过周限幻域兽点位（无异色/闪光/星彩且每周限抓 1 次）。
        if kind ~= "w" then
          if M.is_mythical_boss(pet_id) and #keywords == 0 then
            keep = false
          else
            keep = M.matches_keywords(keywords, name, pet_id)
          end
        end
      end
      if keep and kind == "b" and has_live_fixed then
        boss_rec = find_nearest_boss(live_fixed, row[3], row[4], row[5], 18 * 18)
          or find_nearest_boss(live_daily, row[3], row[4], row[5], 18 * 18)
        if boss_rec then
          if boss_rec.remain <= 0 or not boss_rec.alive then
            keep = false
          end
        elseif mode == "boss" or (mode == "tour" and not opts.tour_special and not opts.tour_dex and not opts.tour_species) then
          keep = false
        end
      end
      if keep then
        candidates[#candidates + 1] = {
          world = row[1],
          kind = kind,
          x = row[3],
          y = row[4],
          z = row[5],
          pet = pet_id,
          name = name,
          map_id = (mode == "work") and M.work_point_map_id(world_id, row[3], row[4], row[5]) or nil,
          boss_remain = boss_rec and boss_rec.remain or nil,
          boss_max = boss_rec and boss_rec.max_daily or nil,
        }
      end
    end
  end

  -- 首领 / 多选巡回（勾选珍稀首领）：并入地图上存活的每日词缀首领点
  if mode == "boss" or (mode == "tour" and opts.tour_boss) then
    local bkw = (mode == "boss") and keywords or boss_kw
    for _, dp in ipairs(live_daily) do
      if dp.alive and dp.remain > 0 and (M.boss_daily_allowed(bkw) or M.matches_keywords(bkw, dp.name, 0)) then
        candidates[#candidates + 1] = {
          world = world_id,
          kind = "b",
          x = dp.x, y = dp.y, z = dp.z,
          pet = 0,
          name = dp.name ~= "" and dp.name or "每日首领",
          boss_remain = dp.remain,
          boss_max = dp.max_daily,
        }
      end
    end
  end

  -- 质心聚类合并相邻点位：保证簇内每个成员距簇中心均 ≤ cluster_r，
  -- 既把擦过 18m 的邻近点（如蓝角刺 3 点）合并为 1 站，又保证全员落在 28m 直投圈内；
  -- 同时完整保留所有成员的 map_id（map_ids），避免主点清空后漏掉同站其他已刷新点位。
  local range_v = tonumber(opts.range) or 45
  local cluster_cap = (mode == "work") and 24 or 18
  local cluster_r = math.min(cluster_cap, math.max(4, math.floor(range_v * 0.6)))
  local cluster_r2 = cluster_r * cluster_r
  local clusters = {}
  for _, c in ipairs(candidates) do
    local best_cl, best_d2 = nil, math.huge
    for _, cl in ipairs(clusters) do
      if cl.kind == c.kind then
        local n = #cl.members + 1
        local nx = (cl.sum_x + c.x) / n
        local ny = (cl.sum_y + c.y) / n
        local nz = (cl.sum_z + c.z) / n
        local ok = (dist2(c.x, c.y, c.z, nx, ny, nz) <= cluster_r2)
        if ok then
          for _, mem in ipairs(cl.members) do
            if dist2(mem.x, mem.y, mem.z, nx, ny, nz) > cluster_r2 then
              ok = false
              break
            end
          end
        end
        if ok then
          local d2 = dist2(c.x, c.y, c.z, cl.cx, cl.cy, cl.cz)
          if d2 < best_d2 then
            best_d2 = d2
            best_cl = cl
          end
        end
      end
    end
    if best_cl then
      best_cl.members[#best_cl.members + 1] = c
      best_cl.sum_x = best_cl.sum_x + c.x
      best_cl.sum_y = best_cl.sum_y + c.y
      best_cl.sum_z = best_cl.sum_z + c.z
      local n = #best_cl.members
      best_cl.cx = best_cl.sum_x / n
      best_cl.cy = best_cl.sum_y / n
      best_cl.cz = best_cl.sum_z / n
    else
      clusters[#clusters + 1] = {
        kind = c.kind,
        members = { c },
        sum_x = c.x, sum_y = c.y, sum_z = c.z,
        cx = c.x, cy = c.y, cz = c.z,
      }
    end
  end

  local merged = {}
  for _, cl in ipairs(clusters) do
    local members = cl.members
    local rep = members[1]
    if #members == 1 then
      if rep.map_id and rep.map_id > 0 then
        rep.map_ids = { rep.map_id }
      end
      rep.cluster_size = 1
      merged[#merged + 1] = rep
    else
      -- 多成员簇：水平坐标取质心，高度 y 与代表元数据取离质心最近的成员以保证地形安全
      local nearest, near_d2 = rep, math.huge
      local map_ids, seen_mid = {}, {}
      for _, mem in ipairs(members) do
        local md2 = (mem.x - cl.cx) * (mem.x - cl.cx) + (mem.z - cl.cz) * (mem.z - cl.cz)
        if md2 < near_d2 then
          near_d2 = md2
          nearest = mem
        end
        local mid = tonumber(mem.map_id)
        if mid and mid > 0 and not seen_mid[mid] then
          seen_mid[mid] = true
          map_ids[#map_ids + 1] = math.floor(mid)
        end
      end
      table.sort(map_ids)
      merged[#merged + 1] = {
        world = nearest.world,
        kind = nearest.kind,
        x = cl.cx,
        y = nearest.y,
        z = cl.cz,
        pet = nearest.pet,
        name = nearest.name,
        map_id = map_ids[1],
        map_ids = (#map_ids > 0) and map_ids or nil,
        cluster_size = #members,
        boss_remain = nearest.boss_remain,
        boss_max = nearest.boss_max,
      }
    end
  end

  -- 最近邻贪心生成初始路线 + 开放路径 2-opt 消除折返交叉
  local route = {}
  local sx, sy, sz = px or 0, py or 0, pz or 0
  local cx, cy, cz = sx, sy, sz
  while #merged > 0 do
    local best_i, best_d = 1, math.huge
    for i, node in ipairs(merged) do
      local d = dist2(cx, cy, cz, node.x, node.y, node.z)
      if d < best_d then
        best_d = d
        best_i = i
      end
    end
    local pick = table.remove(merged, best_i)
    route[#route + 1] = pick
    cx, cy, cz = pick.x, pick.y, pick.z
  end

  local n = #route
  if n >= 4 and n <= 260 then
    local function seg_dist(ax, ay, az, bx, by, bz)
      return math.sqrt(dist2(ax, ay, az, bx, by, bz))
    end
    for _ = 1, 20 do
      local improved = false
      for i = 1, n - 1 do
        local px0, py0, pz0
        if i == 1 then
          px0, py0, pz0 = sx, sy, sz
        else
          local prev = route[i - 1]
          px0, py0, pz0 = prev.x, prev.y, prev.z
        end
        local a = route[i]
        for j = i + 1, n do
          local b = route[j]
          local cur_len = seg_dist(px0, py0, pz0, a.x, a.y, a.z)
          local new_len = seg_dist(px0, py0, pz0, b.x, b.y, b.z)
          if j < n then
            local nxt = route[j + 1]
            cur_len = cur_len + seg_dist(b.x, b.y, b.z, nxt.x, nxt.y, nxt.z)
            new_len = new_len + seg_dist(a.x, a.y, a.z, nxt.x, nxt.y, nxt.z)
          end
          if new_len + 1e-3 < cur_len then
            local l, r = i, j
            while l < r do
              route[l], route[r] = route[r], route[l]
              l = l + 1
              r = r - 1
            end
            a = route[i]
            improved = true
          end
        end
      end
      if not improved then break end
    end
  end
  return route
end

-- 轮间等待期插空清首领：仅在拿到实机首领状态时，挑出当前模式链路中「已刷新存活且今日仍有剩余次数」的首领点位
function M.build_boss_subroute(world_id, mode, px, py, pz, opts, live_boss_raw, dex_incomplete_raw)
  local live_fixed = M.parse_live_bosses(live_boss_raw)
  if #live_fixed == 0 then return {} end
  local full = M.build_route(world_id, mode, px, py, pz, opts, live_boss_raw, dex_incomplete_raw)
  local out = {}
  for _, node in ipairs(full) do
    if node.kind == "b" and (node.boss_remain or 0) > 0 then
      out[#out + 1] = node
    end
  end
  return out
end

-- 解析 scan_monsters 返回的 TSV 行
function M.parse_monsters(raw)
  local list = {}
  if type(raw) ~= "string" or raw == "" then return list end
  for line in raw:gmatch("[^\r\n]+") do
    local f = {}
    for col in (line .. "\t"):gmatch("([^\t]*)\t") do
      f[#f + 1] = col
    end
    if #f >= 16 then
      list[#list + 1] = {
        eid = tonumber(f[1]) or 0,
        uuid = f[2],
        pet_id = tonumber(f[3]) or 0,
        cfg_id = tonumber(f[4]) or 0,
        special = tonumber(f[5]) or 0,
        is_boss = (tonumber(f[6]) or 0) == 1,
        catchable = (tonumber(f[7]) or 0) == 1,
        in_dex = (tonumber(f[8]) or 0) == 1,
        rare = (tonumber(f[9]) or 0) == 1,
        hp = tonumber(f[10]) or 0,
        max_hp = tonumber(f[11]) or 1,
        x = tonumber(f[12]) or 0,
        y = tonumber(f[13]) or 0,
        z = tonumber(f[14]) or 0,
        dist = tonumber(f[15]) or 9999,
        name = f[16] or "",
        hostile = (f[17] == nil or f[17] == "") and true or ((tonumber(f[17]) or 0) == 1),
        boss_remain = (f[18] ~= nil and f[18] ~= "") and (tonumber(f[18]) or -1) or -1,
        table_catchable = (f[19] == nil or f[19] == "") and true or ((tonumber(f[19]) or 0) == 1),
        catch_ratio = (f[20] ~= nil and f[20] ~= "") and (tonumber(f[20]) or 0) or 0,
        mythical_catch_avail = (f[21] == nil or f[21] == "") and true or ((tonumber(f[21]) or 1) ~= 0),
        catch_reject = (f[22] ~= nil and f[22] ~= "") and (tonumber(f[22]) or -1) or -1,
      }
    end
  end
  table.sort(list, function(a, b)
    if a.special ~= b.special then return a.special > b.special end
    return a.dist < b.dist
  end)
  return list
end

-- 稀有度标签
function M.special_label(sp)
  if sp == 1 then return "异色" end
  if sp == 2 then return "闪光" end
  if sp == 3 then return "闪光异色" end
  if sp == 4 then return "星彩" end
  if sp == 5 then return "闪光星彩" end
  return "普通"
end

-- 稀有度过滤器：
-- filter: "all" | "special" (异色/闪光/星彩) | "flash_astral" (仅闪光与星彩)
function M.rarity_ok(mon, filter)
  if filter == "special" then return mon.special > 0 or mon.rare end
  if filter == "flash_astral" then return mon.special >= 2 end
  return true
end

-- 全部星结卡档位（不含仅用于纯闪光特殊处理的幻彩卡 1000091，幻彩可手动加入优先级列表）
-- 按游戏稀有度档位分组：普通 → 奇特/精美 → 珍贵/出众 → 闪耀/卓然 → 鎏光/无瑕
M.CARD_ORDER_LOW_TO_HIGH = {
  1000001, 1000002, 1000007, 1000003, 1000008, 1000004, 1000006, 1000005, 1000009,
}
M.CARD_ORDER_HIGH_TO_LOW = {
  1000009, 1000005, 1000006, 1000004, 1000008, 1000003, 1000007, 1000002, 1000001,
}

function M.parse_card_priority(raw)
  local order, seen = {}, {}
  if type(raw) == "table" then raw = table.concat(raw, ",") end
  for token in tostring(raw or ""):gmatch("[^,%s;|，；]+") do
    local cid = tonumber(token)
    if cid then cid = math.floor(cid) end
    if cid and cid > 0 and not seen[cid] then
      seen[cid] = true
      order[#order + 1] = cid
    end
  end
  return order
end

-- 解析最终用卡顺序：
-- 1. 配置了优先级列表时，严格按列表从上到下选择，不额外混入未列出的卡；
-- 2. 列表为空时兼容旧版单卡配置，并把该卡放到默认顺序最前面。
function M.effective_card_order(raw_priority, legacy_id, is_special)
  local explicit = M.parse_card_priority(raw_priority)
  if #explicit > 0 then return explicit end
  local order, seen = {}, {}
  local function add(cid)
    cid = tonumber(cid) or 0
    if cid > 0 and not seen[cid] then
      seen[cid] = true
      order[#order + 1] = cid
    end
  end
  add(legacy_id)
  local defaults = is_special and M.CARD_ORDER_HIGH_TO_LOW or M.CARD_ORDER_LOW_TO_HIGH
  for _, cid in ipairs(defaults) do add(cid) end
  return order
end

-- 判断某张星结卡是否可用于指定目标：
-- 幻彩星结卡（1000091）用于将普通色奇波（含纯闪光）染为星彩或异色；
-- 本身已有异色/星彩（special = 1/3/4/5）或无变色的周限幻域兽无法使用幻彩卡。
function M.card_usable(cid, mon)
  if tonumber(cid) == 1000091 and mon then
    local sp = tonumber(mon.special) or 0
    if sp == 1 or sp == 3 or sp == 4 or sp == 5 then
      return false
    end
    if M.is_mythical_boss(mon.pet_id) then
      return false
    end
  end
  return true
end

function M.parse_species_set(raw)
  local set = {}
  if type(raw) == "table" then
    for k, v in pairs(raw) do
      local pid = (type(k) == "number" and v == true) and math.floor(k) or tonumber(v)
      if pid then pid = math.floor(pid) end
      if pid and pid > 0 then set[pid] = true end
    end
    return set
  end
  for token in tostring(raw or ""):gmatch("[^,%s;|，；+]+") do
    local pid = tonumber(token)
    if pid then pid = math.floor(pid) end
    if pid and pid > 0 then set[pid] = true end
  end
  return set
end

function M.has_custom_shiny_rule(opts)
  if type(opts) ~= "table" then return false end
  local species = M.parse_species_set(opts.custom_shiny_species)
  if next(species) == nil then return false end
  local order = M.parse_card_priority(opts.custom_shiny_card_priority)
  return #order > 0
end

-- 判断目标是否命中「自定义纯闪光用卡」规则：
-- 仅在目标严格为纯闪光（special == 2，不含异色 1/3 或星彩 4/5）且种类命中已选清单、
-- 同时已配置自定义星结卡优先级时生效。
function M.matches_custom_shiny(mon, opts)
  if type(mon) ~= "table" or type(opts) ~= "table" then return false, nil end
  if (tonumber(mon.special) or 0) ~= 2 then return false, nil end
  local pid = tonumber(mon.pet_id) or 0
  if pid <= 0 then return false, nil end
  local species = M.parse_species_set(opts.custom_shiny_species)
  if not species[math.floor(pid)] then return false, nil end
  local order = M.parse_card_priority(opts.custom_shiny_card_priority)
  if #order == 0 then return false, nil end
  return true, order
end

-- 智能选卡：根据目标类型 + 用户配置的星结卡优先级 + 背包库存选择星结卡
-- 第二返回值 reason：命中自定义纯闪光用卡时为 "custom_shiny"；自定义卡片均无库存时返回 0, "custom_shiny_missing"（不回退）。
function M.pick_ball(mon, cards_map, cur_ball, opts)
  opts = opts or {}
  local function has(cid)
    return cid and cid > 0 and (cards_map[cid] or 0) > 0 and M.card_usable(cid, mon)
  end
  local is_custom_shiny, custom_order = M.matches_custom_shiny(mon, opts)
  if is_custom_shiny then
    for _, cid in ipairs(custom_order) do
      if has(cid) then return cid, "custom_shiny" end
    end
    return 0, "custom_shiny_missing"
  end
  -- 工作奇波模式下，普通色非稀有首领（如普通雷冠牦/普通蓝晶刺）按普通卡优先级抓捕，避免狂烧无瑕星结卡；
  -- 若出现异色/闪光/星彩或稀有奇波，仍立即走特卡优先级确保稳抓。
  local boss_uses_special = mon.is_boss and (opts.mode ~= "work")
  local special = (tonumber(mon.special) or 0) > 0 or mon.rare or boss_uses_special
  -- 纯闪光优先幻彩星结卡（1000091）：必中并染为闪光星彩/闪光异色；已有星彩或异色不可用幻彩卡
  if opts.shiny_prismatic and mon.special == 2 and has(1000091) then
    return 1000091, "shiny_prismatic"
  end
  local raw_priority = special and opts.special_card_priority or opts.normal_card_priority
  local legacy_id = special and opts.special_ball or opts.normal_ball
  local order = M.effective_card_order(raw_priority, legacy_id, special)
  for _, cid in ipairs(order) do
    if has(cid) then return cid, nil end
  end
  -- 开关开启时，优先级列表全部无库存则回退到当前手持卡；
  -- 旧版未配置优先级列表时也保留原本的手持卡回退。
  if has(cur_ball) and (opts.fallback_hand_card or #M.parse_card_priority(raw_priority) == 0) then
    return cur_ball, "fallback_hand"
  end
  return 0, "no_card"
end

-- 单目标最大星结重试次数：首领 / 异色 / 闪光 / 星彩 / 稀有奇波至少重试 12 次，避免过早放弃高价值目标
function M.effective_max_tries(mon, opts)
  local base = tonumber(opts and opts.max_tries) or 4
  if base < 1 then base = 1 end
  if mon and (mon.is_boss or (tonumber(mon.special) or 0) > 0 or mon.rare) then
    return math.max(base, 12)
  end
  return base
end

-- 判断当前实体应执行： "catch" | "kill" | "skip"
function M.decide_action(mon, mode, opts, work_set, keywords)
  -- 今日挑战次数已用完（0/5）的大世界首领直接跳过，不再压血、抓捕或击杀
  if mon.is_boss and mon.boss_remain ~= nil and mon.boss_remain == 0 then
    return "skip"
  end
  -- 非首领/非幻兽模式下遇到本周星结次数已用完的幻域兽（阿玛尔蒂亚 / 柯瑞夏），直接跳过避免反复压血强投报错
  local mythical_spent = (mon.mythical_catch_avail == false) or (mon.catch_reject == 6) or (opts and opts.mythical_exhausted == true)
  local allow_mythical = (mode == "boss") or (mode == "tour" and opts and opts.tour_mythical == true)
  if (not allow_mythical) and mon.is_boss and M.is_mythical_boss(mon.pet_id) and mythical_spent then
    return "skip"
  end
  local hostile = mon.hostile ~= false
  if mon.table_catchable == false then
    local allow_boss_kill = ((mode == "boss") or (mode == "tour" and opts and opts.tour_boss))
      and mon.is_boss and hostile and opts.boss_kill_normal and mon.special == 0
    if not allow_boss_kill then
      return "skip"
    end
  end
  if mon.dist > (opts.range or 45) then return "skip" end

  if mode == "tour" then
    if opts.once_unfiltered then
      return "catch"
    end
    -- 1. 周限幻兽（阿玛尔蒂亚 / 柯瑞夏）
    if mon.is_boss and M.is_mythical_boss(mon.pet_id) then
      if not opts.tour_mythical then return "skip" end
      if not mythical_spent then return "catch" end
      if hostile and opts.boss_kill_normal then return "kill" end
      return "skip"
    end
    -- 2. 珍稀首领 / 每日首领
    if mon.is_boss then
      if opts.tour_boss then
        local boss_kw = M.boss_keywords(opts)
        local kw_ok = (#boss_kw == 0)
          or M.matches_keywords(boss_kw, mon.name, mon.pet_id)
          or (mon.boss_remain == -1 and M.boss_daily_allowed(boss_kw))
        if kw_ok then
          if opts.rarity_filter == "all" then
            return "catch"
          elseif opts.rarity_filter == "special" and (mon.special > 0 or mon.rare) then
            return "catch"
          elseif opts.rarity_filter == "flash_astral" and mon.special >= 2 then
            return "catch"
          end
          if opts.boss_catch_work_top and M.is_top_work_boss(mon.pet_id, opts.work_player_lv) then
            return "catch"
          end
          if opts.boss_kill_normal and hostile and mon.special == 0 then
            return "kill"
          end
        end
      end
      -- 未命中首领策略时，若开启特殊奇波/补图鉴/指定奇波则按并集顺手抓
      if opts.tour_special and M.rarity_ok(mon, opts.rarity_filter == "flash_astral" and "flash_astral" or "special") then
        return "catch"
      end
      if opts.tour_dex and not mon.in_dex then
        return "catch"
      end
      if opts.tour_species and #keywords > 0 and M.matches_keywords(keywords, mon.name, mon.pet_id) then
        return "catch"
      end
      if opts.always_catch_special and mon.special > 0 then
        return "catch"
      end
      return "skip"
    end
    -- 3. 非首领大世界奇波（所有已勾选目标取并集，同目标只处理一次）
    if opts.tour_special and M.rarity_ok(mon, opts.rarity_filter == "flash_astral" and "flash_astral" or "special") then
      return "catch"
    end
    if opts.tour_dex and not mon.in_dex then
      return "catch"
    end
    if opts.tour_species and M.matches_keywords(keywords, mon.name, mon.pet_id) then
      if opts.rarity_filter == "all" or M.rarity_ok(mon, opts.rarity_filter) then
        return "catch"
      end
    end
    if opts.always_catch_special and mon.special > 0 then
      return "catch"
    end
    return "skip"
  end

  if mode == "dex" then
    if not mon.in_dex then
      return "catch"
    end
    if opts.always_catch_special and mon.special > 0 then return "catch" end
    return "skip"
  end

  if mode == "boss" then
    if not mon.is_boss then
      if opts.always_catch_special and mon.special > 0 then return "catch" end
      return "skip"
    end
    local boss_kw = (keywords and #keywords > 0) and keywords or M.boss_keywords(opts)
    -- 幻域兽（阿玛尔蒂亚 / 柯瑞夏，每周共限星结 1 次且无异色闪光）：
    -- 全首领模式受 boss_include_mythical 独立开关控制；白名单模式严格按勾选决定；
    -- 先查本周还有没有星结次数：有余次才压血星结，无余次直接击杀（不再发投卡协议）
    if M.is_mythical_boss(mon.pet_id) then
      if not M.boss_mythical_allowed(mon.pet_id, mon.name, boss_kw, opts) then
        return "skip"
      end
      if not mythical_spent then
        return "catch"
      end
      if hostile then
        return "kill"
      end
      return "skip"
    end
    -- 指定首领筛选：未命中的首领仅在特殊色且开启 always_catch_special 时顺手星结，否则跳过
    if #boss_kw > 0 and not M.matches_keywords(boss_kw, mon.name, mon.pet_id) then
      if not (mon.boss_remain == -1 and M.boss_daily_allowed(boss_kw)) then
        if opts.always_catch_special and mon.special > 0 then return "catch" end
        return "skip"
      end
    end
    -- 1. 稀有度 / 特殊形态判断
    if opts.rarity_filter == "all" then
      return "catch"
    elseif opts.rarity_filter == "special" and mon.special > 0 then
      return "catch"
    elseif opts.rarity_filter == "flash_astral" and mon.special >= 2 then
      return "catch"
    end
    -- 2. 方案 A：顶配工作首领普通色也星结（炎鬃霸主燃火93、环影猴手工88、蓝晶刺采矿83、雷冠牦采矿83）
    if opts.boss_catch_work_top and M.is_top_work_boss(mon.pet_id, opts.work_player_lv) then
      return "catch"
    end
    -- 3. 其余普通首领：勾选击杀刷新时主动击杀
    if opts.boss_kill_normal and hostile and mon.special == 0 then
      return "kill"
    end
    return "skip"
  end

  if mode == "work" then
    if opts.always_catch_special and mon.special > 0 then return "catch" end
    -- 工作奇波模式 UI 隐藏了 keywords 与 rarity_filter，不能拿其他模式残留值把目标过滤掉
    if work_set and work_set[mon.pet_id] then
      return "catch"
    end
    return "skip"
  end

  -- nearby / route
  if opts.once_unfiltered then
    return "catch"
  end
  if opts.always_catch_special and mon.special > 0 then return "catch" end
  if M.rarity_ok(mon, opts.rarity_filter) and M.matches_keywords(keywords, mon.name, mon.pet_id) then
    return "catch"
  end
  return "skip"
end

-- ---- 工作奇波实时刷新查询 ----
-- 固定工作点位（spawnerId=99010）的 worldmap 对象 id 映射在 work_points.lua；
-- 运行期把候选路线的 map_id 交给 game_bridge.work_live_points 查询服务器刷新状态：
-- active=true 且 complete=false 表示点位当前已刷新；只把已刷新的点位放进下一轮路线。

local work_points_cache = nil
local function load_work_points()
  if not work_points_cache then
    local ok, data = pcall(require, "work_points")
    work_points_cache = (ok and type(data) == "table") and data or {}
  end
  return work_points_cache
end

function M.work_point_map_id(world_id, x, y, z)
  local by_world = load_work_points()[world_id]
  if not by_world then return nil end
  local wx, wy, wz = tonumber(x), tonumber(y), tonumber(z)
  if not wx or not wy or not wz then return nil end
  return by_world[string.format("%.3f,%.3f,%.3f", wx, wy, wz)]
end

function M.node_map_ids(node)
  local ids, seen = {}, {}
  if type(node) ~= "table" then return ids end
  if type(node.map_ids) == "table" and #node.map_ids > 0 then
    for _, v in ipairs(node.map_ids) do
      local mid = tonumber(v)
      if mid and mid > 0 then
        mid = math.floor(mid)
        if not seen[mid] then
          seen[mid] = true
          ids[#ids + 1] = mid
        end
      end
    end
  else
    local mid = tonumber(node.map_id)
    if mid and mid > 0 then
      ids[1] = math.floor(mid)
    end
  end
  return ids
end

function M.work_live_query_ids(route)
  local seen, ids = {}, {}
  for _, node in ipairs(route or {}) do
    for _, mid in ipairs(M.node_map_ids(node)) do
      if not seen[mid] then
        seen[mid] = true
        ids[#ids + 1] = mid
      end
    end
  end
  table.sort(ids)
  local out = {}
  for i = 1, #ids do out[i] = tostring(ids[i]) end
  return table.concat(out, ",")
end

function M.parse_work_live_points(raw)
  local ready = {}
  if type(raw) ~= "string" then return ready end
  for id_s, state_s in raw:gmatch("(%d+):(%-?%d+)") do
    local id = tonumber(id_s)
    if id and tonumber(state_s) == 1 then ready[id] = true end
  end
  return ready
end

-- 有 map_ids 的固定工作点位只要任一成员已刷新（ready）即保留；没有 map_id 的非 99010 点位（首领/随机组等）沿用旧行为保留。
function M.filter_work_route(route, ready)
  local out = {}
  ready = ready or {}
  for _, node in ipairs(route or {}) do
    local mids = M.node_map_ids(node)
    if #mids == 0 then
      out[#out + 1] = node
    else
      local any_ready = false
      for _, mid in ipairs(mids) do
        if ready[mid] == true then
          any_ready = true
          break
        end
      end
      if any_ready then
        out[#out + 1] = node
      end
    end
  end
  return out
end

return M
