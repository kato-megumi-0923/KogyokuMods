-- game_bridge.lua
-- 返回注入到游戏 xLua 环境的脚本源码（注册在 package.loaded["__kogyoku_capture"]）
-- 整合：实体/稀有度/图鉴扫描、三段式星结事务机（含失败退卡）、锁1血/伤害光环、贴地/跨图传送、自动制卡与安全自动放生。

return [[
local M = {}

local BLOCKED_PET_ID = 500602
local BLOCKED_CFG_ID = 310670
local RARE_PET_RARITY = 8
local BOSS_DAILY_LIMIT = 5
local COLLISION_MASK = 2101249

local CARD_IDS = {
  1000001, 1000002, 1000003, 1000004, 1000005,
  1000006, 1000007, 1000008, 1000009, 1000091,
}
local CARD_NAMES = {
  [1000001] = "普通", [1000002] = "奇特", [1000003] = "珍贵", [1000004] = "闪耀",
  [1000005] = "鎏光", [1000006] = "卓然", [1000007] = "精美", [1000008] = "出众",
  [1000009] = "无瑕", [1000091] = "幻彩",
}
local function format_cards_brief(cards_spec, fallback_ball)
  local parts = {}
  if type(cards_spec) == "string" and cards_spec ~= "" then
    for id_s, cnt_s in cards_spec:gmatch("(%d+):(%d+)") do
      local cid = tonumber(id_s) or 0
      local cnt = tonumber(cnt_s) or 0
      if cid > 0 and cnt > 0 then
        local cname = CARD_NAMES[cid] or ("卡" .. tostring(cid))
        if cnt > 1 then
          parts[#parts + 1] = string.format("%s星结卡×%d", cname, cnt)
        else
          parts[#parts + 1] = cname .. "星结卡"
        end
      end
    end
  end
  if #parts > 0 then return table.concat(parts, "、") end
  local fb = tonumber(fallback_ball) or 0
  if fb > 0 then
    local cname = CARD_NAMES[fb]
    return cname and (cname .. "星结卡") or ("卡" .. tostring(fb))
  end
  return "星结卡"
end

-- 公共跨模组运行锁（与 kogyoku.gather 等共用，防互抢传送控制权）
local function get_runner_lock()
  local lk = package.loaded["__kogyoku_runner_lock"]
  if type(lk) ~= "table" then
    lk = { owner = nil, stop_fn = nil }
    package.loaded["__kogyoku_runner_lock"] = lk
  end
  return lk
end

function M.lock_acquire(owner)
  local lk = get_runner_lock()
  if lk.owner and lk.owner ~= owner then
    return "busy:" .. tostring(lk.owner)
  end
  lk.owner = owner
  lk.stop_fn = function()
    pcall(M.tp_cancel)
    pcall(M.catch_stop)
  end
  return "ok"
end

function M.lock_release(owner)
  local lk = get_runner_lock()
  if lk.owner == owner then
    lk.owner = nil
    lk.stop_fn = nil
  end
  return "ok"
end

function M.lock_owner()
  local lk = get_runner_lock()
  return tostring(lk.owner or "")
end

-- 内部状态
local hp_locks = {}        -- [entityId] = { lockId, total }
local kill_exempt_eids = {}-- [entityId] = expire_time（主动击杀普通首领时豁免 1 血锁重加）
local mythical_diag_logged = {} -- [entityId] = true（每只幻域兽首次扫描记一次次数判定日志，不刷屏）
local hero_elem_cache = {} -- [heroConfigId] = { list = { {id, skill_id, ratio}, ... }, built_at = sec }（仅缓存角色自身合法技能伤害元素，按真实倍率降序）
local target_best_strike = {} -- [targetEid] = { hero_eid, hero_cfg, id, skill_id, dealt, low_hits, updated_at }
local cleanup_op = nil     -- 进行中的 Resources.UnloadUnusedAssets 异步句柄
local last_cleanup_at = 0  -- 上次触发异步资源清理的时间戳
local rare_cache = {}      -- [petId] = bool
local enemy_info_cache = {}-- [configId] = { enemyId, petId, basePetId, canCatch, isBoss, name }
local job = nil            -- 单在途星结事务
local tp = nil             -- 地形探测与原生传送状态
local base_guids = nil     -- 启动时已有奇波基准集合（绝不放生）
local base_owner = nil
local tracked_catches = {} -- 只处理成功回包给出的入库 GUID
local release_queue = {}   -- 待批量提交放生的奇波队列（攒批提交，显著减少「材料返还」弹窗闪烁）
local pending_release = nil
local RELEASE_BATCH_MAX_WAIT_SEC = 18.0
local RELEASE_BATCH_MAX_SIZE = 20
local release_total = 0
local last_release_at = 0
local work_passed = 0
local work_missed = 0
local last_work_note = ""
local craft_cache = {}     -- [cardId] = { id, locked }
local last_craft_at = 0
local audit_events = {}
local result_run_id = ""
local result_attempt = 0
local target_card_spent = {}

local function audit(text)
  audit_events[#audit_events + 1] = text
end

local function result_event(run_id, kind, eid, name, card, score, detail, cards_spec, pet_guid)
  if not run_id or run_id == "" then return end
  local function field(value) return (tostring(value or ""):gsub("[%c]", " ")) end
  local cols = {"@result", run_id, kind, field(eid), field(name), field(card), field(score), field(detail)}
  if (cards_spec and cards_spec ~= "") or (pet_guid and pet_guid ~= "") then
    cols[#cols + 1] = field(cards_spec)
    if pet_guid and pet_guid ~= "" then
      cols[#cols + 1] = field(pet_guid)
    end
  end
  audit(table.concat(cols, "\t"))
end

function M.result_clock()
  return tostring(os and os.time and os.time() or 0)
end

function M.take_audit_events()
  local text = table.concat(audit_events, "\n")
  audit_events = {}
  return text
end

local function now_sec()
  local ok, t = pcall(function() return CS.UnityEngine.Time.realtimeSinceStartup end)
  return (ok and type(t) == "number") and t or os.clock()
end

local function safe_num(v, def)
  local n = tonumber(v)
  if not n or n ~= n or n == math.huge or n == -math.huge then return def or 0 end
  return n
end

local function clean_str(s)
  return tostring(s or ""):gsub("[\t\r\n|]", " ")
end

local function to_list(col)
  local out = {}
  if col == nil then return out end
  local ok_c, cnt = pcall(function() return col.Count end)
  if ok_c and type(cnt) == "number" then
    for i = 0, cnt - 1 do
      local ok_v, v = pcall(function() return col[i] end)
      if ok_v and v ~= nil then out[#out + 1] = v end
    end
    return out
  end
  local ok_l, len = pcall(function() return col.Length end)
  if ok_l and type(len) == "number" then
    for i = 0, len - 1 do
      local ok_v, v = pcall(function() return col[i] end)
      if ok_v and v ~= nil then out[#out + 1] = v end
    end
  end
  return out
end

local function enum_val(v)
  if type(v) == "number" then return v end
  local ok, n = pcall(function() return v:GetHashCode() end)
  if ok and type(n) == "number" then return n end
  return tonumber(v) or 0
end

local function read_float(v)
  if type(v) == "number" then return v end
  local ok, f = pcall(function()
    return CS.Lens.Gameplay.Utility.MyFloatUtility.GetFloat(v)
  end)
  if ok and type(f) == "number" then return f end
  return safe_num(v, 0)
end

local function current_world_id()
  local ok, wid = pcall(function()
    local proxy = CS.Lens.Gameplay.Modules.Azur.AzurWorld.proxyCenter
    if proxy then return proxy.curWorldId end
    local inst = CS.Lens.Gameplay.Modules.Azur.AzurWorld.Instance
    return inst and inst.CurWorldId or 0
  end)
  return (ok and safe_num(wid, 0)) or 0
end

local function is_loading()
  local ok, v = pcall(function() return CS.Azur.Gameplay.Flows.GameFlow.inLoading end)
  return ok and v == true
end

local function controlling_entity()
  local ok, handle = pcall(function()
    local EM = CS.Lens.Gameplay.Modules.BigWorld.EntityManager
    local h = EM.ControllingHeroEntity
    if h and h:IsValid() then return h end
    return EM.ControllingEntity
  end)
  if not ok or not handle then return nil, nil, nil end
  local ok_e, ent = pcall(function() return handle.entity end)
  if not ok_e or not ent then return nil, nil, nil end
  local ok_d, data = pcall(function() return ent.data end)
  if not ok_d or not data then return nil, nil, nil end
  return handle, ent, data
end

-- 严格过滤野生敌对奇波/怪物（用 C# 枚举值直接对比，避免依赖 tostring 格式）
local enum_ids = nil
local function ensure_enum_ids()
  if enum_ids then return enum_ids end
  local e = {}
  pcall(function()
    local ET = CS.Lens.Gameplay.Modules.BigWorld.EEntityType
    e.et_mon = enum_val(ET.Monster)
    e.et_kibo = enum_val(ET.KiBoMonster)
    e.et_boss = enum_val(ET.KiBoBoss)
    local CT = CS.Lens.Gameplay.Modules.BigWorld.ECampType
    e.ct_mon = enum_val(CT.Monster)
    e.ct_mon2 = enum_val(CT.Monster2)
  end)
  enum_ids = e
  return e
end

local function monster_flags(data)
  local e = ensure_enum_ids()
  local et = enum_val(data.entityType)
  local is_boss = (e.et_boss ~= nil and et == e.et_boss)
  local ct = enum_val(data.campType)
  local hostile = (e.ct_mon ~= nil and ct == e.ct_mon) or (e.ct_mon2 ~= nil and ct == e.ct_mon2)
  return is_boss, hostile
end

local function is_hostile_monster(data)
  local e = ensure_enum_ids()
  local et = enum_val(data.entityType)
  local is_boss = (e.et_boss ~= nil and et == e.et_boss)
  local is_mon = is_boss
    or (e.et_mon ~= nil and et == e.et_mon)
    or (e.et_kibo ~= nil and et == e.et_kibo)
  if not is_mon then return false, false end
  local ct = enum_val(data.campType)
  local hostile = (e.ct_mon ~= nil and ct == e.ct_mon) or (e.ct_mon2 ~= nil and ct == e.ct_mon2)
  if not hostile then return false, false end
  return true, is_boss
end

local function resolve_enemy_info(data, cfg_id)
  if cfg_id > 0 and enemy_info_cache[cfg_id] then
    return enemy_info_cache[cfg_id]
  end
  local info = { enemyId = cfg_id, petId = 0, basePetId = 0, canCatch = true, isBoss = false, catchRatio = 0, name = "" }
  pcall(function()
    local row = nil
    local ok_c, cfg = pcall(function() return data.config end)
    if ok_c and cfg then row = cfg end
    if (not row) and cfg_id > 0 then
      local T = CS.Azur.Gameplay.Table
      row = T.TDEnemyTable.GetData(cfg_id, false)
      if not row or row.id ~= cfg_id then
        local pack = T.TDEnemyPackTable.GetData(cfg_id, false)
        if pack and pack.id == cfg_id and pack.enemyId > 0 then
          row = T.TDEnemyTable.GetData(pack.enemyId, false)
          info.enemyId = safe_num(pack.enemyId, cfg_id)
        end
      end
    end
    if row then
      local ok_id, rid = pcall(function() return row.id end)
      if ok_id and safe_num(rid, 0) > 0 then info.enemyId = safe_num(rid, info.enemyId) end
      local ok_p, pid = pcall(function() return row.petId end)
      if ok_p then info.petId = safe_num(pid, 0) end
      local ok_b, bpid = pcall(function() return row:GetBasePetId() end)
      if ok_b and safe_num(bpid, 0) > 0 then
        info.basePetId = safe_num(bpid, 0)
      else
        info.basePetId = info.petId
      end
      local ok_cc, cc = pcall(function() return row:CanCatchPet() end)
      if ok_cc and cc == false then info.canCatch = false end
      local ok_et, et = pcall(function() return row.enemyType end)
      if (not ok_et) or et == nil then
        ok_et, et = pcall(function() return row:get_enemyType() end)
      end
      if ok_et and et ~= nil and enum_val(et) == 1 then
        info.isBoss = true
      end
      local ok_ch, chp = pcall(function() return row.catchHp end)
      if (not ok_ch) or chp == nil then
        ok_ch, chp = pcall(function() return row:get_catchHp() end)
      end
      local chp_n = safe_num(chp, 0)
      if ok_ch and chp_n > 0 and chp_n < 10000 then
        info.catchRatio = chp_n / 10000.0
      end
      local ok_n, label = pcall(function() return row.name and row.name.value end)
      if ok_n and type(label) == "string" and label ~= "" then
        info.name = clean_str(label)
      end
    end
  end)
  if info.petId <= 0 and info.basePetId > 0 then
    info.petId = info.basePetId
  end
  if cfg_id > 0 then enemy_info_cache[cfg_id] = info end
  return info
end

local function is_rare_species(pet_id)
  if pet_id <= 0 then return false end
  if rare_cache[pet_id] ~= nil then return rare_cache[pet_id] end
  local rare = false
  pcall(function()
    local row = CS.Azur.Gameplay.Table.TDPetTable.GetData(pet_id, false)
    if row and safe_num(row.petrare, 0) >= RARE_PET_RARITY then
      rare = true
    end
  end)
  rare_cache[pet_id] = rare
  return rare
end

-- 读取 Lua 侧图鉴数据表（L_CatalogStore 在实机稳定可用）
local function query_lua_catalog_store()
  if type(L_CatalogStore) ~= "table" then return nil, nil end
  local cmap, cdetail = nil, nil
  pcall(function()
    if type(L_CatalogStore.getAllCatalog) == "function" then
      local allC = L_CatalogStore:getAllCatalog()
      if type(allC) == "table" then
        if type(allC.petCatalogMap) == "table" then cmap = allC.petCatalogMap end
        if type(allC.petCatalog) == "table" then cdetail = allC.petCatalog end
      end
    end
  end)
  if not cdetail then
    pcall(function()
      if type(L_CatalogStore.data) == "table" and type(L_CatalogStore.data.petCatalog) == "table" then
        cdetail = L_CatalogStore.data.petCatalog
      end
    end)
  end
  if not cdetail and not cmap then return nil, nil end
  return cdetail, cmap
end

-- 查询单物种官方图鉴进度：返回 (ok, have, limit)
-- 优先读取 Lua 侧 L_CatalogStore（实机稳定），再回退 C# petMgr.m_PetStore:GetPetCatalogInfo
local function query_dex_progress(base_pet_id, cdetail_cache, has_lua_cache)
  local pid = math.floor(safe_num(base_pet_id, 0))
  if pid <= 0 then return false, 0, 0 end

  local has_lua, cdetail = has_lua_cache, cdetail_cache
  if has_lua == nil then
    local cd, cm = query_lua_catalog_store()
    cdetail = cd
    has_lua = (cd ~= nil) or (cm ~= nil)
  end
  if has_lua then
    local dt = nil
    if type(cdetail) == "table" then
      dt = cdetail[pid] or cdetail[tostring(pid)]
    end
    if type(dt) ~= "table" and type(L_CatalogStore) == "table" and type(L_CatalogStore.getPetCatalogByPetId) == "function" then
      pcall(function()
        local r = L_CatalogStore:getPetCatalogByPetId(pid)
        if type(r) == "table" then dt = r end
      end)
    end
    if type(dt) == "table" then
      local obt = safe_num(dt.obtainCount, 0)
      local rep = safe_num(dt.reportRewardTimes, 0)
      return true, math.max(obt, rep), 5
    end
    if type(cdetail) == "table" and next(cdetail) ~= nil then
      return true, 0, 5
    end
  end

  local ok_cs, have_cs, limit_cs = false, 0, 0
  pcall(function()
    local mgr = CS.Lens.Gameplay.Modules.Azur.AzurWorld.petMgr
    local store = mgr and mgr.m_PetStore
    if not store then return end
    local info = store:GetPetCatalogInfo(pid)
    if info ~= nil then
      have_cs = safe_num(info.Item1, 0)
      limit_cs = safe_num(info.Item2, 0)
      ok_cs = true
    end
  end)
  if ok_cs then
    return true, have_cs, limit_cs
  end
  return false, 0, 0
end

-- 查询官方图鉴进度：have >= limit 或 limit <= 0 视为已完成
local function dex_complete(base_pet_id)
  if base_pet_id <= 0 then return true end
  local ok, have, limit = query_dex_progress(base_pet_id)
  if ok and limit > 0 and have < limit then
    return false
  end
  return true
end

-- 批量查询未满图鉴物种集合（供「补图鉴」模式按未满图鉴精准规划路线，避免白跑已满物种）
-- 返回 "ok:<petId1>,<petId2>,..."（全满时返回 "ok:"）；若图鉴商店尚未就绪返回 "unavailable"
function M.dex_incomplete_pets(pet_ids_csv)
  local cdetail, cmap = query_lua_catalog_store()
  local has_lua = (cdetail ~= nil) or (cmap ~= nil)
  local has_cs = false
  if not has_lua then
    pcall(function()
      local mgr = CS.Lens.Gameplay.Modules.Azur.AzurWorld.petMgr
      has_cs = (mgr and mgr.m_PetStore) ~= nil
    end)
    if not has_cs then return "unavailable" end
  end

  local incomplete = {}
  local seen = {}
  local any_queried = false
  for tok in tostring(pet_ids_csv or ""):gmatch("%d+") do
    local pid = math.floor(safe_num(tok, 0))
    if pid > 0 and not seen[pid] and pid ~= BLOCKED_PET_ID then
      seen[pid] = true
      local ok, res = pcall(function()
        local show = 1
        pcall(function()
          local row = CS.Azur.Gameplay.Table.TDPetTable.GetData(pid, false)
          if row and row.iconographyshow ~= nil then
            show = safe_num(row.iconographyshow, 1)
          end
        end)
        if show == 0 then return "skip" end
        local qok, have, limit = query_dex_progress(pid, cdetail, has_lua)
        if not qok then return "nil" end
        if limit > 0 then
          if have < limit then return "need" end
          return "done"
        end
        return "done"
      end)
      if ok and (res == "need" or res == "done") then
        any_queried = true
        if res == "need" then
          incomplete[#incomplete + 1] = tostring(pid)
        end
      end
    end
  end
  if not any_queried then return "unavailable" end
  return "ok:" .. table.concat(incomplete, ",")
end

local function is_mimic(cfg_id, pet_id, name)
  if cfg_id == BLOCKED_CFG_ID or pet_id == BLOCKED_PET_ID then return true end
  if type(name) == "string" and (name:find("宝箱怪", 1, true) or name:find("ミミック", 1, true)) then
    return true
  end
  return false
end

-- 1. 世界、玩家与星结卡库存状态
function M.world_state()
  local wid = current_world_id()
  local loading = is_loading() and 1 or 0
  local px, py, pz = 0, 0, 0
  local valid = 0
  local _, _, data = controlling_entity()
  if data then
    local ok, p = pcall(function() return data:GetPosition() end)
    if ok and p then
      px, py, pz = safe_num(p.x, 0), safe_num(p.y, 0), safe_num(p.z, 0)
      valid = 1
    end
  end
  local cur_ball = 0
  pcall(function()
    local mgr = CS.Lens.Gameplay.Modules.Azur.AzurWorld.PetCatchManagerMgr
    if mgr then cur_ball = safe_num(mgr:GetCurrentCatchBallId(), 0) end
  end)
  local cards = {}
  pcall(function()
    local bag = CS.Lens.Gameplay.Modules.Azur.AzurWorld.BagMgr
    if bag then
      for _, cid in ipairs(CARD_IDS) do
        local cnt = safe_num(bag:getItemNumByItemId(cid), 0)
        if cnt > 0 then
          cards[#cards + 1] = string.format("%d:%d", cid, cnt)
        end
      end
    end
  end)
  local uid = 0
  pcall(function()
    local pm = CS.Lens.Gameplay.Modules.Azur.AzurWorld.playerMgr
    if pm then uid = safe_num(pm.myPlayerId, 0) end
  end)
  -- 实时读取星识等级：用于按当前世界难度加成计算工种评分上限（与工具箱图鉴·家园配置一致）。
  local player_lv = 0
  pcall(function()
    if type(L_PlayerStore) == "table" then
      local ok_lv, lv = pcall(function() return L_PlayerStore:getLv() end)
      if ok_lv and type(lv) == "number" then player_lv = math.max(0, math.floor(lv)) end
    end
  end)
  local aoi_paused = 0
  pcall(function()
    local aoi = CS.Lens.Gameplay.Modules.Azur.AzurWorld.AOI
    if aoi and aoi:IsAOIPause() then aoi_paused = 1 end
  end)
  return string.format(
    "%d|%d|%d|%.2f|%.2f|%.2f|%d|%d|%s|%d|%d",
    wid, loading, valid, px, py, pz, uid, cur_ball, table.concat(cards, ","), player_lv, aoi_paused
  )
end

-- 1b. 检测当前出战编队角色存活状态（死 1 个即触发回主城复活）
-- 返回 "<total>|<dead>|<alive>"；加载间隙尚未绑定实体时返回 "0|0|0"
function M.party_health()
  local total, dead, alive = 0, 0, 0
  pcall(function()
    local pm = CS.Lens.Gameplay.Modules.Azur.AzurWorld.playerMgr
    local pd = pm and pm.myPlayerData or nil
    local EM = CS.Lens.Gameplay.Modules.BigWorld.EntityManager
    local function inspect_handle(h, expected_id)
      if not h or not h:IsValid() then return false end
      local ent = h.entity
      local data = ent and ent.data or nil
      if not data then return false end
      local eid = math.floor(safe_num(data.entityId, 0))
      if expected_id and expected_id > 0 and eid ~= expected_id then return false end
      local is_dead = false
      if EM and eid > 0 then
        local ok_d, d = pcall(function() return EM.IsEntityDead(eid) end)
        if ok_d and d == true then is_dead = true end
      end
      local hp = nil
      pcall(function()
        local ap = data.aliveProperty
        if ap then
          local ok_t, thp = pcall(function() return read_float(ap.TotalHp) end)
          if ok_t and type(thp) == "number" then
            hp = thp
          else
            local ok_h, shp = pcall(function() return read_float(ap.hp) end)
            if ok_h and type(shp) == "number" then hp = shp end
          end
        end
      end)
      if type(hp) == "number" then
        total = total + 1
        if is_dead or hp <= 0 then
          dead = dead + 1
        else
          alive = alive + 1
        end
        return true
      elseif is_dead then
        total = total + 1
        dead = dead + 1
        return true
      end
      return false
    end

    if pd then
      local formation = pd.formationHeroes
      if formation and formation.Keys then
        local it = formation.Keys:GetEnumerator()
        for _ = 1, 8 do
          if not it:MoveNext() then break end
          local idx = it.Current
          if type(idx) == "number" and idx >= 0 then
            local slot = formation[idx]
            local hid = slot and math.floor(safe_num(slot.heroEntityId, 0)) or 0
            if hid > 0 and not slot.disable then
              local h = pd:GetHeroEntity(idx)
              inspect_handle(h, hid)
            end
          end
        end
      end
    end

    if total == 0 then
      local h = controlling_entity()
      if h then inspect_handle(h, nil) end
    end
  end)
  return string.format("%d|%d|%d", total, dead, alive)
end

local function boss_daily_remaining(wid, enemy_id)
  if (tonumber(wid) or 0) <= 0 or (tonumber(enemy_id) or 0) <= 0 then
    return -1, 0, BOSS_DAILY_LIMIT
  end
  local used = nil
  pcall(function()
    local svc = CS.Lens.Gameplay.Modules.Azur.AzurWorld.service
    local map = svc and svc.map or nil
    if map then
      used = safe_num(map:GetBossRefreshCount(wid, enemy_id), 0)
    end
  end)
  if used == nil then return -1, 0, BOSS_DAILY_LIMIT end
  return math.max(0, BOSS_DAILY_LIMIT - used), used, BOSS_DAILY_LIMIT
end

-- 2. 扫描存活野生奇波与首领（整合 RarityScan + CaptureBook + RouteCapture）
-- 注意：野生漫游奇波（wild）同样位于 EM.GetAllMonsters() 中，但阵营并非 Monster/Monster2，
--       扫描阶段不能按 hostile 丢弃，否则所有野生漫游点位（kind="w"）都无法被星结；
--       hostile 仅作为字段输出，用于限制压血/击杀/锁 1 血只作用于敌对目标。
-- 返回多行 TSV：entityId \t uuid \t petId \t configId \t special \t boss \t catchable \t inDex \t rare \t hp \t maxHp \t x \t y \t z \t dist \t name \t hostile \t bossRemain \t tableCatchable
function M.scan_monsters(max_count)
  max_count = safe_num(max_count, 256)
  local hero_h, _, hero_d = controlling_entity()
  if not hero_h or not hero_d then return "" end
  local ok_hp, hpos = pcall(function() return hero_d:GetPosition() end)
  if not ok_hp or not hpos then return "" end
  local hx, hy, hz = safe_num(hpos.x, 0), safe_num(hpos.y, 0), safe_num(hpos.z, 0)
  local cur_wid = current_world_id()

  local EM = CS.Lens.Gameplay.Modules.BigWorld.EntityManager
  local catch_mgr = nil
  pcall(function() catch_mgr = CS.Lens.Gameplay.Modules.Azur.AzurWorld.PetCatchManagerMgr end)

  local ok_l, list = pcall(function() return EM.GetAllMonsters() end)
  if not ok_l or not list then return "" end

  local rows = {}
  local items = to_list(list)
  for _, handle in ipairs(items) do
    if #rows >= max_count then break end
    pcall(function()
      if not handle or not handle:IsValid() then return end
      local ent = handle.entity
      local data = ent and ent.data
      if not data then return end
      local eid = safe_num(data.entityId, 0)
      if eid <= 0 or EM.IsEntityDead(eid) then return end
      local is_boss_b, is_hostile_b = monster_flags(data)
      local uuid = tostring(data.UUID or "0")
      if uuid == "0" or uuid == "" then return end

      local pos = data:GetPosition()
      if not pos then return end
      local x, y, z = safe_num(pos.x, 0), safe_num(pos.y, 0), safe_num(pos.z, 0)
      local dx, dy, dz = x - hx, y - hy, z - hz
      local dist = math.sqrt(dx * dx + dy * dy + dz * dz)

      local cfg_id = safe_num(data.configId, 0)
      local einfo = resolve_enemy_info(data, cfg_id)
      local pet_id = einfo.petId
      local name = clean_str(data.configName)
      if name == "" and einfo.name ~= "" then name = einfo.name end
      if is_mimic(cfg_id, pet_id, name) then return end

      local special = enum_val(data.SpecialTypeParam)
      local is_flash = false
      pcall(function() is_flash = data.IsFlash == true end)
      if special == 0 and is_flash then special = 2 end

      local catch_reject = -1
      pcall(function()
        local PCM = CS.Lens.Gameplay.Modules.BigWorld.PetCatchManager
        if PCM and PCM.CheckCatchRejectReason then
          local r = PCM.CheckCatchRejectReason(data)
          if r ~= nil then catch_reject = enum_val(r) end
        end
      end)

      local catchable = 0
      if catch_reject == 0 then
        catchable = 1
      elseif catch_reject < 0 then
        if catch_mgr then
          local ok_c, can = pcall(function() return catch_mgr:CanMonsterBeCatch(handle, hero_h) end)
          if ok_c and can then catchable = 1 end
        elseif einfo.canCatch then
          catchable = 1
        end
      end

      local hp, max_hp, hp_count = 0, 1, 1
      pcall(function()
        local ap = data.aliveProperty
        if ap then
          hp_count = math.floor(safe_num(ap.hpCount, 1))
          local multi = hp_count > 1
          hp = read_float(multi and ap.TotalHp or ap.hp)
          max_hp = read_float(multi and ap.totalMaxHp or ap.maxHp)
        end
      end)

      local in_dex = (not einfo.canCatch or dex_complete(einfo.basePetId)) and 1 or 0
      local rare = is_rare_species(pet_id) and 1 or 0
      local is_boss = (is_boss_b or einfo.isBoss or hp_count > 1) and 1 or 0
      local hostile = is_hostile_b and 1 or 0
      local boss_remain = -1
      if is_boss == 1 then
        local eid_cfg = (einfo.enemyId and einfo.enemyId > 0) and einfo.enemyId or cfg_id
        local rem = boss_daily_remaining(cur_wid, eid_cfg)
        if rem >= 0 then boss_remain = rem end
      end

      local table_catchable = einfo.canCatch and 1 or 0
      local catch_ratio = einfo.catchRatio or 0
      local is_mythical_pet = (pet_id == 500364 or pet_id == 500537)
      local mythical_avail = (catch_reject == 6) and 0 or 1
      local diag_not_catch, diag_ctype, diag_has_cnt = nil, nil, nil
      if (is_boss == 1 or is_mythical_pet) and catch_mgr then
        pcall(function()
          local ok_nc, not_catchable = pcall(function() return data:NotCanBePetcatchType() end)
          if ok_nc then diag_not_catch = not_catchable end
          if ok_nc and not_catchable == true then
            mythical_avail = 0
            return
          end
          local ok_ct, ctype = pcall(function() return data.CatchType end)
          if (not ok_ct) or ctype == nil then
            ok_ct, ctype = pcall(function() return data.catchType end)
          end
          if (not ok_ct) or ctype == nil then
            ok_ct, ctype = pcall(function() return data:get_CatchType() end)
          end
          if ok_ct and ctype ~= nil then
            diag_ctype = tostring(ctype)
            local ok_hm, has_cnt = pcall(function() return catch_mgr:HasMythicalBeastPetCatchCount(ctype) end)
            if ok_hm then diag_has_cnt = has_cnt end
            if ok_hm and has_cnt == false then
              mythical_avail = 0
            end
          end
        end)
      end
      if is_mythical_pet and not mythical_diag_logged[eid] then
        mythical_diag_logged[eid] = true
        audit(string.format("幻域兽次数检查 · 目标=%s 实体=%d 捕捉类型=%s 不可星结类型=%s 本周余次=%s 拒绝码=%d 客户端接口判定=%s",
          name, eid, tostring(diag_ctype), tostring(diag_not_catch), tostring(diag_has_cnt), catch_reject,
          mythical_avail == 1 and "未拦截" or "无余次"))
      end

      rows[#rows + 1] = string.format(
        "%d\t%s\t%d\t%d\t%d\t%d\t%d\t%d\t%d\t%.1f\t%.1f\t%.2f\t%.2f\t%.2f\t%.1f\t%s\t%d\t%d\t%d\t%.3f\t%d\t%d",
        eid, uuid, pet_id, cfg_id, special, is_boss, catchable, in_dex, rare, hp, max_hp, x, y, z, dist, name, hostile, boss_remain, table_catchable, catch_ratio, mythical_avail, catch_reject
      )
    end)
  end
  return table.concat(rows, "\n")
end

-- 2b. 扫描诊断：仅在空扫或手动点击刷新扫描时调用一次，定位 GetAllMonsters / GetAllAliveEntity 实机状态
function M.scan_diag()
  local EM = CS.Lens.Gameplay.Modules.BigWorld.EntityManager
  local ok_m, mlist = pcall(function() return EM.GetAllMonsters() end)
  local mitems = (ok_m and mlist) and to_list(mlist) or {}
  local ok_a, alist = pcall(function() return EM.GetAllAliveEntity() end)
  local aitems = (ok_a and alist) and to_list(alist) or {}
  local hero_h, _, hero_d = controlling_entity()
  local hx, hy, hz = 0, 0, 0
  if hero_d then
    local ok_hp, hpos = pcall(function() return hero_d:GetPosition() end)
    if ok_hp and hpos then hx, hy, hz = safe_num(hpos.x, 0), safe_num(hpos.y, 0), safe_num(hpos.z, 0) end
  end
  local valid_m, dead_m, no_data_m, no_uuid_m, err_m = 0, 0, 0, 0, 0
  local first_err = ""
  local samples = {}
  for _, h in ipairs(mitems) do
    local ok, err = pcall(function()
      if not h or not h:IsValid() then return end
      local ent = h.entity
      local d = ent and ent.data
      if not d then no_data_m = no_data_m + 1; return end
      local eid = safe_num(d.entityId, 0)
      if eid <= 0 or EM.IsEntityDead(eid) then dead_m = dead_m + 1; return end
      local uuid = tostring(d.UUID or "0")
      if uuid == "0" or uuid == "" then no_uuid_m = no_uuid_m + 1; return end
      valid_m = valid_m + 1
      if #samples < 4 then
        local pos = d:GetPosition()
        local dist = -1
        if pos then
          local dx, dy, dz = safe_num(pos.x, 0) - hx, safe_num(pos.y, 0) - hy, safe_num(pos.z, 0) - hz
          dist = math.sqrt(dx * dx + dy * dy + dz * dz)
        end
        local is_b, is_h = monster_flags(d)
        local cfg_id = safe_num(d.configId, 0)
        local ei = resolve_enemy_info(d, cfg_id)
        samples[#samples + 1] = string.format("%s(eid=%d,pet=%d,h=%s,b=%s,d=%.1f)",
          clean_str(d.configName ~= "" and d.configName or ei.name), eid, ei.petId, tostring(is_h), tostring(is_b), dist)
      end
    end)
    if not ok then
      err_m = err_m + 1
      if first_err == "" then first_err = clean_str(err) end
    end
  end
  return string.format("monsters=%d(valid=%d,dead=%d,nodata=%d,nouuid=%d,err=%d) alive=%d err1=%s samples=[%s]",
    #mitems, valid_m, dead_m, no_data_m, no_uuid_m, err_m, #aitems, first_err, table.concat(samples, "; "))
end

-- 3. 残血锁 1 HP（KeepOneHp）与当前编队角色真实高倍率技能安全压血/击杀（严禁硬编码外部元素或借用非上阵角色元素）
-- 已知角色高倍率技能/元素候选对（与一键刷怪同源，使用前严格校验本角色已学技能等级、有效伤害配置与表内真实倍率）
local HERO_SKILL_CANDIDATES = {
  [101003] = {{10100313, 101003122}, {10100326, 101003131}, {10100313, 101003118}, {10100325, 101003191}, {10100303, 101003037}},
  [101007] = {{10100713, 101007150}, {10100713, 101007120}, {10100713, 101007224}, {10100713, 101007222}, {10100704, 101007152}},
  [101008] = {{10100813, 101008190}, {10100813, 101008084}, {10100813, 101008081}, {10100843, 101008184}, {10100812, 101008033}, {10100801, 101008000}, {10100803, 101008011}},
  [101010] = {{10101013, 101010166}, {10101013, 101010165}, {10101013, 101010204}, {10101013, 101010202}, {10101004, 101010195}},
  [101014] = {{10101422, 101014097}, {10101413, 101014039}, {10101411, 101014003}, {10101404, 101014078}, {10101403, 101014026}},
  [102001] = {{10200113, 102001123}, {10200112, 102001115}, {10200126, 102001138}, {10200111, 102001048}, {10200101, 102001002}},
  [103002] = {{10300213, 103002184}, {10300213, 103002267}, {10300221, 103002170}, {10300213, 103002185}, {10300201, 103002000}},
  [104001] = {{10400113, 104001011}, {10400113, 104001572}, {10400103, 104001610}, {10400103, 104001609}, {10400104, 104001071}},
  [107001] = {{10700113, 107001233}, {10700126, 107001244}, {10700113, 107001241}, {10700113, 107001237}, {10700101, 107001001}},
  [107002] = {{10700213, 107002290}, {10700226, 107002249}, {10700211, 107002125}, {10700202, 107002248}, {10700201, 107002137}},
  [107003] = {{10700326, 107003199}, {10700313, 107003424}, {10700313, 107003150}, {10700310, 107003423}, {10700302, 107003008}},
  [108001] = {{10800113, 108001263}, {10800121, 108001261}, {10800113, 108001266}, {10800110, 108001186}, {10800103, 108001103}},
  [108002] = {{10800213, 108002041}, {10800242, 108002253}, {10800210, 108002253}, {10800210, 108002238}, {10800203, 108002008}},
  [108003] = {{10800342, 108003126}, {10800313, 108003136}, {10800326, 108003132}, {10800311, 108003077}, {10800301, 108003002}},
  [108005] = {{10800513, 108005152}, {10800513, 108005154}, {10800522, 108005086}, {10800513, 108005158}, {10800502, 108005004}},
  [109001] = {{10900110, 109001112}, {10900113, 109001173}, {10900111, 109001288}, {10900113, 109001133}, {10900102, 109001018}},
  [109002] = {{10900241, 109002439}, {10900241, 109002394}, {10900213, 109002371}, {10900241, 109002377}, {10900201, 109002221}},
  [111001] = {{11100126, 111001214}, {11100113, 111001334}, {11100113, 111001333}, {11100113, 111001252}, {11100102, 111001006}},
  [112001] = {{11200126, 112001251}, {11200113, 112001265}, {11200113, 112001261}, {11200112, 112001061}, {11200105, 112001032}},
  [112002] = {{11200226, 112002053}, {11200212, 112002075}, {11200211, 112002022}, {11200213, 112002105}, {11200201, 112002000}},
  [199001] = {{19900113, 199001072}, {19900113, 199001071}, {19900113, 199001130}, {19900113, 199001129}, {19900103, 199001017}},
  [199002] = {{19900213, 199002101}, {19900213, 199002088}, {19900213, 199002119}, {19900213, 199002118}, {19900203, 199002013}},
  [199003] = {{19900326, 199003137}, {19900313, 199003063}, {19900313, 199003061}, {19900313, 199003424}, {19900301, 199003001}},
  [199008] = {{19900813, 199008040}, {19900842, 199008412}, {19900811, 199008034}, {19900826, 199008041}, {19900801, 199008000}},
}

local function is_damage_element_cfg(co)
  if co == nil then return false end
  local ok_v, valid = pcall(function() return co.isValid end)
  if ok_v and valid == false then return false end
  local tname = ""
  pcall(function()
    if co.runtimeType and co.runtimeType.Name then
      tname = tostring(co.runtimeType.Name)
    else
      tname = tostring(co:GetType().Name)
    end
  end)
  return tname == "ConfigTDamageElementParams"
end

local function read_element_ratio(eid, sid, lv)
  if eid <= 0 or sid <= 0 or lv <= 0 then return 0 end
  local ratio = 0
  pcall(function()
    local VT = CS.Azur.Gameplay.Table.TDSkillsubEleValueTable
    if not VT then return end
    local row = VT.GetSkillsubEleValue(eid, sid, lv)
    if not row then return end
    local vp = row.valueParam
    if not vp then return end
    local ok_r, r = pcall(function() return vp[1] end)
    if ok_r and type(r) == "number" and r > 0 then
      ratio = r
    end
  end)
  return ratio
end

local function collect_hero_damage_elements(hero_data)
  local hcfg = math.floor(safe_num(hero_data and hero_data.configId, 0))
  if hcfg <= 0 then return nil end
  local now = now_sec()
  local cached = hero_elem_cache[hcfg]
  if cached and #cached.list > 0 and (now - (cached.built_at or 0)) < 15.0 then
    return cached
  end

  local SCM = CS.Lens.Gameplay.Modules.BigWorld.SkillConfigManager
  local prefix = tostring(hcfg)
  local primary_sids, other_sids, seen_sid = {}, {}, {}
  local skill_levels = {}
  local function add_sid(sid, lv)
    sid = math.floor(safe_num(sid, 0))
    if sid <= 0 then return end
    lv = math.floor(safe_num(lv, 0))
    if lv > 0 then
      if (skill_levels[sid] or 0) < lv then skill_levels[sid] = lv end
    elseif skill_levels[sid] == nil then
      skill_levels[sid] = 1
    end
    if seen_sid[sid] then return end
    seen_sid[sid] = true
    if tostring(sid):sub(1, #prefix) == prefix then
      primary_sids[#primary_sids + 1] = sid
    else
      other_sids[#other_sids + 1] = sid
    end
  end
  pcall(function()
    local sp = hero_data.skillProperty
    if not sp then return end
    local skills = sp.skills
    if skills then
      for _, sk in ipairs(to_list(skills)) do
        if sk then
          local sid, lv = 0, 1
          pcall(function() sid = safe_num(sk.id, 0) end)
          if sid <= 0 then pcall(function() sid = safe_num(sk.skillId, 0) end) end
          pcall(function()
            local l = safe_num(sk.skillLevel, 0)
            if l > 0 then lv = l end
          end)
          if sid > 0 then add_sid(sid, lv) end
        end
      end
    end
    add_sid(sp.ultraSkillId, skill_levels[safe_num(sp.ultraSkillId, 0)] or 1)
    add_sid(sp.attackSkillId, skill_levels[safe_num(sp.attackSkillId, 0)] or 1)
  end)
  table.sort(primary_sids, function(a, b) return a > b end)
  for _, sid in ipairs(other_sids) do primary_sids[#primary_sids + 1] = sid end
  if #primary_sids == 0 then
    local default_sid = hcfg * 100 + 1
    primary_sids[1] = default_sid
    skill_levels[default_sid] = 1
  end

  local by_eid = {}
  local function try_add_elem(eid, sid)
    eid = math.floor(safe_num(eid, 0))
    sid = math.floor(safe_num(sid, 0))
    if eid <= 0 or sid <= 0 then return end
    local lv = skill_levels[sid] or 1
    local ratio = read_element_ratio(eid, sid, lv)
    local prev = by_eid[eid]
    if prev then
      if ratio > prev.ratio then
        prev.ratio = ratio
        prev.skill_id = sid
      end
      return
    end
    local ok_c, co = pcall(function()
      return SCM.GetElementExist and SCM.GetElementExist(eid) or SCM.GetElement(eid)
    end)
    if not ok_c or not is_damage_element_cfg(co) then
      ok_c, co = pcall(function() return SCM.GetElement(eid) end)
    end
    if ok_c and is_damage_element_cfg(co) then
      by_eid[eid] = { id = eid, skill_id = sid, ratio = ratio }
    end
  end

  -- 1. 优先校验本角色已知高倍率候选对（仅限已学会技能）
  local cands = HERO_SKILL_CANDIDATES[hcfg]
  if cands then
    for _, pair in ipairs(cands) do
      local sid, eid = pair[1], pair[2]
      if (skill_levels[sid] or 0) > 0 then
        try_add_elem(eid, sid)
      end
    end
  end

  -- 2. 扫描本角色全部已学技能资源映射，并统一按真实伤害倍率排名
  for _, sid in ipairs(primary_sids) do
    pcall(function()
      local rmaps = SCM.GetSkillResourceMap(sid)
      if not rmaps then return end
      for _, rm in ipairs(to_list(rmaps)) do
        if rm then
          pcall(function()
            local arr = rm.elements
            if arr then
              for _, eid in ipairs(to_list(arr)) do try_add_elem(eid, sid) end
            end
          end)
          pcall(function()
            local barr = rm.bulletElements
            if barr then
              for _, eid in ipairs(to_list(barr)) do try_add_elem(eid, sid) end
            end
          end)
        end
      end
    end)
  end

  -- 3. 若资源映射未展开，仅从已加载元素字典中补充严格匹配当前英雄前缀的伤害元素（绝不借用其他角色或怪物元素）
  if next(by_eid) == nil then
    pcall(function()
      local wm = CS.Lens.Gameplay.Modules.Azur.AzurWorld.WorldMgr
      local scm = wm and wm.m_skillConfigManager or nil
      local dict = scm and scm.m_elementParamDic or nil
      if not dict then return end
      local iter = dict:GetEnumerator()
      local fallback_sid = primary_sids[1] or (hcfg * 100 + 1)
      local checked = 0
      while iter:MoveNext() and checked < 600 do
        checked = checked + 1
        local kv = iter.Current
        local eid = math.floor(safe_num(kv and kv.Key, 0))
        local co = kv and kv.Value or nil
        if eid > 0 and tostring(eid):sub(1, #prefix) == prefix and is_damage_element_cfg(co) and not by_eid[eid] then
          by_eid[eid] = { id = eid, skill_id = fallback_sid, ratio = read_element_ratio(eid, fallback_sid, skill_levels[fallback_sid] or 1) }
        end
      end
      pcall(function() iter:Dispose() end)
    end)
  end

  local list = {}
  for _, item in pairs(by_eid) do
    list[#list + 1] = item
  end
  -- 核心修复：严格按 TDSkillsubEleValueTable 真实伤害倍率降序排序，绝不把刮痧子段排在前面
  table.sort(list, function(a, b)
    if a.ratio ~= b.ratio then return a.ratio > b.ratio end
    return a.id > b.id
  end)

  local rec = { list = list, built_at = now }
  if #list > 0 then hero_elem_cache[hcfg] = rec end
  return rec
end

local function compute_hero_power(hero_data)
  local power = 1000
  pcall(function()
    local ap = hero_data and hero_data.aliveProperty
    if not ap then return end
    local function stat(k)
      local ok, v = pcall(function() return ap:GetBattlePropertyCurrentValue(k, false, nil) end)
      return (ok and type(v) == "number") and v or 0
    end
    local atk = stat(1)
    if atk > 0 then
      local crit = math.min(1, math.max(0, stat(7) / 10000))
      local crit_mult = math.max(1, stat(8) / 10000)
      local bonus = 1 + math.max(0, stat(21)) / 10000
      power = atk * (1 + crit * (crit_mult - 1)) * bonus
    end
  end)
  return power
end

-- 收集当前编队全部存活上阵角色的高倍率合法技能（按理论单段伤害降序）；取不到编队时回退当前站场角色
local function collect_party_strikes()
  local heroes = {}
  local seen_eid = {}
  local function add_hero(h)
    if not h then return end
    local ok_v, valid = pcall(function() return h:IsValid() end)
    if not ok_v or not valid then return end
    local ok_e, ent = pcall(function() return h.entity end)
    local ok_d, data = pcall(function() return ent and ent.data end)
    if not ok_e or not ok_d or not data then return end
    local heid = math.floor(safe_num(data.entityId, 0))
    local hcfg = math.floor(safe_num(data.configId, 0))
    if heid <= 0 or hcfg <= 0 or seen_eid[heid] then return end
    local alive = true
    pcall(function()
      local ap = data.aliveProperty
      if ap and read_float(ap.TotalHp) <= 0 then alive = false end
    end)
    if not alive then return end
    seen_eid[heid] = true
    heroes[#heroes + 1] = {
      handle = h,
      eid = heid,
      cfg = hcfg,
      data = data,
      power = compute_hero_power(data),
    }
  end

  pcall(function()
    local pm = CS.Lens.Gameplay.Modules.Azur.AzurWorld.playerMgr
    local pd = pm and pm.myPlayerData or nil
    local formation = pd and pd.formationHeroes or nil
    if not formation then return end
    local iter = formation:GetEnumerator()
    local guard = 0
    while iter:MoveNext() and guard < 8 do
      guard = guard + 1
      local kv = iter.Current
      local idx = kv and kv.Key
      local slot = kv and kv.Value
      if type(idx) == "number" and idx >= 0 and slot then
        local disabled = false
        pcall(function() disabled = slot.disable == true end)
        if not disabled then
          local ok_h, hh = pcall(function() return pd:GetHeroEntity(idx) end)
          if ok_h and hh then add_hero(hh) end
        end
      end
    end
    pcall(function() iter:Dispose() end)
  end)

  local ctrl_h = controlling_entity()
  if ctrl_h then add_hero(ctrl_h) end

  local strikes = {}
  for _, hero in ipairs(heroes) do
    local pool = collect_hero_damage_elements(hero.data)
    if pool and #pool.list > 0 then
      local take = math.min(4, #pool.list)
      for i = 1, take do
        local item = pool.list[i]
        local mult = (item.ratio and item.ratio > 0) and (item.ratio / 10000) or 0.05
        strikes[#strikes + 1] = {
          hero_h = hero.handle,
          hero_eid = hero.eid,
          hero_cfg = hero.cfg,
          id = item.id,
          skill_id = item.skill_id,
          ratio = item.ratio or 0,
          score = hero.power * mult,
        }
      end
    end
  end
  table.sort(strikes, function(a, b)
    if a.score ~= b.score then return a.score > b.score end
    if a.ratio ~= b.ratio then return a.ratio > b.ratio end
    return a.id > b.id
  end)
  return strikes
end

-- 从全队候选里挑最多 4 招探伤：优先每个上阵角色各取最强 1 招（自动绕开属性免疫/高抗性），不足 4 招再补高分次选
local function pick_probe_candidates(strikes)
  local probes, used_idx, used_hero = {}, {}, {}
  for idx, s in ipairs(strikes) do
    if not used_hero[s.hero_eid] then
      used_hero[s.hero_eid] = true
      used_idx[idx] = true
      probes[#probes + 1] = s
      if #probes >= 4 then break end
    end
  end
  if #probes < 4 then
    for idx, s in ipairs(strikes) do
      if not used_idx[idx] then
        used_idx[idx] = true
        probes[#probes + 1] = s
        if #probes >= 4 then break end
      end
    end
  end
  return probes
end

local function prune_target_best_strikes()
  local cnt = 0
  for _ in pairs(target_best_strike) do cnt = cnt + 1 end
  if cnt <= 48 then return end
  local now = now_sec()
  for k, v in pairs(target_best_strike) do
    if now - (v.updated_at or 0) > 60 then target_best_strike[k] = nil end
  end
end

local function execute_hero_damage(hero_h, hero_eid, target_h, target_ent, target_eid, item, offset)
  if not item or not item.id or item.id <= 0 then return false end
  local verify = CS.CustomBattleVerifyInfo()
  verify.skillVerifyType = CS.Protocal.Cs.SkillVerifyType.SkillVerifyTypeNone
  verify.opTime = math.floor(CS.Azur.Gameplay.Core.Misc.TimeUtility.NowMillisecond) + (offset or 0)
  local def = CS.Lens.Gameplay.Modules.BigWorld.AddElementStruct.DEFAULT
  local ok_inj = pcall(function()
    CS.Lens.Gameplay.Modules.BigWorld.AliveElementSystem.InjectElement(
      item.id, item.skill_id or 0, hero_eid, target_eid, def, verify, nil, hero_eid, nil, 0, 0, 0
    )
  end)
  if ok_inj then return true end
  -- 仅在 xLua 重载绑定异常时使用同一个本角色合法元素回退 Execute
  local CM = CS.Lens.Framework.ClassManager
  local DE = CS.Lens.Gameplay.Modules.BigWorld.DamageElement
  local SCM = CS.Lens.Gameplay.Modules.BigWorld.SkillConfigManager
  local ok_cfg, cfg = pcall(function() return SCM.GetElement(item.id) end)
  if not ok_cfg or not is_damage_element_cfg(cfg) then return false end
  local elem = CM.Get(typeof(DE))
  if not elem then return false end
  local ok_build = pcall(function()
    elem.isRemote = false
    elem.RemoveWhenSwitchClient = false
    elem.uniqueId = 0
    elem.parentUniqueId = 0
    elem:SetExecutor(hero_h, target_h, hero_h, nil)
    local src = CS.Lens.Gameplay.Modules.BigWorld.SkillSourceStruct.s_default
    local parsed = pcall(function() elem:Parse(cfg, src, verify) end)
    if not parsed then
      elem:Parse(cfg, item.skill_id or 0, 0, verify)
    end
    elem.numberLayers = 1
    elem:SetCurrentCollisionInfo(def.collisionInfo)
  end)
  if not ok_build then
    pcall(function() CM.Free(elem) end)
    return false
  end
  local ok_exec = pcall(function() target_ent:Execute(elem) end)
  if not ok_exec then
    pcall(function() CM.Free(elem) end)
    return false
  end
  return true
end

local function ensure_hp_lock(eid, data)
  local ap = data and data.aliveProperty
  if not ap then return false end
  local multi = safe_num(ap.hpCount, 1) > 1
  local cur = hp_locks[eid]
  if cur and cur.total ~= multi then
    pcall(function() ap:RemoveLockHpData(cur.lockId) end)
    hp_locks[eid] = nil
    cur = nil
  end
  if not cur then
    local ok, lock_id = pcall(function() return ap:AddLockHpData(1, 10000, multi) end)
    if ok and lock_id then
      hp_locks[eid] = { lockId = lock_id, total = multi }
      return true
    end
    return false
  end
  return true
end

local function release_hp_lock(eid)
  local rec = hp_locks[eid]
  if not rec then return end
  hp_locks[eid] = nil
  pcall(function()
    local EM = CS.Lens.Gameplay.Modules.BigWorld.EntityManager
    local h = EM.GetEntity(eid)
    if h and h:IsValid() then
      local ap = h.entity and h.entity.data and h.entity.data.aliveProperty
      if ap then ap:RemoveLockHpData(rec.lockId) end
    end
  end)
end

local function prune_stale_hp_locks()
  if next(hp_locks) == nil then return end
  local EM = CS.Lens.Gameplay.Modules.BigWorld.EntityManager
  for eid in pairs(hp_locks) do
    local alive = false
    pcall(function()
      local h = EM.GetEntity(eid)
      alive = h ~= nil and h:IsValid() and not EM.IsEntityDead(eid)
    end)
    if not alive then
      release_hp_lock(eid)
    end
  end
end

function M.clear_hp_locks()
  local EM = CS.Lens.Gameplay.Modules.BigWorld.EntityManager
  for eid, rec in pairs(hp_locks) do
    pcall(function()
      local h = EM.GetEntity(eid)
      if h and h:IsValid() then
        local ap = h.entity and h.entity.data and h.entity.data.aliveProperty
        if ap then ap:RemoveLockHpData(rec.lockId) end
      end
    end)
  end
  hp_locks = {}
  return "ok"
end

local function read_entity_hp(data)
  local hp, mhp, hp_count = 0, 1, 1
  pcall(function()
    local ap = data and data.aliveProperty
    if ap then
      hp_count = math.max(1, math.floor(safe_num(ap.hpCount, 1)))
      local multi = hp_count > 1
      hp = read_float(multi and ap.TotalHp or ap.hp)
      mhp = read_float(multi and ap.totalMaxHp or ap.maxHp)
    end
  end)
  return hp, mhp, hp_count
end

-- 对单个实体施加压血（keep_hp=true）或击杀（keep_hp=false），返回 "hits|dead|hp|max_hp|hp_count"
-- 仅使用当前编队上阵角色的真实高倍率合法技能伤害元素，首轮实测择优避开属性抗性，单次调用最多 16 连击
function M.hit_entity_ex(eid, max_hits, keep_hp, stop_ratio)
  eid = safe_num(eid, 0)
  max_hits = math.max(1, math.min(16, safe_num(max_hits, 4)))
  stop_ratio = safe_num(stop_ratio, 0)
  if eid <= 0 then return "0|0|0|1|1" end
  local EM = CS.Lens.Gameplay.Modules.BigWorld.EntityManager
  local h = EM.GetEntity(eid)
  if not h or not h:IsValid() or EM.IsEntityDead(eid) then
    target_best_strike[eid] = nil
    return "0|1|0|1|1"
  end
  local ent = h.entity
  local data = ent and ent.data
  if not data then return "0|0|0|1|1" end
  local ok_hostile = is_hostile_monster(data)
  if not ok_hostile then return "0|0|0|1|1" end
  local strikes = collect_party_strikes()
  if not strikes or #strikes == 0 then return "0|0|0|1|1" end

  if keep_hp then
    kill_exempt_eids[eid] = nil
    ensure_hp_lock(eid, data)
  else
    -- 主动击杀普通首领时豁免 10 秒常驻锁血，避免 keep_one_hp_pass 每 0.8s 重新给它锁回 1 血
    kill_exempt_eids[eid] = now_sec() + 10.0
    release_hp_lock(eid)
  end

  local hp_before, mhp_before, hp_cnt = read_entity_hp(data)
  local hits = 0
  local now = now_sec()
  local function reached_stop_goal(cur_hp, cur_mhp)
    if not keep_hp or cur_mhp <= 0 then return false end
    local min_hp = math.ceil(cur_mhp / 10000) + 1
    if cur_hp <= min_hp then return true end
    if stop_ratio > 0 and (cur_hp / cur_mhp) <= stop_ratio then return true end
    return false
  end

  if reached_stop_goal(hp_before, mhp_before) then
    return string.format("0|0|%.1f|%.1f|%d", hp_before, mhp_before, hp_cnt)
  end

  local function find_live_strike(cand)
    if not cand then return nil end
    for _, s in ipairs(strikes) do
      if s.hero_eid == cand.hero_eid and s.id == cand.id then
        return s
      end
    end
    return nil
  end

  -- 跨帧伤害归因状态机：InjectElement 属于帧间异步结算，必须在下一轮进入时对比 (last_hp - hp_before)
  -- 才能拿到真实掉血量；绝不能在同帧内误判 dealt == 0 导致无法锁定最强招与无法打满 16 连击。
  local st = target_best_strike[eid]
  if st and st.last_cand and (st.last_hits or 0) > 0 then
    local prev_hp = st.last_hp or hp_before
    local cross_dealt = prev_hp - hp_before
    if cross_dealt < 0 then cross_dealt = 0 end
    local per_hit = cross_dealt / math.max(1, st.last_hits)
    st.updated_at = now

    if st.phase == "probe" then
      if per_hit > (st.best_per_hit or 0) then
        st.best_per_hit = per_hit
        st.best = st.last_cand
      end
      local enough_now = (mhp_before > 0 and per_hit >= mhp_before * 0.08)
      local probe_done = (st.probe_idx or 0) >= #(st.probes or {})
      if enough_now or probe_done then
        st.phase = "locked"
        if not st.best then
          st.best = (st.probes and st.probes[1]) or strikes[1]
          st.stall_rounds = 1
        else
          st.stall_rounds = 0
        end
      end
    elseif st.phase == "locked" then
      if cross_dealt <= 0 then
        st.stall_rounds = (st.stall_rounds or 0) + 1
      elseif (st.best_per_hit or 0) > 0 and per_hit < st.best_per_hit * 0.18 and hp_before > st.best_per_hit then
        st.stall_rounds = (st.stall_rounds or 0) + 1
      else
        st.stall_rounds = 0
        if (st.best_per_hit or 0) <= 0 then
          st.best_per_hit = per_hit
        else
          st.best_per_hit = st.best_per_hit * 0.7 + per_hit * 0.3
        end
      end
      if (st.stall_rounds or 0) >= 3 then
        -- 连续 3 轮无掉血或抗性骤变：重新发起全队探伤，绕开转阶段属性免疫
        target_best_strike[eid] = nil
        st = nil
      end
    end
  end

  if not st then
    local probes = pick_probe_candidates(strikes)
    if #probes <= 1 then
      st = {
        phase = "locked",
        probes = probes,
        probe_idx = #probes,
        best = probes[1] or strikes[1],
        best_per_hit = 0,
        stall_rounds = 0,
        updated_at = now,
      }
    else
      st = {
        phase = "probe",
        probes = probes,
        probe_idx = 0,
        best = nil,
        best_per_hit = 0,
        stall_rounds = 0,
        updated_at = now,
      }
    end
    target_best_strike[eid] = st
    prune_target_best_strikes()
  end

  local active_cand = nil
  local burst_limit = max_hits

  if st.phase == "probe" then
    local probes = st.probes or {}
    local idx = (st.probe_idx or 0) + 1
    while idx <= #probes do
      local raw_c = probes[idx]
      local live_c = find_live_strike(raw_c)
      if live_c then
        active_cand = live_c
        st.probe_idx = idx
        break
      end
      idx = idx + 1
    end
    if not active_cand then
      st.phase = "locked"
      st.best = find_live_strike(st.best) or strikes[1]
      active_cand = st.best
    else
      -- 每轮探伤用单一候选发 2 击，下一轮即可精准归因该招式的真实单发伤害
      burst_limit = math.min(max_hits, 2)
    end
  end

  if st.phase == "locked" then
    local live_best = find_live_strike(st.best)
    if not live_best then
      live_best = strikes[1]
      st.best = live_best
      st.best_per_hit = 0
    end
    active_cand = live_best
    burst_limit = max_hits
    -- 压血模式下若已测出单发伤害，按剩余需压血量估算本轮连击数（留 2 击余量且有锁 1 血兜底）
    if keep_hp and stop_ratio > 0 and (st.best_per_hit or 0) > 0 and mhp_before > 0 then
      local need_dmg = hp_before - mhp_before * stop_ratio
      if need_dmg > 0 then
        local est = math.ceil(need_dmg / st.best_per_hit) + 2
        if est < 2 then est = 2 end
        if est < burst_limit then burst_limit = est end
      end
    end
  end

  if active_cand then
    while hits < burst_limit do
      if EM.IsEntityDead(eid) then break end
      local cur_hp, cur_mhp = read_entity_hp(data)
      if reached_stop_goal(cur_hp, cur_mhp) then break end
      local ok = execute_hero_damage(active_cand.hero_h, active_cand.hero_eid, h, ent, eid, active_cand, hits + 1)
      if not ok then break end
      hits = hits + 1
    end
    st.last_hp = hp_before
    st.last_hits = hits
    st.last_cand = active_cand
    st.updated_at = now
  end

  local dead = (not h:IsValid()) or EM.IsEntityDead(eid)
  local hp_after, mhp_after, cnt_after = 0, mhp_before, hp_cnt
  if not dead then
    hp_after, mhp_after, cnt_after = read_entity_hp(data)
    if hp_after <= 0 and not keep_hp then
      dead = EM.IsEntityDead(eid)
    end
  else
    kill_exempt_eids[eid] = nil
    target_best_strike[eid] = nil
  end
  return string.format("%d|%d|%.1f|%.1f|%d", hits, dead and 1 or 0, hp_after, mhp_after, cnt_after)
end

-- 对单个实体施加压血（keep_hp=true）或击杀（keep_hp=false），兼容旧调用
function M.hit_entity(eid, max_hits, keep_hp)
  local raw = M.hit_entity_ex(eid, max_hits, keep_hp, 0)
  local hits = tostring(raw or "0"):match("^(%d+)")
  return hits or "0"
end

-- 判断当前场景是否允许常驻锁 1 血：副本、纯战斗/禁星结场景与副本玩法地图一律暂停锁血
local function is_keep_hp_scene_allowed()
  local is_dungeon = false
  pcall(function()
    local dm = CS.Lens.Gameplay.Modules.Azur.AzurWorld.DungeonMgr
    if dm and dm:CheckIsDungeonScene() == true then
      is_dungeon = true
    end
  end)
  if is_dungeon then return false, "dungeon" end

  local catch_allowed = nil
  pcall(function()
    local PCM = CS.Lens.Gameplay.Modules.BigWorld.PetCatchManager
    if PCM and PCM.IsCurrentScenePetCatchAllowed then
      local v = PCM.IsCurrentScenePetCatchAllowed()
      if type(v) == "boolean" then catch_allowed = v end
    end
  end)
  if catch_allowed == false then return false, "catch_disallowed" end

  local wid = current_world_id()
  if wid > 0 then
    local blocked_city = false
    pcall(function()
      local T = CS.Azur.Gameplay.Table
      local city_tbl = T and T.TDWorldCityTable
      if not city_tbl or not city_tbl.GetData then return end
      local row = city_tbl.GetData(wid, false)
      if not row then return end
      local pm = tostring(row.playModule or "")
      if pm == "Dungeon" or pm == "MultiDungeon" or pm == "KiBoDuel" then
        blocked_city = true
        return
      end
      local wtype = enum_val(row.type)
      if wtype == 2 or wtype == 12 or wtype == 13 or wtype == 23 or wtype == 25 or wtype == 26 or wtype == 27 then
        blocked_city = true
      end
    end)
    if blocked_city then return false, "world_city_blocked" end
  end
  return true, "ok"
end

-- 常驻锁 1 血扫描（原 KeepOneHp；进副本/禁星结场景自动暂停并清锁，且仅锁可星结奇波）
function M.keep_one_hp_pass(radius, include_boss, only_special, press_damage)
  if not is_keep_hp_scene_allowed() then
    if next(hp_locks) ~= nil then
      M.clear_hp_locks()
    end
    return "0"
  end

  radius = safe_num(radius, 35)
  local hero_h, _, hero_d = controlling_entity()
  if not hero_h or not hero_d then return "0" end
  local ok_hp, hpos = pcall(function() return hero_d:GetPosition() end)
  if not ok_hp or not hpos then return "0" end
  local hx, hy, hz = safe_num(hpos.x, 0), safe_num(hpos.y, 0), safe_num(hpos.z, 0)
  local r2 = radius * radius

  local EM = CS.Lens.Gameplay.Modules.BigWorld.EntityManager
  local ok_l, list = pcall(function() return EM.GetAllMonsters() end)
  if not ok_l or not list then return "0" end

  local now = now_sec()
  for ex_eid, exp_t in pairs(kill_exempt_eids) do
    if exp_t <= now then kill_exempt_eids[ex_eid] = nil end
  end

  local locked_cnt = 0
  for _, h in ipairs(to_list(list)) do
    pcall(function()
      if not h or not h:IsValid() then return end
      local ent = h.entity
      local data = ent and ent.data
      if not data then return end
      local eid = safe_num(data.entityId, 0)
      if eid <= 0 or EM.IsEntityDead(eid) then return end
      if kill_exempt_eids[eid] and kill_exempt_eids[eid] > now then return end
      local ok_hostile, is_boss = is_hostile_monster(data)
      if not ok_hostile then return end
      local cfg_id = safe_num(data.configId, 0)
      local einfo = resolve_enemy_info(data, cfg_id)
      if (is_boss or einfo.isBoss) and not include_boss then return end
      if is_mimic(cfg_id, einfo.petId, clean_str(data.configName)) then return end
      -- 仅对可星结奇波锁 1 血，避免大世界剧情怪、机关怪或纯战斗敌怪被打不死
      if not einfo.canCatch or (einfo.petId or 0) <= 0 then return end
      local not_catch_type = false
      pcall(function() not_catch_type = data:NotCanBePetcatchType() == true end)
      if not_catch_type then return end
      local special = enum_val(data.SpecialTypeParam)
      if only_special and special == 0 then return end
      local pos = data:GetPosition()
      if not pos then return end
      local dx, dy, dz = safe_num(pos.x, 0) - hx, safe_num(pos.y, 0) - hy, safe_num(pos.z, 0) - hz
      if dx * dx + dy * dy + dz * dz > r2 then return end
      if ensure_hp_lock(eid, data) then
        locked_cnt = locked_cnt + 1
        if press_damage then
          M.hit_entity(eid, 3, true)
        end
      end
    end)
  end
  prune_stale_hp_locks()
  return tostring(locked_cnt)
end

-- 检查主角半径内是否存在刚死亡的首领实体（例如落地后被玩家/出战奇波/倍攻顺手击杀），
-- 返回 "1|<eid>|<name>" 或 "0"，供首领巡回补记击杀并提前飞往下一站。
function M.has_dead_boss_nearby(radius)
  radius = safe_num(radius, 55)
  local hero_h, _, hero_d = controlling_entity()
  if not hero_h or not hero_d then return "0" end
  local ok_hp, hpos = pcall(function() return hero_d:GetPosition() end)
  if not ok_hp or not hpos then return "0" end
  local hx, hy, hz = safe_num(hpos.x, 0), safe_num(hpos.y, 0), safe_num(hpos.z, 0)
  local r2 = radius * radius

  local EM = CS.Lens.Gameplay.Modules.BigWorld.EntityManager
  local ok_l, list = pcall(function() return EM.GetAllMonsters() end)
  if not ok_l or not list then return "0" end

  local found_eid, found_name = 0, ""
  for _, h in ipairs(to_list(list)) do
    if found_eid > 0 then break end
    pcall(function()
      if not h then return end
      local ent = h.entity
      local data = ent and ent.data
      if not data then return end
      local eid = safe_num(data.entityId, 0)
      if eid <= 0 or not EM.IsEntityDead(eid) then return end
      local cfg_id = safe_num(data.configId, 0)
      local einfo = resolve_enemy_info(data, cfg_id)
      local _, is_boss = is_hostile_monster(data)
      if not (is_boss or (einfo and einfo.isBoss)) then return end
      local pos = data:GetPosition()
      if pos then
        local dx, dy, dz = safe_num(pos.x, 0) - hx, safe_num(pos.y, 0) - hy, safe_num(pos.z, 0) - hz
        if dx * dx + dy * dy + dz * dz > r2 then return end
      end
      found_eid = eid
      found_name = clean_str((einfo and einfo.name) or data.configName or "")
    end)
  end
  if found_eid > 0 then
    return string.format("1|%d|%s", found_eid, found_name)
  end
  return "0"
end

-- 4. 三段式星结事务机（CSProtoCatchPetCard -> CSProtoCatchPet -> CSProtoCatchPetPlayOver）
-- 注意：OnNetMsgCallback 真实签名为 void Invoke(Int32 errCode, Object payload)
local function server_period()
  local ok, v = pcall(function()
    return enum_val(CS.Lens.Gameplay.Modules.Azur.GameTime.GetServerPeriod())
  end)
  return ok and v or 0
end

local function send_proto(proto_name, req, cb)
  local Net = CS.Azur.Gameplay.Core.Net.NetManager
  local pid = CS.Protocal.ProtoID.CSProtoIDType[proto_name]
  local ch = CS.Lens.Framework.Managers.NetChannel.Main
  Net.SendMessage(pid, req, cb, false, ch)
end

local function send_refund(cur, err_reason)
  if not cur or cur.catch_key <= 0 then
    if cur then
      cur.done = true
      cur.err = err_reason or cur.err
    end
    return
  end
  cur.stage = "refund"
  cur.err = err_reason or cur.err
  local ok_r = pcall(function()
    local req = CS.Protocal.Cs.CSCatchPetCard()
    req.clientParam = cur.uuid_num
    req.itemId = cur.ball
    req.isCreate = false
    req.catchKey = cur.catch_key
    send_proto("CSProtoCatchPetCard", req, function(code, _)
      audit(string.format("星结卡 · 退卡回包 %s 原因=%s 错误码=%d", cur.card_detail, cur.err, safe_num(code, -1)))
      if job == cur then
        cur.done = true
        cur.stage = "done"
      end
    end)
  end)
  if not ok_r then
    audit("星结卡 · 退卡调用失败 " .. cur.card_detail)
    cur.done = true
    cur.stage = "done"
  end
end

function M.catch_stop()
  if job and not job.done then
    job.cancelled = true
    if job.stage == "pet" and job.catch_key > 0 then
      -- 已在捕捉阶段，等待服务端回包后再结算
    elseif job.stage == "card" and job.catch_key > 0 then
      send_refund(job, "cancelled")
    end
  end
  return "ok"
end

function M.catch_begin(eid, ball_id, target_name)
  eid = safe_num(eid, 0)
  ball_id = safe_num(ball_id, 0)
  if job and not job.done then return "err:busy" end

  local EM = CS.Lens.Gameplay.Modules.BigWorld.EntityManager
  local h = EM.GetEntity(eid)
  if not h or not h:IsValid() or EM.IsEntityDead(eid) then return "err:target_gone" end
  local data = h.entity and h.entity.data
  if not data then return "err:no_data" end
  local uuid_num = data.UUID
  local pos = data:GetPosition()
  if not pos then return "err:no_pos" end

  if ball_id <= 0 then
    pcall(function()
      local mgr = CS.Lens.Gameplay.Modules.Azur.AzurWorld.PetCatchManagerMgr
      if mgr then ball_id = safe_num(mgr:GetCurrentCatchBallId(), 0) end
    end)
  end
  if ball_id <= 0 then return "err:no_ball" end

  local bag_cnt = 0
  pcall(function()
    local bag = CS.Lens.Gameplay.Modules.Azur.AzurWorld.BagMgr
    if bag then bag_cnt = safe_num(bag:getItemNumByItemId(ball_id), 0) end
  end)
  if bag_cnt <= 0 then return "err:ball_empty" end

  result_attempt = result_attempt + 1
  local cur = {
    eid = eid,
    uuid_num = uuid_num,
    uuid_str = tostring(uuid_num),
    ball = ball_id,
    x = safe_num(pos.x, 0),
    y = safe_num(pos.y, 0),
    z = safe_num(pos.z, 0),
    stage = "card",
    catch_key = 0,
    success = false,
    done = false,
    err = "",
    started = now_sec(),
    tracking = tracked_catches,
    result_run_id = result_run_id,
    result_key = result_attempt,
    target_name = target_name,
  }
  job = cur
  local card_detail = string.format("目标=%s 实体=%d 卡ID=%d", clean_str(target_name), eid, cur.ball)
  cur.card_detail = card_detail
  local function caught_event(kind, detail, cards_spec)
    result_event(cur.result_run_id, kind, cur.result_key, target_name, ball_id, nil, detail, cards_spec)
  end

  local ok_send, err_send = pcall(function()
    local req = CS.Protocal.Cs.CSCatchPetCard()
    req.clientParam = cur.uuid_num
    req.itemId = cur.ball
    req.isCreate = true
    send_proto("CSProtoCatchPetCard", req, function(err_code, rsp)
      if job ~= cur then return end
      local code = safe_num(err_code, -1)
      if code ~= 0 then
        audit("星结卡 · 服务器拒绝 " .. card_detail .. " 错误码=" .. code)
        cur.done = true
        cur.err = "card_err_" .. tostring(code)
        return
      end
      local ckey = 0
      pcall(function() ckey = safe_num(rsp and rsp.catchKey, 0) end)
      if ckey <= 0 then
        audit("星结卡 · 回包缺少星结凭据 " .. card_detail)
        cur.done = true
        cur.err = "card_no_key"
        return
      end
      cur.catch_key = ckey
      audit("星结卡 · 服务器确认出卡 " .. card_detail)

      -- 若等待期间被用户取消，立刻走退卡流程，避免吞卡
      if cur.cancelled then
        send_refund(cur, "cancelled")
        return
      end

      -- 二次确认目标仍存活且 UUID 未变，否则走退卡
      local h2 = EM.GetEntity(cur.eid)
      local d2 = (h2 and h2:IsValid() and not EM.IsEntityDead(cur.eid)) and h2.entity and h2.entity.data or nil
      if not d2 or tostring(d2.UUID or "") ~= cur.uuid_str then
        send_refund(cur, "target_changed")
        return
      end
      pcall(function()
        local p2 = d2:GetPosition()
        if p2 then cur.x, cur.y, cur.z = safe_num(p2.x, cur.x), safe_num(p2.y, cur.y), safe_num(p2.z, cur.z) end
      end)

      cur.stage = "pet"
      -- 第 2 步：提交星结判定
      local ok2 = pcall(function()
        local req2 = CS.Protocal.Cs.CSCatchPet()
        req2.tarId = cur.uuid_num
        req2.itemId = cur.ball
        req2.catchKey = cur.catch_key
        req2.dayWeather = server_period()
        local ep = CS.Protocal.Cs.EntityPosition()
        ep.x, ep.y, ep.z = cur.x, cur.y, cur.z
        req2.position = ep
        send_proto("CSProtoCatchPet", req2, function(code2, rsp2)
          if job ~= cur then return end
          local c2 = safe_num(code2, -1)
          if c2 ~= 0 then
            audit("星结结果 · 服务器拒绝 " .. card_detail .. " 错误码=" .. c2)
            -- 捕捉提交被拒时退还刚扣除的星结卡
            send_refund(cur, "catch_err_" .. tostring(c2))
            return
          end
          local ok_s, succ = pcall(function()
            if rsp2 and rsp2.success ~= nil then return rsp2.success == true end
            if rsp2 and rsp2.guid ~= nil then return tostring(rsp2.guid) ~= "0" end
            return false
          end)
          cur.success = ok_s and succ == true
          local spent = target_card_spent[cur.uuid_str]
          if not spent then
            spent = { total = 0, order = {}, by_card = {} }
            target_card_spent[cur.uuid_str] = spent
          end
          spent.total = spent.total + 1
          if not spent.by_card[cur.ball] then
            spent.order[#spent.order + 1] = cur.ball
            spent.by_card[cur.ball] = 0
          end
          spent.by_card[cur.ball] = spent.by_card[cur.ball] + 1
          local cards_spec = nil
          if cur.success then
            local parts = {}
            for _, cid in ipairs(spent.order) do
              parts[#parts + 1] = string.format("%d:%d", cid, spent.by_card[cid] or 1)
            end
            cards_spec = table.concat(parts, ",")
            target_card_spent[cur.uuid_str] = nil
          end
          if cur.success then
            release_hp_lock(cur.eid)
            caught_event("caught", "星结成功", cards_spec)
            local disp_name = clean_str(target_name)
            if disp_name == "" then disp_name = "奇波" end
            result_event(cur.result_run_id, "event", "", "", nil, nil,
              string.format("%s已星结（%s）", disp_name, format_cards_brief(cards_spec, cur.ball)))
          end
          if cur.success and cur.tracking == tracked_catches then
            local ok_guid, guid = pcall(function() return tostring(rsp2.guid or "") end)
            if ok_guid and guid:match("^[1-9]%d*$") and base_guids and not base_guids[guid] and not tracked_catches[guid] then
              tracked_catches[guid] = { started = now_sec(), card_detail = card_detail, eid = cur.result_key, pet_name = clean_str(target_name) }
              result_event(cur.result_run_id, "meta", cur.result_key, nil, nil, nil, nil, nil, guid)
            else
              caught_event("unknown", "无法核对入库身份，保留")
              audit("评分及放生检查 · 星结回包缺少可核对的入库ID，保留 " .. card_detail)
            end
          elseif cur.success then
            caught_event("unknown", "轮次已切换，保留")
          end
          audit("星结结果 · " .. (cur.success and "成功 " or "未捕获 ") .. card_detail)
          cur.stage = "over"
          -- 第 3 步：通知结算结束
          local ok3 = pcall(function()
            local req3 = CS.Protocal.Cs.CSCatchPetPlayOver()
            req3.tarId = cur.uuid_num
            req3.dayWeather = server_period()
            send_proto("CSProtoCatchPetPlayOver", req3, function(_, _)
              if job ~= cur then return end
              cur.done = true
              cur.stage = "done"
            end)
          end)
          if not ok3 then
            cur.done = true
            cur.stage = "done"
          end
        end)
      end)
      if not ok2 then
        send_refund(cur, "send_pet_failed")
      end
    end)
  end)

  if not ok_send then
    job = nil
    return "err:" .. clean_str(err_send)
  end
  return "ok"
end

function M.catch_poll()
  if not job then return "idle|0|" end
  if not job.done and (now_sec() - job.started) > 12.0 then
    audit("星结结果 · 等待超时 " .. job.card_detail .. " 阶段=" .. job.stage)
    job.done = true
    job.err = "timeout"
  end
  if not job.done then
    return "running|" .. job.stage .. "|"
  end
  local status = job.err ~= "" and "fail" or (job.success and "ok" or "miss")
  local err = job.err
  job = nil
  return status .. "|done|" .. err
end

-- 5. 原地探测落点，交由游戏原生流程完成传送与场景加载。
local last_tp_diag = ""

function M.tp_diagnostics()
  return last_tp_diag
end

local function call_scene_manager(name, ...)
  local args = table.pack(...)
  local cls = CS.Lens.Gameplay.Managers.WorldScene.WorldSceneManager
  local ok, instance = pcall(function() return cls._instance end)
  if not ok or not instance then
    ok, instance = pcall(function() return cls.Instance end)
  end
  if ok and instance then
    local called, result = pcall(function() return instance[name](instance, table.unpack(args, 1, args.n)) end)
    if called then return true, result end
  end
  local called, result = pcall(function() return cls[name](cls, table.unpack(args, 1, args.n)) end)
  if called then return true, result end
  return pcall(function() return cls[name](table.unpack(args, 1, args.n)) end)
end

local function transfer_in_progress()
  if is_loading() then return true end
  local ok, paused = pcall(function()
    local aoi = CS.Lens.Gameplay.Modules.Azur.AzurWorld.AOI
    return aoi and aoi:IsAOIPause()
  end)
  return ok and paused == true
end

local function sample_ground(tx, ty, tz)
  local found_y = nil
  pcall(function()
    local NM = CS.Lens.Gameplay.Modules.BigWorld.NavMeshManager
    local bottom = ty - 3.0
    local y = ty + 1.2
    while y > bottom do
      local probe = CS.UnityEngine.Vector3(tx, y, tz)
      local hit = NM.AlignCollisionPosition(probe, COLLISION_MASK)
      if hit then
        local hx, hy, hz = safe_num(hit.x, 0), safe_num(hit.y, -9999), safe_num(hit.z, 0)
        local dx, dz = hx - tx, hz - tz
        if dx * dx + dz * dz <= 1.0 and hy >= bottom and hy < y - 0.005 then
          found_y = hy
          return
        end
      end
      y = y - 1.2
    end
  end)
  return found_y
end

local function sample_terrain(tx, ty, tz)
  local ok, ground_y = pcall(function()
    local unity = CS.UnityEngine
    local origin = unity.Vector3(tx, ty + 15, tz)
    local down = unity.Vector3(0, -1, 0)
    local hits = unity.Physics.RaycastAll(origin, down, 55, COLLISION_MASK, unity.QueryTriggerInteraction.Ignore)
    -- 优先选标记下方最近的可站立表面，避免把洞穴或桥下的奇波当作屋顶目标。
    local below, above
    for i = 0, hits.Length - 1 do
      local hit = hits[i]
      local y = hit.point.y
      if hit.normal.y >= 0.65 then
        if y <= ty + 0.5 then
          if not below or y > below then below = y end
        elseif not above or y < above then
          above = y
        end
      end
    end
    return below or above
  end)
  if ok then return ground_y end
  return nil, clean_str(ground_y)
end

function M.tp_cancel()
  if tp and tp.probe then
    pcall(call_scene_manager, "RemoveColliderProbe", tp.probe_transform)
    pcall(function() CS.UnityEngine.Object.Destroy(tp.probe) end)
  end
  tp = nil
  return "ok"
end

function M.tp_start(x, y, z, max_wait)
  M.tp_cancel()
  last_tp_diag = ""
  local _, _, data = controlling_entity()
  if not data then return "err:no_player" end
  local wid = current_world_id()
  if wid <= 0 then return "err:no_world" end
  if transfer_in_progress() then return "err:loading" end

  local now = now_sec()
  tp = {
    world = wid, tx = x, ty = y, tz = z, started = now, next_sample = now,
    deadline = now + math.max(1.0, math.min(20.0, safe_num(max_wait, 8.0))), samples = 0,
  }
  -- 只移动地形探针，角色原地等待。不依赖私有的碰撞体加载状态。
  pcall(function()
    tp.probe = CS.UnityEngine.GameObject("KogyokuCaptureTerrainProbe")
    tp.probe_transform = tp.probe.transform
    tp.probe_transform.position = CS.UnityEngine.Vector3(x, y, z)
    tp.probe_added = call_scene_manager("AddPointColliderProbe", tp.probe_transform, 35.0)
  end)
  return "ok"
end

local function finish_tp(result, reason)
  local callback_fired = false
  if tp.callback_done then
    local ok, done = pcall(function() return tp.callback_done:GetValue(0) end)
    callback_fired = ok and done == true
  end
  last_tp_diag = string.format("分支=%s 目标地图=%d 用时=%.2fs 地形探针=%s 采样次数=%d 采样方式=%s 原生回调=%s 距落点=%s 落点=%s",
    reason, tp.world, now_sec() - tp.started, tostring(tp.probe_added), tp.samples,
    tp.sample_method or "无命中",
    tostring(callback_fired), tp.distance and string.format("%.2f", tp.distance) or "未知",
    tp.landing and string.format("(%.2f,%.2f,%.2f)", tp.landing.x, tp.landing.y, tp.landing.z) or "无")
  if tp.landing then
    local dx, dz = tp.landing.x - tp.tx, tp.landing.z - tp.tz
    last_tp_diag = last_tp_diag .. string.format(" 相对标记水平偏移=%.2fm 高差=%+.2fm", math.sqrt(dx * dx + dz * dz), tp.landing.y - tp.ty)
  end
  if tp.terrain_error then last_tp_diag = last_tp_diag .. " 地形采样错误=" .. tp.terrain_error end
  M.tp_cancel()
  return result
end

local landing_offsets = {{0, 0}, {4, 0}, {-4, 0}, {0, 4}, {0, -4}, {8, 0}, {-8, 0}, {0, 8}, {0, -8}}
local terrain_offsets = {{0, 0}}
for _, radius in ipairs({4, 8, 16, 24, 32}) do
  for direction = 0, 7 do
    local angle = direction * math.pi / 4
    terrain_offsets[#terrain_offsets + 1] = {radius * math.cos(angle), radius * math.sin(angle)}
  end
end

function M.tp_tick()
  if not tp then return "idle" end
  local now = now_sec()
  local wid = current_world_id()
  if wid > 0 and wid ~= tp.world then
    return finish_tp("err:world_changed", "途中地图变化至 " .. wid)
  end

  if not tp.landing then
    if now >= tp.deadline then return finish_tp("err:no_landing", "未找到可用地面") end
    if wid ~= tp.world or transfer_in_progress() or now < tp.next_sample then return "holding" end
    local wide = tp.samples >= #landing_offsets
    local offset = wide and terrain_offsets[(tp.samples - #landing_offsets) % #terrain_offsets + 1]
      or landing_offsets[tp.samples + 1]
    tp.samples = tp.samples + 1
    tp.next_sample = now + 0.08
    local x, z = tp.tx + offset[1], tp.tz + offset[2]
    local ground_y, terrain_error
    if wide then
      ground_y, terrain_error = sample_terrain(x, tp.ty, z)
      if terrain_error then tp.terrain_error = terrain_error end
    else
      ground_y = sample_ground(x, tp.ty, z)
    end
    if not ground_y then return "holding" end
    tp.sample_method = wide and "扩展地形射线" or "近点碰撞采样"

    local ok, err = pcall(function()
      local pm = CS.Lens.Gameplay.Modules.Azur.AzurWorld.positionMgr
      local done = CS.System.Array.CreateInstance(typeof(CS.System.Boolean), 1)
      tp.callback_done = done
      tp.callback = CS.System.Action(function() done:SetValue(true, 0) end)
      pm:ClientTransferStartFlow(CS.UnityEngine.Vector3(x, ground_y + 0.35, z),
        CS.UnityEngine.Vector3(0, 0, 0), tp.callback)
    end)
    if not ok then return finish_tp("err:transfer", "原生传送启动失败 " .. clean_str(err)) end
    tp.landing = {x = x, y = ground_y + 0.35, z = z}
    tp.deadline = now + 30.0
    return "holding"
  end

  -- 回调可能早于场景可用；始终用角色实际位置确认，并等待短暂稳定期。
  local at_landing = false
  if wid == tp.world and not transfer_in_progress() then
    local _, _, data = controlling_entity()
    local ok, distance = pcall(function()
      local pos = data:GetPosition()
      local dest = tp.landing
      return math.sqrt((pos.x - dest.x)^2 + (pos.y - dest.y)^2 + (pos.z - dest.z)^2)
    end)
    if ok then
      tp.distance = distance
      at_landing = distance <= 4.0
    end
  end
  if at_landing then
    tp.arrived_since = tp.arrived_since or now
    if now - tp.arrived_since >= 0.4 then
      return finish_tp("done", "已确认原生传送到位")
    end
  else
    tp.arrived_since = nil
  end
  if now >= tp.deadline then return finish_tp("err:transfer_timeout", "原生传送到位确认超时") end
  return "holding"
end

-- 查询当前地图首领实时状态（FixedEnemies 固定首领含今日剩余次数与冷却 + 每日 AffixBoss）
-- 输出 TSV 行：x \t y \t z \t daily \t alive \t remain \t max_daily \t cooldown_sec \t enemy_id \t name
function M.boss_live_points()
  local wid = current_world_id()
  if wid <= 0 then return "" end
  local rows = {}
  local now_ts = 0
  pcall(function()
    if type(os) == "table" and type(os.time) == "function" then
      now_ts = safe_num(os.time(), 0)
    end
  end)
  pcall(function()
    local svc = CS.Lens.Gameplay.Modules.Azur.AzurWorld.service
    local map = svc and svc.map or nil
    if not map then return end
    local EOT = CS.Lens.Gameplay.Modules.Azur.EWorldObjectType
    local T = CS.Azur.Gameplay.Table

    local function is_present(id, check_visible)
      local ok1, comp = pcall(function() return map:IsObjectComplete(id) end)
      if ok1 and comp == true then return false end
      local ok_a, obj_act = pcall(function() return map:IsObjectActive(id) end)
      if ok_a and obj_act == false then return false end
      local ok2, act = pcall(function() return map:IsDynamicObjectActive(wid, id) end)
      if ok2 and act == false then return false end
      local ok_sd, sd = pcall(function() return map:GetServerData(id) end)
      if ok_sd and sd ~= nil then
        local ok_sa, sa = pcall(function() return sd.active end)
        if ok_sa and sa == false then return false end
        local ok_sc, sc = pcall(function() return sd.complete end)
        if ok_sc and sc == true then return false end
        -- 固定敌人组在首领死亡冷却期间 active 仍为 true，必须通过 VisibleEnemies.Count 确认是否真正存活
        if check_visible then
          local ok_sync, sync = pcall(function() return sd._syncData end)
          if ok_sync and sync ~= nil then
            local ok_vis, vis = pcall(function() return sync.VisibleEnemies end)
            if (not ok_vis) or vis == nil then
              ok_vis, vis = pcall(function() return sync:get_VisibleEnemies() end)
            end
            if ok_vis and vis ~= nil then
              local vcnt = safe_num(vis.Count, -1)
              if vcnt == 0 then return false end
            end
          end
        end
      end
      return true
    end

    local function enemy_id_and_boss_flag(row)
      local enemy_id, is_boss, name = 0, false, ""
      if not row then return 0, false, "" end
      local sp = 0
      pcall(function() sp = safe_num(row.spawnerId, 0) end)
      if sp == 99013 then is_boss = true end
      local exp_id = 0
      pcall(function() exp_id = safe_num(row.expandId, 0) end)
      if exp_id > 0 and T.TDWorldEnemyGroupTable then
        local ok_eg, eg = pcall(function() return T.TDWorldEnemyGroupTable.GetData(exp_id, false) end)
        if ok_eg and eg then
          local elist = nil
          local ok_el, el = pcall(function() return eg:GetEnemyList() end)
          if ok_el and el ~= nil then
            elist = el
          else
            local ok_el2, el2 = pcall(function() return eg.enemyList end)
            if ok_el2 and el2 ~= nil then elist = el2 end
          end
          if elist and safe_num(elist.Count, 0) > 0 then
            enemy_id = safe_num(elist[0], 0)
          end
        end
      end
      if enemy_id > 0 and T.TDEnemyTable then
        local ok_er, er = pcall(function() return T.TDEnemyTable.GetData(enemy_id, false) end)
        if ok_er and er then
          local ok_et, et = pcall(function() return er.enemyType end)
          if (not ok_et) or et == nil then
            ok_et, et = pcall(function() return er:get_enemyType() end)
          end
          if ok_et and et ~= nil and enum_val(et) == 1 then is_boss = true end
          local ok_n, label = pcall(function() return er.name and er.name.value end)
          if ok_n and type(label) == "string" and label ~= "" then name = clean_str(label) end
        end
      end
      return enemy_id, is_boss, name
    end

    -- 1. 固定首领点（FixedEnemies 中 spawnerId == 99013 或 enemyType == 1）
    local ok_fe, fe_type = pcall(function() return EOT.FixedEnemies end)
    if ok_fe and fe_type ~= nil then
      local ok_ids, ids = pcall(function() return map:GetObjectsIdByType(wid, fe_type) end)
      if (not ok_ids) or (not ids) then
        ok_ids, ids = pcall(function() return map:GetObjectsIdByType(fe_type) end)
      end
      if ok_ids and ids then
        for _, raw_id in ipairs(to_list(ids)) do
          local id = math.floor(safe_num(raw_id, 0))
          if id > 0 then
            local ok_r, row = pcall(function() return T.TDWorldmapTable.GetData(id, wid) end)
            if ok_r and row and safe_num(row.id, 0) == id and safe_num(row.cityId, 0) == wid then
              local enemy_id, is_boss, name = enemy_id_and_boss_flag(row)
              if is_boss then
                local pos = row.Position
                if pos then
                  local x, y, z = safe_num(pos.x, 0), safe_num(pos.y, 0), safe_num(pos.z, 0)
                  if x ~= 0 or y ~= 0 or z ~= 0 then
                    local remain, _, max_daily = boss_daily_remaining(wid, enemy_id)
                    if remain < 0 then remain = max_daily end
                    local alive = is_present(id, true) and (remain > 0)
                    local cooldown = 0
                    if not alive and remain > 0 then
                      local ok_sd, sd = pcall(function() return map:GetServerData(id) end)
                      if ok_sd and sd ~= nil then
                        local next_t = safe_num(sd.nextRefreshTime, 0)
                        if next_t > now_ts and now_ts > 0 then
                          cooldown = math.ceil(next_t - now_ts)
                        end
                      end
                    end
                    rows[#rows + 1] = string.format("%.3f\t%.3f\t%.3f\t0\t%d\t%d\t%d\t%d\t%d\t%s",
                      x, y, z, alive and 1 or 0, remain, max_daily, cooldown, enemy_id, name)
                  end
                end
              end
            end
          end
        end
      end
    end

    -- 2. 每日词缀首领（AffixBoss，每日刷新一次；优先走 m_Server:GetDynamicObjectsIdByType）
    local ok_ab, ab_type = pcall(function() return EOT.AffixBoss end)
    if ok_ab and ab_type ~= nil then
      local dyn_ids = {}
      local seen_ab = {}
      local function collect_ab(raw_list)
        if not raw_list then return end
        for _, raw_id in ipairs(to_list(raw_list)) do
          local id = math.floor(safe_num(raw_id, 0))
          if id > 0 and not seen_ab[id] then
            seen_ab[id] = true
            dyn_ids[#dyn_ids + 1] = id
          end
        end
      end
      pcall(function()
        local srv = map.m_Server
        if srv then
          collect_ab(srv:GetDynamicObjectsIdByType(ab_type))
        end
      end)
      if #dyn_ids == 0 then
        pcall(function() collect_ab(map:GetObjectsIdByTypeFromRebornPos(ab_type)) end)
      end
      for _, id in ipairs(dyn_ids) do
        if is_present(id, true) then
          local ok_d, dyn = pcall(function() return map:GetDynamicData(id) end)
          if ok_d and dyn and safe_num(dyn.mapId, 0) == wid then
            local pos = dyn.pos
            if pos then
              local x, y, z = safe_num(pos.x, 0), safe_num(pos.y, 0), safe_num(pos.z, 0)
              if x ~= 0 or y ~= 0 or z ~= 0 then
                rows[#rows + 1] = string.format("%.3f\t%.3f\t%.3f\t1\t1\t1\t1\t0\t0\t每日首领", x, y, z)
              end
            end
          end
        end
      end
    end
  end)
  return table.concat(rows, "\n")
end

function M.teleport_to(x, y, z)
  return M.tp_start(x, y, z, 8.0)
end

local function find_city_birth_point(city_id, require_unlocked)
  local best_id, best_dist = 0, nil
  local centers = { [100] = { 11, -44 }, [101] = { 600, 600 } }
  pcall(function()
    local aw = rawget(_G, "AzurWorld")
    local mgr = aw and aw.MapMgr or nil
    if mgr == nil then
      local okm, mm = pcall(function() return CS.Lens.Gameplay.Modules.Azur.AzurWorld.MapMgr end)
      mgr = okm and mm or nil
    end
    if mgr == nil then return end
    local store = nil
    pcall(function() store = mgr.mapStore end)
    local center = centers[city_id]
    local lists = {}
    pcall(function() lists[#lists + 1] = mgr:GetAllTransferNode(city_id, true) end)
    pcall(function() lists[#lists + 1] = mgr:GetAllSubTransferNode(city_id, true) end)
    for _, list in ipairs(lists) do
      if list and type(list.Count) == "number" then
        for i = 0, list.Count - 1 do
          local n = list[i]
          if n and safe_num(n.sceneId, 0) == city_id and n.isUnLock then
            local bid = math.floor(safe_num(n.birthPosId, 0))
            local unlocked = bid > 0 and (not store or store:IsTransPointUnlock(bid))
            if unlocked then
              local d = 0
              if center then
                local ok_p, pos = pcall(function() return n:GetNodePos() end)
                if ok_p and pos then
                  d = (safe_num(pos.x, 0) - center[1]) ^ 2 + (safe_num(pos.z, 0) - center[2]) ^ 2
                end
              end
              if not best_dist or d < best_dist then best_id, best_dist = bid, d end
            end
          end
        end
      end
    end
  end)
  if best_id > 0 then return best_id, true end
  if require_unlocked then return 0, false end

  local tbl = nil
  pcall(function() tbl = CS.Azur.Gameplay.Table.TDWorldBorthposTable end)
  if not tbl then return 0, false end
  -- 兼容 xLua 对 out/ref 参数的两种绑定形式
  local ok1, f1, p1 = pcall(function() return tbl.QueryCityBirthPos(city_id) end)
  if ok1 and f1 and safe_num(p1, 0) ~= 0 then
    return math.floor(safe_num(p1, 0)), false
  end
  local ok2, f2, p2 = pcall(function() return tbl.QueryCityBirthPos(city_id, 0) end)
  if ok2 and f2 and safe_num(p2, 0) ~= 0 then
    return math.floor(safe_num(p2, 0)), false
  end
  return 0, false
end

function M.pick_reload_city(cur_wid)
  cur_wid = math.floor(safe_num(cur_wid, 0))
  if cur_wid <= 0 then cur_wid = current_world_id() end
  if cur_wid <= 0 then return "0" end
  -- 先确认当前原地图本身有有效返回传送点，避免切出去后回不来。
  local back_pt = find_city_birth_point(cur_wid, false)
  if back_pt <= 0 then return "0" end
  local candidates = {}
  if cur_wid == 100 then
    candidates = { 101, 200 }
  elseif cur_wid == 101 then
    candidates = { 100, 200 }
  else
    return "0"
  end
  -- 优先选择玩家已解锁传送点的目标大世界
  for _, cid in ipairs(candidates) do
    local pt, unlocked = find_city_birth_point(cid, true)
    if pt > 0 and unlocked then return tostring(cid) end
  end
  -- 若 MapMgr 暂未暴露已解锁列表，则仅在 100 <-> 101 之间回退默认出生点
  local fallback = (cur_wid == 100) and 101 or 100
  local fpt = find_city_birth_point(fallback, false)
  if fpt > 0 then return tostring(fallback) end
  return "0"
end

-- 选择队伍复活目标地图：优先当前地图主城传送点（同图复活免跨图），不可用时再回退夏露露村(200)或相邻大世界
function M.pick_revive_city(cur_wid)
  cur_wid = math.floor(safe_num(cur_wid, 0))
  if cur_wid <= 0 then cur_wid = current_world_id() end
  if cur_wid <= 0 then return "0" end
  local candidates = { cur_wid }
  if cur_wid ~= 200 then candidates[#candidates + 1] = 200 end
  if cur_wid == 100 then
    candidates[#candidates + 1] = 101
  elseif cur_wid == 101 then
    candidates[#candidates + 1] = 100
  else
    candidates[#candidates + 1] = 100
    candidates[#candidates + 1] = 101
  end
  for _, cid in ipairs(candidates) do
    local pt, unlocked = find_city_birth_point(cid, true)
    if pt > 0 and unlocked then return tostring(cid) end
  end
  for _, cid in ipairs(candidates) do
    local pt = find_city_birth_point(cid, false)
    if pt > 0 then return tostring(cid) end
  end
  return "0"
end

function M.transfer_map(city_id)
  city_id = safe_num(city_id, 0)
  if city_id <= 0 then return "err:bad_city" end
  local ok, res = pcall(function()
    local proxy = CS.Lens.Gameplay.Modules.Azur.AzurWorld.proxyCenter
    if not proxy then return "err:no_proxy" end
    local point = find_city_birth_point(city_id, false)
    if point <= 0 then return "err:no_birth" end
    local lt = nil
    pcall(function()
      local ET = CS.Azur.Gameplay.World.Proxy.ETranslateLoadingType
      if ET then
        local ok_c, v = pcall(function() return ET.__CastFrom(0) end)
        if ok_c and v ~= nil then
          lt = v
        else
          local ok_e, ve = pcall(function() return CS.System.Enum.ToObject(typeof(ET), 0) end)
          lt = (ok_e and ve ~= nil) and ve or (ET.None or ET.Normal or ET.Default)
        end
      end
    end)
    if lt == nil then lt = 0 end
    local ok3, err3 = pcall(function() proxy:RequestTransfer(city_id, point, lt) end)
    if ok3 then return "ok" end
    local ok8, err8 = pcall(function() proxy:RequestTransfer(city_id, point, lt, false, false, 0, 0, nil) end)
    if ok8 then return "ok" end
    local ok2, err2 = pcall(function() proxy:RequestTransfer(city_id, point) end)
    if ok2 then return "ok" end
    return "err:" .. clean_str(tostring(err3) .. " | " .. tostring(err8) .. " | " .. tostring(err2))
  end)
  return ok and res or ("err:" .. clean_str(res))
end

-- 6. 后勤闭环：自动制卡（L_ProductStore）与安全自动放生（PetManager.ReqRemovePet）
function M.craft_card(card_id, target_count)
  card_id = safe_num(card_id, 0)
  target_count = safe_num(target_count, 0)
  if card_id <= 0 or target_count <= 0 then return "skip" end
  local t = now_sec()
  if t - last_craft_at < 5.0 then return "cool" end
  last_craft_at = t

  local have = 0
  pcall(function()
    local bag = CS.Lens.Gameplay.Modules.Azur.AzurWorld.BagMgr
    if bag then have = safe_num(bag:getItemNumByItemId(card_id), 0) end
  end)
  if have >= target_count then return "enough" end

  local ok, msg = pcall(function()
    if type(L_ProductManager) ~= "table" or type(L_ProductStore) ~= "table" then return "no_store" end
    local prod = craft_cache[card_id]
    if not prod then
      local list = L_ProductManager:getQuickProductDataList()
      if type(list) == "table" then
        for _, entry in pairs(list) do
          if type(entry) == "table" and safe_num(entry.itemId, 0) == card_id then
            prod = { id = safe_num(entry.productId, 0), locked = entry.isLock == true }
            break
          end
        end
      end
      craft_cache[card_id] = prod or { id = 0, locked = true }
      prod = craft_cache[card_id]
    end
    if prod.id <= 0 or prod.locked then return "locked" end
    if not L_ProductManager:onIsHadIdleQueueWithFastProduct() then return "busy" end
    local inflight = safe_num(L_ProductManager:onGetInFastProductCount(prod.id), 0)
    local need = target_count - have - inflight
    if need <= 0 then return "enough" end
    local max_can = safe_num(L_ProductManager:getMaxCanProductNum(prod.id), 0)
    if max_can <= 0 then return "no_mat" end
    local amt = math.min(need, max_can)
    L_ProductStore:req_CSProtoSimpleProductStart(prod.id, amt, nil, nil)
    return "made:" .. tostring(amt)
  end)
  return ok and msg or "err"
end

local function read_pet_inventory()
  local list = L_PetStore:getPetList()
  assert(type(list) == "table", "奇波仓库未就绪")
  local pets = {}
  for _, pet in pairs(list) do
    if type(pet) == "table" then
      local guid = tostring(pet.guid or "")
      if guid:match("^[1-9]%d*$") then pets[guid] = pet end
    end
  end
  return pets
end

local function inventory_owner()
  local ok, id = pcall(function() return tostring(L_PlayerStore:getPlayerId()) end)
  if ok and id:match("^[1-9]%d*$") then return id end
end

function M.upkeep_reset(run_id)
  result_run_id = run_id or ""
  tracked_catches = {}
  release_queue = {}
  target_card_spent = {}
  release_total = 0
  work_passed = 0
  work_missed = 0
  last_work_note = ""
  base_owner = inventory_owner()
  local ok, snapshot = pcall(function()
    assert(base_owner, "账号未就绪")
    return read_pet_inventory()
  end)
  base_guids = ok and {} or nil
  if ok then
    for guid in pairs(snapshot) do base_guids[guid] = true end
  end
  if not ok then audit("评分及放生检查 · 无法读取开跑前仓库，本轮保留全部奇波 原因=" .. clean_str(snapshot)) end
  return "ok"
end

local function rank_keep_reason(pet, rules)
  local counts = {0, 0, 0}
  local valid = 0
  for _, item in ipairs(to_list(pet.comprehension)) do
    if item.feedFruit == true then return "fed_fruit" end
    local level = math.max(safe_num(item.level, 0), safe_num(item.initLevel, 0))
    if level >= 1 and level <= 9 and level % 1 == 0 then
      valid = valid + 1
      if level >= 7 then counts[level - 6] = counts[level - 6] + 1 end
    end
  end

  local detail = string.format("S=%d SS=%d SSS=%d", counts[1], counts[2], counts[3])
  local combined = 0
  for i, count in ipairs(counts) do
    if rules[i] > 0 and count >= rules[i] then return "资质门槛命中 " .. detail end
    if rules.group & (1 << (i - 1)) ~= 0 then combined = combined + count end
  end
  if rules.minimum > 0 and combined >= rules.minimum then
    return "资质合计门槛命中 " .. detail .. " 合计=" .. combined
  end
  if valid ~= 6 then return "unread" end
  return nil, detail
end

local function pet_keep_reason(record, rules)
  if record.is_lock == true then return "locked" end
  if tostring(record.hero_id or "0") ~= "0" or safe_num(record.roulette_pos, 0) ~= 0 then return "bound" end
  if safe_num(record.show_build_guid, 0) > 0 or safe_num(record.work_status, 0) ~= 0 then return "working" end
  if safe_num(record.special, 0) > 0 or safe_num(record.color, 0) > 0 then return "special" end
  for _, key in ipairs({"getIsFlash", "getIsColor", "getIsSpecial"}) do
    local ok, special = pcall(function() return L_PetStore[key](L_PetStore, record.guid) end)
    local ok_record, special_record = pcall(function() return L_PetStore[key](L_PetStore, record) end)
    if (ok and special == true) or (ok_record and special_record == true) then return "special" end
    if not ((ok and special == false) or (ok_record and special_record == false)) then return "unread" end
  end
  -- 保留原有的 C# 锁定、劳作和资质保护；接口不可用时不放生。
  local pet = L_PetStore:getCsPetData(record.guid)
  if not pet or tostring(pet.guid) ~= tostring(record.guid) then return "unread" end
  if pet.canNotRelease == true or pet.isLock == true then return "locked" end
  if tostring(pet.heroId or "0") ~= "0" or safe_num(pet.roulettePos, 0) ~= 0 then return "bound" end
  if safe_num(pet.showBuildGuid, 0) ~= 0 or safe_num(pet.workBuild, 0) ~= 0 or enum_val(pet.workStatus) ~= 0 then
    return "working"
  end
  if enum_val(pet.special) > 0 or safe_num(pet.color, 0) > 0 then return "special" end
  local species = safe_num(pet.configId, 0)
  local record_species = safe_num(record.petId or record.id, 0)
  if species <= 0 or record_species ~= species then return "unread" end
  local row = CS.Azur.Gameplay.Table.TDPetTable.GetData(species, false)
  local rarity = row and tonumber(row.petrare)
  if not rarity or rarity <= 0 then return "unread" end
  if rarity >= RARE_PET_RARITY then return "rare" end
  return rank_keep_reason(pet, rules)
end

local function read_work_grades(pet)
  local list = pet.laborInfoList
  if type(list) ~= "table" or next(list) == nil then
    list = L_PetStore:getPetLaborInfoList(pet)
  end
  if type(list) ~= "table" or next(list) == nil then return nil, false end
  if tonumber(list.Count) and tonumber(list.Count) > 0 then
    local indexed = {}
    for i = 0, tonumber(list.Count) - 1 do
      if list[i] ~= nil then indexed[#indexed + 1] = list[i] end
    end
    if #indexed > 0 then list = indexed end
  end
  local known_jobs = {[1] = true, [2] = true, [3] = true, [4] = true, [5] = true, [6] = true, [7] = true, [9] = true, [11] = true}
  local grades, complete = {}, true
  for _, labor in pairs(list) do
    if type(labor) ~= "table" then
      complete = false
    else
      local job_id = tonumber(labor.laborId)
      local grade = tonumber(labor.laborGrade)
      if not job_id or not known_jobs[job_id] or not grade or grade < 1 or grade > 100 or grade % 1 ~= 0 then
        complete = false
      else
        grades[job_id] = math.max(grades[job_id] or grade, grade)
      end
    end
  end
  return grades, complete
end

local function upkeep_confirm()
  local request = pending_release
  if not request then return "idle" end
  local items = request.items or {}
  if inventory_owner() ~= request.owner then
    if now_sec() < request.deadline then return "pending" end
    for _, item in ipairs(items) do
      audit("放生结果 · 无法确认原账号仓库，不重试 " .. item.detail)
      result_event(item.run_id, "release_unknown", item.eid, nil, nil, nil, "无法确认原账号仓库")
    end
  elseif request.code ~= nil and request.code ~= 0 then
    for _, item in ipairs(items) do
      audit("放生结果 · 服务器拒绝 " .. item.detail .. " 错误码=" .. request.code)
      result_event(item.run_id, "release_failed", item.eid, nil, nil, nil, "服务器拒绝：" .. request.code)
    end
  else
    local ok, inventory = pcall(read_pet_inventory)
    local all_gone = false
    if request.code == 0 and ok then
      all_gone = true
      for _, item in ipairs(items) do
        if inventory[item.guid] then
          all_gone = false
          break
        end
      end
    end
    if all_gone then
      if request.tracking == tracked_catches then release_total = release_total + #items end
      last_release_at = now_sec()
      pcall(M.dismiss_popups, false)
      for _, item in ipairs(items) do
        audit("放生结果 · 成功，已确认离库 " .. item.detail)
        result_event(item.run_id, "released", item.eid, nil, nil, nil, "已确认离库")
        result_event(item.run_id, "event", "", "", nil, nil, string.format("%s已放生", item.pet_name or "奇波"))
      end
    elseif now_sec() < request.deadline then
      return "pending"
    else
      for _, item in ipairs(items) do
        if request.code == 0 and ok and not inventory[item.guid] then
          if request.tracking == tracked_catches then release_total = release_total + 1 end
          audit("放生结果 · 成功，已确认离库 " .. item.detail)
          result_event(item.run_id, "released", item.eid, nil, nil, nil, "已确认离库")
          result_event(item.run_id, "event", "", "", nil, nil, string.format("%s已放生", item.pet_name or "奇波"))
        else
          audit("放生结果 · 超时，无法确认回包及离库，不重试 " .. item.detail)
          result_event(item.run_id, "release_unknown", item.eid, nil, nil, nil, "超时，无法确认离库")
        end
      end
    end
  end
  pending_release = nil
  return "settled"
end

function M.upkeep_audit()
  upkeep_confirm()
  return M.take_audit_events()
end

-- 查询是否仍有刚抓获待核对评分、待批量提交或等待离库确认的奇波（供停止后优雅排空结算，不丢单）
function M.upkeep_pending_count()
  local cnt = #release_queue
  if pending_release ~= nil then
    cnt = cnt + #(pending_release.items or {})
  end
  for _, entry in pairs(tracked_catches) do
    if not entry.finished then cnt = cnt + 1 end
  end
  return tostring(cnt)
end

local WORK_JOB_ORDER = {1, 2, 3, 4, 5, 6, 7, 9, 11}
local WORK_JOB_NAMES = {
  [1] = "燃火", [2] = "手工", [3] = "伐木", [4] = "元素", [5] = "耕作",
  [6] = "浇水", [7] = "采矿", [9] = "照料", [11] = "锻造",
}

local TALENT_LV_PCT = {[1] = 0.03, [2] = 0.05, [3] = 0.10}
local HATCH_LV_SEC = {[1] = 900, [2] = 1350, [3] = 1800}
local PIONEER_SUBS = {
  [100103] = true, [100203] = true, [200101] = true, [200301] = true, [200401] = true,
  [300301] = true, [300402] = true, [300501] = true, [300602] = true, [300702] = true, [800801] = true,
}
local DOUBLE_SUBS = {[200102] = true, [200302] = true, [200402] = true}
local REFUND_SUBS = {[300302] = true, [300401] = true, [300502] = true, [300601] = true, [300701] = true}

-- 与小玉工具箱 assets/data/labor-output-rates.json 一致的分段线性锚点（仅在游戏配表不可用或离线单测时兜底）。
local EFF_ANCHORS = {
  GatherTimeReduct = {{1,100},{86,2735},{100,3182}},
  TimeReduct = {{1,100},{80,8000},{100,9000}},
  WaterTimeReduct = {{1,100},{20,385},{39,632},{40,654},{59,901},{60,909},{70,1150},{80,1453},{90,1736},{100,2000}},
  AccessoryTimeReduct = {{1,1667},{20,2857},{40,5000},{60,6000},{70,6667},{80,7143},{90,7500},{100,8000}},
  SeedRecycle = {{1,100},{20,480},{100,2000}},
  EggTimeReduct = {{1,1667},{20,3750},{40,5000},{60,5833},{70,6296},{80,6667},{90,6970},{100,7222}},
}
local eff_cache = {}

local function fallback_eff_bp(field, grade)
  local pts = EFF_ANCHORS[field]
  if not pts then return 0 end
  local g = math.max(1, math.min(100, math.floor(safe_num(grade, 1))))
  for i = 1, #pts - 1 do
    local x1, y1 = pts[i][1], pts[i][2]
    local x2, y2 = pts[i + 1][1], pts[i + 1][2]
    if g >= x1 and g <= x2 then
      if x2 == x1 then return y1 end
      return y1 + (y2 - y1) * (g - x1) / (x2 - x1)
    end
  end
  return pts[#pts][2]
end

local function labor_eff_rate(field, grade)
  local g = math.max(1, math.min(100, math.floor(safe_num(grade, 0))))
  if g <= 0 then return 0 end
  local cached = eff_cache[g]
  if cached == nil then
    cached = false
    local ok_tpl, tpl = pcall(function() return L_GameTpl and L_GameTpl:getHomeLaborEfficiencyTpl() end)
    if ok_tpl and tpl ~= nil then
      local ok_row, row = pcall(function() return tpl:getTplById(g) end)
      if ok_row and row ~= nil then
        local item = {}
        for _, fld in ipairs({"GatherTimeReduct", "WaterTimeReduct", "SeedRecycle", "AccessoryTimeReduct", "EggTimeReduct", "TimeReduct"}) do
          local ok_v, v = pcall(function() return row[fld] end)
          if ok_v and type(v) == "number" then item[fld] = v end
        end
        if next(item) ~= nil then cached = item end
      end
    end
    eff_cache[g] = cached
  end
  if type(cached) == "table" and type(cached[field]) == "number" then
    return cached[field] / 10000.0
  end
  return fallback_eff_bp(field, g) / 10000.0
end

local function read_pet_talents(pet)
  local raw = nil
  if type(pet) == "table" then
    if type(pet.talent_id) == "table" then
      raw = pet.talent_id
    elseif type(pet.talent_ids) == "table" then
      raw = pet.talent_ids
    elseif L_PetStore and type(L_PetStore.getPetTalentIdList) == "function" then
      local ok, list = pcall(function() return L_PetStore:getPetTalentIdList(pet) end)
      if ok and type(list) == "table" then raw = list end
    end
  end
  local tal = {pioneer = {}, dbl = {}, refund = {}, hatch = 0}
  if type(raw) ~= "table" then return tal end
  local ids = {}
  if tonumber(raw.Count) and tonumber(raw.Count) > 0 then
    for i = 0, tonumber(raw.Count) - 1 do
      if raw[i] ~= nil then ids[#ids + 1] = tonumber(raw[i]) end
    end
  else
    for _, v in pairs(raw) do
      local n = tonumber(v)
      if n and n > 0 then ids[#ids + 1] = n end
    end
  end
  for _, tid in ipairs(ids) do
    if tid and tid > 100000 then
      local sub = math.floor(tid / 100)
      local lv = math.floor(tid / 10) % 10
      local fam = math.floor(tid / 10000)
      if lv >= 1 and lv <= 3 then
        if sub == 500102 then
          tal.hatch = math.max(tal.hatch, HATCH_LV_SEC[lv] or 0)
        elseif PIONEER_SUBS[sub] then
          tal.pioneer[fam] = math.max(tal.pioneer[fam] or 0, TALENT_LV_PCT[lv] or 0)
        elseif DOUBLE_SUBS[sub] then
          tal.dbl[fam] = math.max(tal.dbl[fam] or 0, TALENT_LV_PCT[lv] or 0)
        elseif fam == 2005 then
          tal.dbl[sub] = math.max(tal.dbl[sub] or 0, TALENT_LV_PCT[lv] or 0)
        elseif REFUND_SUBS[sub] then
          tal.refund[fam] = math.max(tal.refund[fam] or 0, lv)
        end
      end
    end
  end
  return tal
end

local PROTECT_TRACKS = {
  {id = "fire_eff", job = 1, label = "熔炉效率", kind = "eff", field = "TimeReduct", pkey = 3003, requires_pioneer_lv3 = true, slot_n = 1, preview = true},
  {id = "fire_ref", job = 1, label = "熔炉返料", kind = "refund", rkey = 3003, slot_n = 1, preview = true},
  {id = "leather_eff", job = 2, label = "制革效率", kind = "eff", field = "TimeReduct", pkey = 3004, requires_pioneer_lv3 = true, slot_n = 1, preview = true},
  {id = "leather_ref", job = 2, label = "制革返料", kind = "refund", rkey = 3004, slot_n = 1, preview = true},
  {id = "spin_eff", job = 2, label = "纺车效率", kind = "eff", field = "TimeReduct", pkey = 3007, requires_pioneer_lv3 = true, slot_n = 1, preview = true},
  {id = "spin_ref", job = 2, label = "纺车返料", kind = "refund", rkey = 3007, slot_n = 1, preview = true},
  {id = "mill_eff", job = 2, label = "磨坊效率", kind = "eff", field = "TimeReduct", pkey = 3006, requires_pioneer_lv3 = true, slot_n = 1, preview = true},
  {id = "mill_ref", job = 2, label = "磨坊返料", kind = "refund", rkey = 3006, slot_n = 1, preview = true},
  {id = "lumber_eff", job = 3, label = "林果园", kind = "eff", field = "GatherTimeReduct", pkey = 2001, dkey = 2001, slot_n = 1, preview = true},
  {id = "elem_eff", job = 4, label = "石炉效率", kind = "eff", field = "TimeReduct", pkey = 3005, requires_pioneer_lv3 = true, slot_n = 1, preview = true},
  {id = "elem_ref", job = 4, label = "石炉返料", kind = "refund", rkey = 3005, slot_n = 1, preview = true},
  {id = "altar_1", job = 4, label = "暗祭坛", kind = "eff", field = "GatherTimeReduct", dkey = 200501, requires_double = true, slot_n = 1},
  {id = "altar_2", job = 4, label = "地祭坛", kind = "eff", field = "GatherTimeReduct", dkey = 200502, requires_double = true, slot_n = 1},
  {id = "altar_3", job = 4, label = "水祭坛", kind = "eff", field = "GatherTimeReduct", dkey = 200503, requires_double = true, slot_n = 1},
  {id = "altar_4", job = 4, label = "火祭坛", kind = "eff", field = "GatherTimeReduct", dkey = 200504, requires_double = true, slot_n = 1},
  {id = "altar_5", job = 4, label = "风祭坛", kind = "eff", field = "GatherTimeReduct", dkey = 200505, requires_double = true, slot_n = 1},
  {id = "altar_6", job = 4, label = "冰祭坛", kind = "eff", field = "GatherTimeReduct", dkey = 200506, requires_double = true, slot_n = 1},
  {id = "altar_7", job = 4, label = "雷祭坛", kind = "eff", field = "GatherTimeReduct", dkey = 200507, requires_double = true, slot_n = 1},
  {id = "altar_8", job = 4, label = "木祭坛", kind = "eff", field = "GatherTimeReduct", dkey = 200508, requires_double = true, slot_n = 1},
  {id = "altar_9", job = 4, label = "光祭坛", kind = "eff", field = "GatherTimeReduct", dkey = 200509, requires_double = true, slot_n = 1},
  {id = "farm_sow", job = 5, label = "播种综合", kind = "sow", field = "SeedRecycle", pkey = 1001, slot_n = 1, preview = true},
  {id = "farm_harvest", job = 5, label = "收获纯分", kind = "pure", slot_n = 1, preview = true},
  {id = "water_eff", job = 6, label = "浇水成熟", kind = "water", field = "WaterTimeReduct", pkey = 1002, slot_n = 1, preview = true},
  {id = "mine_eff", job = 7, label = "矿场", kind = "eff", field = "GatherTimeReduct", pkey = 2003, dkey = 2003, slot_n = 5, preview = true},
  {id = "care_pasture", job = 9, label = "牧场纯分", kind = "pure", slot_n = 1, preview = true},
  {id = "care_hunt", job = 9, label = "投食点", kind = "eff", field = "GatherTimeReduct", pkey = 2004, dkey = 2004, slot_n = 1, preview = true},
  {id = "care_hatch", job = 9, label = "孵化桩", kind = "hatch", field = "EggTimeReduct", slot_n = 3, preview = true},
  {id = "forge_eff", job = 11, label = "锻造铺", kind = "grade_pioneer", field = "AccessoryTimeReduct", pkey = 8008, slot_n = 1, preview = true},
}

local function parse_work_max_spec(spec)
  local out = {}
  if type(spec) ~= "string" or spec == "" then return out end
  for jid_s, max_s in spec:gmatch("(%d+):(%d+)") do
    local jid = tonumber(jid_s)
    local wmax = tonumber(max_s)
    if jid and wmax and wmax > 0 then
      out[jid] = wmax
    end
  end
  return out
end

local function eval_track_value(tr, grade, tal)
  if not grade or grade <= 0 then return nil, nil end
  tal = tal or {pioneer = {}, dbl = {}, refund = {}, hatch = 0}
  if tr.kind == "pure" then
    return grade, string.format("%d分", grade)
  end
  if tr.kind == "grade_pioneer" then
    local pr = tr.pkey and (tal.pioneer[tr.pkey] or 0) or 0
    local val = grade + pr
    local desc = pr > 0 and string.format("%d分+先锋%d%%", grade, math.floor(pr * 100 + 0.5)) or string.format("%d分", grade)
    return val, desc
  end
  if tr.kind == "refund" then
    local lv = tal.refund[tr.rkey] or 0
    if lv < 3 then return nil, nil end
    return grade, string.format("Lv3/%d分", grade)
  end
  if tr.kind == "sow" then
    local pr = tal.pioneer[tr.pkey] or 0
    local sr = labor_eff_rate(tr.field, grade)
    local val = 1.0 / math.max(0.01, (1.0 - pr) * (1.0 - sr)) - 1.0
    local desc = pr > 0 and string.format("%d分+先锋%d%%", grade, math.floor(pr * 100 + 0.5)) or string.format("%d分", grade)
    return val, desc
  end
  if tr.kind == "water" then
    local pr = tal.pioneer[tr.pkey] or 0
    local wr = labor_eff_rate(tr.field, grade)
    local rem = math.max(0.01, (1.0 - wr) - pr)
    local val = 1.0 / rem - 1.0
    local desc = pr > 0 and string.format("%d分+先锋%d%%", grade, math.floor(pr * 100 + 0.5)) or string.format("%d分", grade)
    return val, desc
  end
  if tr.kind == "hatch" then
    local er = labor_eff_rate(tr.field, grade)
    local sec = math.max(1.0, 18000.0 * (1.0 - er) - (tal.hatch or 0))
    local val = 18000.0 / sec - 1.0
    local desc = (tal.hatch or 0) > 0 and string.format("%d分-%ds", grade, tal.hatch) or string.format("%d分", grade)
    return val, desc
  end
  local pr = tr.pkey and (tal.pioneer[tr.pkey] or 0) or 0
  local dr = tr.dkey and (tal.dbl[tr.dkey] or 0) or 0
  if tr.requires_pioneer_lv3 and pr < 0.099 then return nil, nil end
  if tr.requires_double and dr <= 0 then return nil, nil end
  local br = labor_eff_rate(tr.field, grade)
  local val = (1.0 + dr) / math.max(0.01, (1.0 - br) * (1.0 - pr)) - 1.0
  local tags = {string.format("%d分", grade)}
  if pr > 0 then tags[#tags + 1] = string.format("先锋%d%%", math.floor(pr * 100 + 0.5)) end
  if dr > 0 then tags[#tags + 1] = string.format("双倍%d%%", math.floor(dr * 100 + 0.5)) end
  return val, table.concat(tags, "+")
end

local function format_track_metric(tr, val)
  if tr.kind == "pure" then
    return string.format("%d分", math.floor(val + 0.5))
  end
  if tr.kind == "grade_pioneer" then
    local g = math.floor(val + 1e-6)
    local pr = val - g
    if pr >= 0.005 then
      return string.format("%d分+先锋%d%%", g, math.floor(pr * 100 + 0.5))
    end
    return string.format("%d分", g)
  end
  if tr.kind == "refund" then
    if val <= 0 then return "Lv3" end
    return string.format("Lv3/%d分", math.floor(val + 0.5))
  end
  if tr.requires_pioneer_lv3 then
    return string.format("Lv3/+%.1f%%", val * 100.0)
  end
  return string.format("+%.1f%%", val * 100.0)
end

local function track_beats_baseline(tr, val, info)
  if not val or not info then return false end
  if tr.kind == "refund" then
    if info.count < tr.slot_n then return true end
    if info.floor_used then return val >= info.baseline end
    return val > info.baseline
  end
  if tr.kind == "pure" then
    if info.floor_used then return val >= info.baseline end
    return val > info.baseline
  end
  if info.floor_used then return val >= info.baseline - 1e-6 end
  return val > info.baseline + 1e-6
end

-- 按当前仓库实时计算全赛道动态保护线（评分 + 对口天赋综合效率 + 返料 Lv.3 专属赛道）：
-- 1. 排除当前待判定奇波自身、正在等待离库的奇波以及同批尚未核对完成的新奇波；
-- 2. 矿场按前 5 只，孵化桩按前 3 只，其余各岗位均仅比第 1 名；
-- 3. 效率/纯分赛道基准线 = max(仓库第 N 名, 「当前世界上限 − 10 分」的基础效率/分数)；
--    其中 5 个返料加工台效率赛道仅统计携带对应先锋 Lv.3（减时 10%）的奇波，保底按「世界上限 − 10 分 + 先锋 Lv.3」；
--    9 个元素祭坛赛道仅统计携带对应元素能手天赋的奇波，保底按「世界上限 − 10 分 + Lv.3 双倍 10%」；
-- 4. 返料天性赛道特别对待：仅保护 Lv.3 返料，不足 3 只无条件留凑齐；凑满 3 只后同样套用「世界上限 − 10 分」保底。
local function compute_dynamic_track_lines(inventory, work_max, exclude_guid)
  local buckets = {}
  for _, tr in ipairs(PROTECT_TRACKS) do buckets[tr.id] = {} end
  if type(inventory) == "table" then
    local queued_set = {}
    for _, q in ipairs(release_queue) do
      if q.guid then queued_set[q.guid] = true end
    end
    local pending_set = pending_release and pending_release.guid_set or nil
    for g, p in pairs(inventory) do
      local skip = (exclude_guid ~= nil and g == exclude_guid)
        or (pending_set and pending_set[g] == true)
        or (queued_set[g] == true)
        or (tracked_catches and tracked_catches[g] and not tracked_catches[g].finished)
      if not skip then
        local ok_g, grades = pcall(read_work_grades, p)
        if ok_g and type(grades) == "table" then
          local tal = read_pet_talents(p)
          for _, tr in ipairs(PROTECT_TRACKS) do
            local sc = grades[tr.job]
            if sc and sc > 0 then
              local val, desc = eval_track_value(tr, sc, tal)
              if val ~= nil then
                local b = buckets[tr.id]
                b[#b + 1] = {val = val, desc = desc, grade = sc}
              end
            end
          end
        end
      end
    end
  end

  local result = {}
  for _, tr in ipairs(PROTECT_TRACKS) do
    local arr = buckets[tr.id]
    table.sort(arr, function(a, b)
      if a.val ~= b.val then return a.val > b.val end
      return a.grade > b.grade
    end)
    local wmax = (type(work_max) == "table" and work_max[tr.job]) or 0
    local floor_grade = wmax > 0 and math.max(0, wmax - 10) or 0
    local nth_item = (#arr >= tr.slot_n) and arr[tr.slot_n] or nil
    local top1_item = arr[1]
    local nth_val = nth_item and nth_item.val or 0
    local top1_val = top1_item and top1_item.val or 0
    local baseline = 0
    local floor_val = 0
    local floor_used = false
    if tr.kind == "refund" then
      -- 返料天性：不足 3 只 Lv.3 时无条件保留凑齐；凑满 3 只后同样套用世界保底分，避免旧低分导致世界 5 低分被误留。
      if #arr < tr.slot_n then
        baseline = 0
      elseif floor_grade > 0 and floor_grade > nth_val then
        baseline = floor_grade
        floor_used = true
      else
        baseline = nth_val
      end
    else
      if floor_grade > 0 then
        local floor_tal = nil
        if tr.requires_pioneer_lv3 and tr.pkey then
          floor_tal = {pioneer = {[tr.pkey] = 0.10}, dbl = {}, refund = {}, hatch = 0}
        elseif tr.requires_double and tr.dkey then
          floor_tal = {pioneer = {}, dbl = {[tr.dkey] = 0.10}, refund = {}, hatch = 0}
        end
        floor_val = eval_track_value(tr, floor_grade, floor_tal) or 0
      end
      if wmax > 0 then
        if floor_val > nth_val then
          baseline = floor_val
          floor_used = true
        else
          baseline = nth_val
        end
      else
        baseline = top1_val
      end
    end
    result[tr.id] = {
      track = tr,
      baseline = baseline,
      nth_val = nth_val,
      nth_desc = nth_item and nth_item.desc or "",
      top1_val = top1_val,
      top1_desc = top1_item and top1_item.desc or "",
      count = #arr,
      world_max = wmax,
      floor_grade = floor_grade,
      floor_used = floor_used,
    }
  end
  return result
end

local function json_esc(s)
  return tostring(s or ""):gsub("\\", "\\\\"):gsub('"', '\\"')
end

function M.work_protect_snapshot(work_max_spec, player_lv)
  local ok, inventory = pcall(read_pet_inventory)
  if not ok or type(inventory) ~= "table" then return "" end
  local work_max = parse_work_max_spec(work_max_spec)
  local track_lines = compute_dynamic_track_lines(inventory, work_max, nil)
  local job_parts = {}
  for _, jid in ipairs(WORK_JOB_ORDER) do
    local wmax = work_max[jid] or 0
    local slot_n = jid == 7 and 5 or 3
    local tparts = {}
    local primary_text = ""
    local primary_baseline = 0
    for _, tr in ipairs(PROTECT_TRACKS) do
      if tr.job == jid and tr.preview then
        local info = track_lines[tr.id]
        local btext = format_track_metric(tr, info.baseline)
        if primary_text == "" then
          slot_n = tr.slot_n
          primary_text = btext
          primary_baseline = math.floor(info.baseline + 0.5)
        end
        tparts[#tparts + 1] = string.format(
          '{"id":"%s","label":"%s","kind":"%s","slot_n":%d,"baseline":%.4f,"baseline_text":"%s","nth_text":"%s","top1_text":"%s","count":%d,"floor_grade":%d,"floor_used":%s}',
          tr.id, json_esc(tr.label), tr.kind, tr.slot_n, info.baseline, json_esc(btext),
          json_esc(info.nth_desc), json_esc(info.top1_desc), info.count, info.floor_grade,
          info.floor_used and "true" or "false")
      end
    end
    job_parts[#job_parts + 1] = string.format(
      '{"job":%d,"slot_n":%d,"world_max":%d,"baseline":%d,"primary_text":"%s","tracks":[%s]}',
      jid, slot_n, wmax, primary_baseline, json_esc(primary_text), table.concat(tparts, ","))
  end
  return string.format('{"schema":2,"player_level":%d,"lines":[%s]}',
    math.max(0, math.floor(safe_num(player_lv, 0))), table.concat(job_parts, ","))
end

local function parse_target_jobs(spec)
  local set, list = {}, {}
  local valid = {}
  for _, jid in ipairs(WORK_JOB_ORDER) do valid[jid] = true end
  if type(spec) == "number" then
    local n = math.floor(spec)
    if valid[n] then set[n] = true; list[1] = n end
  elseif type(spec) == "string" then
    local seen = {}
    for tok in spec:gmatch("%d+") do
      local n = tonumber(tok)
      if n then
        n = math.floor(n)
        if valid[n] and not seen[n] then
          seen[n] = true
          set[n] = true
        end
      end
    end
    for _, jid in ipairs(WORK_JOB_ORDER) do
      if set[jid] then list[#list + 1] = jid end
    end
  elseif type(spec) == "table" then
    for _, v in ipairs(spec) do
      local n = tonumber(v)
      if n then
        n = math.floor(n)
        if valid[n] then set[n] = true end
      end
    end
    for _, jid in ipairs(WORK_JOB_ORDER) do
      if set[jid] then list[#list + 1] = jid end
    end
  end
  return list, set
end

local function parse_target_thresholds(spec, fallback)
  local map = {}
  local min_v = nil
  if type(spec) == "number" then
    local n = math.floor(spec)
    return map, n > 0 and n or fallback
  end
  if type(spec) == "string" then
    local single = tonumber(spec)
    if single then
      local n = math.floor(single)
      return map, n > 0 and n or fallback
    end
    for js, ss in spec:gmatch("(%d+)%s*:%s*(%d+)") do
      local jid, sc = tonumber(js), tonumber(ss)
      if jid and sc and sc > 0 then
        map[jid] = math.floor(sc)
        if not min_v or map[jid] < min_v then min_v = map[jid] end
      end
    end
  end
  return map, min_v or fallback
end

-- release_mode: 0=不放生, 1=仅放生不达标工作奇波, 2=放生本次所有非保护普通奇波
-- work_job_spec 兼容单个工种 ID（数字）或逗号分隔多工种字符串（如 "5,6,7"）
-- work_min_score 兼容单个门槛数字或按工种映射字符串（如 "5:83,6:88,7:83"）
-- batch_min / flush_now（可选）：批量聚合放生阈值与立即冲刷开关；省略时默认 batch_min=1 立即打包提交。
function M.upkeep_step(release_mode, work_job_spec, work_min_score, s, ss, sss, group, minimum, other_work_threshold, other_work_mode, work_max_spec, batch_min, flush_now)
  release_mode = safe_num(release_mode, 0)
  batch_min = math.max(1, math.floor(safe_num(batch_min, 1)))
  flush_now = (flush_now == true)
  local target_jobs, target_job_set = parse_target_jobs(work_job_spec)
  local has_target_jobs = #target_jobs > 0
  local target_thresholds, default_min_score = parse_target_thresholds(work_min_score, 50)
  local function job_threshold(jid)
    return target_thresholds[jid] or default_min_score
  end
  other_work_threshold = safe_num(other_work_threshold, default_min_score)
  if other_work_threshold <= 0 then other_work_threshold = default_min_score end
  local use_auto_other = (other_work_mode == "auto")
  local work_max = use_auto_other and parse_work_max_spec(work_max_spec) or nil
  local function threshold(value, default)
    local n = safe_num(value, default)
    return n >= 0 and n <= 6 and n % 1 == 0 and n or default
  end
  group = safe_num(group, 7)
  if group ~= 3 and group ~= 5 and group ~= 6 and group ~= 7 then group = 7 end
  local rules = {threshold(s, 0), threshold(ss, 0), threshold(sss, 0), group = group, minimum = threshold(minimum, 1)}
  local upkeep_ok, upkeep_err = pcall(function()
    -- 优先结算上一批在途放生确认，确保离库后同一拍即可衔接下一批，不依赖外部 flush_audit 周期
    upkeep_confirm()
    if not base_guids or (next(tracked_catches) == nil and #release_queue == 0) then return end
    if inventory_owner() ~= base_owner then return end
    local inventory = read_pet_inventory()
    local now = now_sec()
    local queued_set = {}
    for _, q in ipairs(release_queue) do
      if q.guid then queued_set[q.guid] = true end
    end
    local pending_set = pending_release and pending_release.guid_set or nil
    for guid, entry in pairs(tracked_catches) do
      if not entry.finished then
        local pet = inventory[guid]
        if pet then entry.seen = entry.seen or now end
        local detail = string.format("%s 入库ID=%s", entry.card_detail, guid)
        local ready = pet and now - entry.seen >= 2.5
        local grade, matched_job_id, other_high, grades_complete
        local target_passed, target_hit, target_miss = false, nil, nil
        if ready and has_target_jobs then
          local ok, grades, complete = pcall(read_work_grades, pet)
          if ok and type(grades) == "table" then
            grades_complete = complete
            for _, jid in ipairs(target_jobs) do
              local gval = grades[jid]
              if gval and (not grade or gval > grade) then
                grade = gval
                matched_job_id = jid
              end
            end
            if use_auto_other then
              local pet_tal = read_pet_talents(pet)
              local dyn = compute_dynamic_track_lines(inventory, work_max, guid)
              local best_target_prio, best_target_miss_gap = -1e18, -1e18
              local best_other_prio = -1e18
              for _, tr in ipairs(PROTECT_TRACKS) do
                local sc = grades[tr.job]
                if sc and sc > 0 then
                  local val, desc = eval_track_value(tr, sc, pet_tal)
                  local info = dyn[tr.id]
                  if val ~= nil and info then
                    local pass = track_beats_baseline(tr, val, info)
                    local prio = 0
                    if tr.kind == "refund" then
                      prio = 1000 + (val - info.baseline)
                    elseif tr.kind == "pure" then
                      prio = val - info.baseline
                    else
                      prio = (val - info.baseline) * 100
                    end
                    local rec = {
                      job_id = tr.job,
                      grade = sc,
                      track = tr,
                      val = val,
                      desc = desc,
                      baseline = info.baseline,
                      baseline_text = format_track_metric(tr, info.baseline),
                      val_text = format_track_metric(tr, val),
                      slot_n = tr.slot_n,
                      count = info.count,
                      world_max = info.world_max,
                      floor_used = info.floor_used,
                      auto = true,
                    }
                    if target_job_set[tr.job] then
                      if pass and prio > best_target_prio then
                        best_target_prio = prio
                        target_hit = rec
                      elseif not pass and prio > best_target_miss_gap then
                        best_target_miss_gap = prio
                        target_miss = rec
                      end
                    else
                      if pass and prio > best_other_prio then
                        best_other_prio = prio
                        other_high = rec
                      end
                    end
                  end
                end
              end
              target_passed = (target_hit ~= nil)
              if target_hit then
                grade = target_hit.grade
                matched_job_id = target_hit.job_id
              elseif target_miss then
                grade = target_miss.grade
                matched_job_id = target_miss.job_id
              end
            else
              for _, jid in ipairs(target_jobs) do
                local val = grades[jid]
                local th = job_threshold(jid)
                if val and val >= th then
                  if not target_passed or val > (grade or 0) then
                    target_passed = true
                    grade = val
                    matched_job_id = jid
                  end
                end
              end
              for job_id, value in pairs(grades) do
                if not target_job_set[job_id] and value >= other_work_threshold then
                  other_high = {job_id = job_id, grade = value, baseline = other_work_threshold, auto = false}
                  break
                end
              end
            end
          end
          if other_high and not target_passed then
            if other_high.auto then
              local jname = WORK_JOB_NAMES[other_high.job_id] or tostring(other_high.job_id)
              local cmp = other_high.floor_used and "≥" or ">"
              detail = string.format("%s 其他工种=%s·%s(%d) 实力=%s(%s) 保护线=%s%s(前%d)", detail,
                jname, other_high.track.label, other_high.job_id,
                other_high.val_text, other_high.desc, cmp, other_high.baseline_text, other_high.slot_n)
            else
              detail = string.format("%s 其他工种=%d 评分=%d 保护线=%d", detail,
                other_high.job_id, other_high.grade, other_high.baseline)
            end
          elseif grades_complete == false then
            detail = detail .. " 工种评分资料不完整"
          end
          if grade then
            local disp_job = matched_job_id or target_jobs[1] or 0
            local disp_jname = WORK_JOB_NAMES[disp_job] or tostring(disp_job)
            local disp_th = job_threshold(disp_job)
            if use_auto_other then
              local tref = target_hit or target_miss
              if tref then
                local cmp = tref.floor_used and "≥" or ">"
                detail = string.format("%s 工种=%s(%d) 评分=%d 赛道=%s 实力=%s(%s) 动态线=%s%s(前%d)",
                  detail, disp_jname, disp_job, grade, tref.track.label, tref.val_text, tref.desc, cmp, tref.baseline_text, tref.slot_n)
              else
                detail = string.format("%s 工种=%s(%d) 评分=%d 原因=无对口Lv3天赋", detail, disp_jname, disp_job, grade)
              end
            else
              detail = string.format("%s 工种=%s(%d) 评分=%d 门槛=%d", detail, disp_jname, disp_job, grade, disp_th)
            end
            if not entry.scored then
              entry.scored = true
              if target_passed then work_passed = work_passed + 1 else work_missed = work_missed + 1 end
              if use_auto_other and target_hit then
                last_work_note = string.format("%s %s·%s %s", clean_str(pet.pet_name), disp_jname, target_hit.track.label, target_hit.val_text)
              elseif use_auto_other and not target_miss then
                last_work_note = string.format("%s %s%d分（无对口Lv3天赋）", clean_str(pet.pet_name), disp_jname, grade)
              else
                last_work_note = string.format("%s %s评分%d（门槛%d）", clean_str(pet.pet_name), disp_jname, grade, disp_th)
              end
              audit("工作评分 · " .. (target_passed and "达标保留 " or "不达标 ") .. detail)
              local ev_detail = nil
              if use_auto_other and target_hit then
                local cmp = target_hit.floor_used and "≥" or ">"
                ev_detail = string.format("%s·%s %s(%s) 达标(%s%s)", disp_jname, target_hit.track.label, target_hit.val_text, target_hit.desc, cmp, target_hit.baseline_text)
              elseif use_auto_other and target_miss and not other_high then
                local cmp = target_miss.floor_used and "≥" or ">"
                ev_detail = string.format("%s·%s %s(%s) 未达动态线(%s%s)", disp_jname, target_miss.track.label, target_miss.val_text, target_miss.desc, cmp, target_miss.baseline_text)
              elseif use_auto_other and not target_miss and not other_high then
                ev_detail = string.format("%s %d分 · 无对口Lv3天赋", disp_jname, grade)
              elseif not use_auto_other then
                ev_detail = string.format("%s %d分%s", disp_jname, grade, target_passed and string.format(" 达标(≥%d)", disp_th) or string.format(" 未达%d", disp_th))
              end
              result_event(result_run_id, target_passed and "passed" or "below", entry.eid, nil, nil, grade, ev_detail)
            end
          end
        end
        if ready and target_passed then
          entry.finished = true
        elseif ready and other_high then
          entry.finished = true
          audit("放生保护 · 其他工种高分保留 " .. detail)
          if other_high.auto then
            local jname = WORK_JOB_NAMES[other_high.job_id] or ("工种" .. tostring(other_high.job_id))
            local cmp = other_high.floor_used and "≥" or ">"
            if other_high.track.kind == "refund" and other_high.count < other_high.slot_n then
              result_event(result_run_id, "protected", entry.eid, nil, nil, nil,
                string.format("%s·%s %s（补齐Lv3前%d）", jname, other_high.track.label, other_high.desc, other_high.slot_n))
            else
              result_event(result_run_id, "protected", entry.eid, nil, nil, nil,
                string.format("%s·%s %s(%s) 满足保护线 %s%s（前%d）", jname, other_high.track.label,
                  other_high.val_text, other_high.desc, cmp, other_high.baseline_text, other_high.slot_n))
            end
          else
            result_event(result_run_id, "protected", entry.eid, nil, nil, nil,
              string.format("其他工种 %d 分达到保护线 %d", other_high.grade, other_high.baseline))
          end
        elseif ready and grades_complete == false then
          entry.finished = true
          audit("放生保护 · 工种评分资料不完整，保留 " .. detail)
          result_event(result_run_id, "protected", entry.eid, nil, nil, nil, "工种评分资料不完整，保留")
        elseif not ready or (has_target_jobs and not grade) then
          if now - (entry.seen or entry.started) > 15 then
            audit("工作评分 · 入库或评分未确认，保留 " .. detail)
            result_event(result_run_id, "unknown", entry.eid, nil, nil, nil, "入库或评分未确认，保留")
            entry.finished = true
          end
        elseif release_mode == 0 or (release_mode == 1 and not grade) then
          if grade and not target_passed then
            result_event(result_run_id, "below", entry.eid, nil, nil, grade, "已保留，未请求放生")
          end
          entry.finished = true
        else
          local ok_keep, reason, ranks = pcall(pet_keep_reason, pet, rules)
          if not ok_keep then reason = "unread" end
          if reason then
            if reason ~= "unread" or now - entry.seen > 15 then
              entry.finished = true
              audit("放生保护 · 保留 " .. detail .. " 原因=" .. reason)
              result_event(result_run_id, "protected", entry.eid, nil, nil, nil, reason)
            end
          else
            entry.finished = true
            if not queued_set[guid] and not (pending_set and pending_set[guid]) then
              queued_set[guid] = true
              detail = detail .. " " .. ranks
              local release_name = entry.pet_name
              if not release_name or release_name == "" then
                local ok_pn, pn = pcall(function() return pet and pet.pet_name end)
                if ok_pn and type(pn) == "string" and pn ~= "" then release_name = clean_str(pn) end
              end
              if not release_name or release_name == "" then
                release_name = tostring(entry.card_detail or ""):match("目标=([^%s]+)") or "奇波"
              end
              release_queue[#release_queue + 1] = {
                guid = guid,
                detail = detail,
                pet_name = release_name,
                run_id = result_run_id,
                eid = entry.eid,
                queued_at = now,
              }
              result_event(result_run_id, "releasing", entry.eid, nil, nil, nil,
                batch_min > 1 and "待批量放生" or "等待放生确认")
            end
          end
        end
      end
    end
    -- 批量聚合提交放生：攒满 batch_min 只、队列等待超时或到达冲刷节点（轮末/切图/停跑）时一次 ReqRemovePet 提交
    if not pending_release and #release_queue > 0 then
      local oldest_wait = now - (release_queue[1].queued_at or now)
      if flush_now or #release_queue >= batch_min or oldest_wait >= RELEASE_BATCH_MAX_WAIT_SEC then
        local take_n = math.min(#release_queue, RELEASE_BATCH_MAX_SIZE)
        local batch_items, guids, guid_set = {}, {}, {}
        for i = 1, take_n do
          local item = table.remove(release_queue, 1)
          if item then
            if inventory[item.guid] then
              batch_items[#batch_items + 1] = item
              guids[#guids + 1] = item.guid
              guid_set[item.guid] = true
            else
              audit("放生跳过 · 批量提交前已不在仓库 " .. item.detail)
              result_event(item.run_id, "release_unknown", item.eid, nil, nil, nil, "提交前已不在仓库")
            end
          end
        end
        if #batch_items > 0 then
          local request = {
            items = batch_items,
            guids = guids,
            guid_set = guid_set,
            owner = base_owner,
            tracking = tracked_catches,
            deadline = now + 15,
          }
          pending_release = request
          if #batch_items > 1 then
            audit(string.format("放生请求 · 批量提交 %d 只 [%s]", #batch_items, table.concat(guids, ",")))
          end
          for _, item in ipairs(batch_items) do
            audit("放生请求 · " .. item.detail)
            result_event(item.run_id, "releasing", item.eid, nil, nil, nil, "等待放生确认")
          end
          local sent, err = pcall(function()
            local mgr = CS.Lens.Gameplay.Modules.Azur.AzurWorld.petMgr
            mgr:ReqRemovePet(guids, function(reply)
              local code = tonumber(reply)
              if code == nil then
                local ok, value = pcall(function() return tonumber(reply.code) end)
                if ok then code = value end
              end
              request.code = code
              if code == 0 then
                last_release_at = now_sec()
                pcall(M.dismiss_popups, false)
              end
            end)
          end)
          if not sent then
            pending_release = nil
            for _, item in ipairs(batch_items) do
              audit("放生结果 · 调用失败 " .. item.detail .. " 原因=" .. clean_str(err))
              result_event(item.run_id, "release_failed", item.eid, nil, nil, nil, "放生调用失败")
            end
          end
        end
      end
    end
  end)
  if not upkeep_ok then
    audit("评分及放生检查 · 执行失败 原因=" .. clean_str(upkeep_err))
  end
  if last_release_at > 0 and (now_sec() - last_release_at) <= 6.0 then
    pcall(M.dismiss_popups, false)
  end
  return string.format("ok|%d|%d|%d|%s", release_total, work_passed, work_missed, last_work_note)
end

-- 温和异步卸载未使用的 Unity 资产（AssetBundle/贴图/Mesh），防止连续同图传送堆积显存与内存。
-- 仅在非传送、非加载、非星结期调用；复用单在途 AsyncOperation 避免并发重复触发。
function M.cleanup_assets(force)
  if tp ~= nil or job ~= nil or transfer_in_progress() then
    return "busy"
  end
  if cleanup_op ~= nil then
    local ok_d, done = pcall(function() return cleanup_op.isDone end)
    if ok_d and done == false then
      return "running"
    end
    cleanup_op = nil
  end
  local now = now_sec()
  if not force and last_cleanup_at > 0 and (now - last_cleanup_at) < 60.0 then
    return "cooldown"
  end
  prune_stale_hp_locks()
  local ok, op = pcall(function()
    return CS.UnityEngine.Resources.UnloadUnusedAssets()
  end)
  if ok and op ~= nil then
    cleanup_op = op
    last_cleanup_at = now
    return "started"
  end
  return "unavailable"
end

-- O(1) 只读采集显存与 Unity 内存占用（MB），供巡回高显存自动跨图清缓存判定。
-- 优先使用 Unity 图形驱动显存统计，若返回 0 依次回退贴图显存与 Unity 保留堆。
function M.memory_stats()
  local MB = 1048576.0
  local gfx_mb, vram_total_mb, unity_alloc_mb, unity_res_mb, mono_mb = 0, 0, 0, 0, 0
  local source = "none"
  pcall(function()
    local prof = CS.UnityEngine.Profiling.Profiler
    if prof then
      local ok_g, g = pcall(function() return prof.GetAllocatedMemoryForGraphicsDriver() end)
      if ok_g and tonumber(g) and tonumber(g) > 0 then
        gfx_mb = tonumber(g) / MB
        source = "gfx_driver"
      end
      local ok_a, a = pcall(function() return prof.GetTotalAllocatedMemoryLong() end)
      if ok_a and tonumber(a) and tonumber(a) > 0 then unity_alloc_mb = tonumber(a) / MB end
      local ok_r, r = pcall(function() return prof.GetTotalReservedMemoryLong() end)
      if ok_r and tonumber(r) and tonumber(r) > 0 then unity_res_mb = tonumber(r) / MB end
      local ok_m, m = pcall(function() return prof.GetMonoUsedSizeLong() end)
      if ok_m and tonumber(m) and tonumber(m) > 0 then mono_mb = tonumber(m) / MB end
    end
  end)
  if gfx_mb <= 0 then
    pcall(function()
      local tex = CS.UnityEngine.Texture
      if tex then
        local ok_t, tb = pcall(function() return tex.currentTextureMemory end)
        if ok_t and tonumber(tb) and tonumber(tb) > 0 then
          gfx_mb = tonumber(tb) / MB
          source = "texture_mem"
        end
      end
    end)
  end
  if gfx_mb <= 0 and unity_res_mb > 0 then
    gfx_mb = unity_res_mb
    source = "unity_reserved"
  end
  pcall(function()
    local si = CS.UnityEngine.SystemInfo
    if si then
      local ok_v, v = pcall(function() return si.graphicsMemorySize end)
      if ok_v and tonumber(v) and tonumber(v) > 0 then
        vram_total_mb = tonumber(v)
      end
    end
  end)
  return string.format("%.1f|%.0f|%.1f|%.1f|%.1f|%s",
    gfx_mb, vram_total_mb, unity_alloc_mb, unity_res_mb, mono_mb, source)
end

-- 自动关闭放生材料返还 / 星结获宠 / 升级与解锁等全屏结算弹窗，避免挡住主界面或卡住巡回流程
-- 注意：仅列游戏 PageConfigMap 实际存在的页面名，避免查询不存在页面时触发游戏 MJLog 持续刷 Error。
local REWARD_POPUP_PAGES = {
  "pageReward",
  "pageGetPet",
  "pageCommonRewardsTip",
  "pageGetPetEgg",
  "pageHeroFavorabilityLevelUp",
  "pagePlayerLevelUp",
  "PageHomeLevelUp",
  "pageSystemUnlock",
}

-- 致命 / 不可自动重连类关键词（顶号、封禁、维护、版本更新、登录过期、强制退出）：
-- 命中此类弹窗绝不关闭、也绝不自动点击「确认」，必须保留弹窗并通知宿主安全停机。
local NET_FATAL_KEYWORDS = {
  "顶号", "其他设备", "异地登录", "別の端末", "他の端末", "another device", "logged in elsewhere",
  "頂號", "其他設備", "其他裝置", "異地登錄", "異地登入",
  "封禁", "封号", "封號", "停權", "banned", "account suspended", "利用停止",
  "服务器维护", "伺服器維護", "停服", "维护", "維護", "版本过低", "版本過低", "需要更新",
  "メンテナンス", "アップデート", "maintenance",
  "重登", "重新登录", "重新登錄", "重新登入", "重新进入", "重新進入",
  "登录失效", "登錄失效", "登入失效", "登录已过期", "登錄已過期", "登入已過期",
  "账号异常", "帳號異常", "退出游戏", "退出遊戲", "退出登录", "退出登錄", "退出登入", "登出遊戲",
  "再ログイン", "re-login", "relogin", "login expired", "session expired",
}

-- 可尝试自动点击「确认」重连的网络断线类关键词（简中/繁中/日/英，大小写不敏感）：
-- 命中且未命中 NET_FATAL_KEYWORDS 时，绝不调用 L_UI:close() 强关，由宿主按开关与范围决定自动点确认重连或保留停机。
local NET_RETRYABLE_KEYWORDS = {
  "重新连接", "连接失效", "连接断开", "连接异常", "连接超时", "连接失败", "断开连接",
  "网络异常", "网络断开", "网络超时", "网络连接", "无法连接", "掉线", "断线", "断开",
  "是否重试", "重连",
  "重新連接", "連接失效", "連接斷開", "連接異常", "連接超時", "連接失敗", "斷開連接",
  "重新連線", "連線失效", "連線中斷", "連線斷開", "連線異常", "連線超時", "連線失敗", "斷開連線",
  "網路異常", "網路斷開", "網路中斷", "網路超時", "網路連接", "網路連線", "網絡異常", "網絡連接",
  "無法連接", "無法連線", "掉線", "斷線", "斷開", "是否重試", "重連", "重試連接", "重試連線",
  "再接続", "接続が切れ", "接続に失敗", "接続エラー", "通信エラー", "ネットワーク",
  "タイムアウト", "切断",
  "reconnect", "disconnect", "connection lost", "connection failed", "connection expired",
  "network error", "timed out", "timeout",
}

-- pageNetCommonTip（网络层通用弹窗）仅允许自动关闭明确无害的单按钮轻提示白名单；
-- 任何未知网络提示或双按钮确认框一律保留不关，彻底杜绝误关断线重连弹窗导致客户端卡死。
local NET_TIP_AUTO_CLOSE_KEYWORDS = {
  "无匹配种子", "物品不足", "无法星结", "不可星结", "无法捕捉", "不可捕捉",
  "目标不存在", "目标已消失", "操作过于频繁", "请求过于频繁", "操作频繁",
  "星结卡不足", "奇波小屋已满", "仓库已满", "捕捉失败", "星结失败",
  "距离过远", "超出范围", "不在范围内",
  "無匹配種子", "無法星結", "不可星結", "無法捕捉", "不可捕捉",
  "目標不存在", "目標已消失", "操作過於頻繁", "請求過於頻繁", "操作頻繁",
  "星結卡不足", "奇波小屋已滿", "倉庫已滿", "捕捉失敗", "星結失敗",
  "距離過遠", "超出範圍", "不在範圍內",
  "アイテムが不足", "操作が頻繁", "捕獲でき", "対象が存在",
}

-- 普通通用提示框（pageCommonTip 等）运行期黑名单：
-- 命中以下需人工确认关键词、断线类关键词或双按钮确认框时保留不关。
local COMMON_TIP_KEEP_KEYWORDS = {
  "版本", "更新", "放生", "消耗", "确认放生", "确认消耗", "确认退出",
  "上限已满", "存储上限", "背包已满", "是否继续",
  "確認放生", "確認消耗", "確認退出", "上限已滿", "儲存上限", "背包已滿", "是否繼續",
  "消費", "リリース", "上限", "confirm", "release", "consume",
}

local CANCEL_BTN_TOKENS = {
  ["取消"] = true, ["キャンセル"] = true, ["戻る"] = true, ["いいえ"] = true,
  ["cancel"] = true, ["no"] = true,
}

local CONFIRM_BTN_TOKENS = {
  ["确认"] = true, ["确定"] = true, ["確認"] = true, ["確定"] = true,
  ["はい"] = true, ["重试"] = true, ["重試"] = true, ["リトライ"] = true,
  ["confirm"] = true, ["ok"] = true, ["yes"] = true, ["retry"] = true,
}

local function truncate_utf8(s, max_bytes)
  if type(s) ~= "string" then return "" end
  if not max_bytes or max_bytes <= 0 or #s <= max_bytes then return s end
  local cut = max_bytes
  while cut > 0 do
    local b = s:byte(cut)
    -- 跳过 UTF-8 续字节 (10xxxxxx)，回退到多字节字符起始前
    if b >= 0x80 and b < 0xC0 then
      cut = cut - 1
    else
      -- 若当前字节是多字节字符起始，检查完整字符是否越界
      local char_len = 1
      if b >= 0xF0 then char_len = 4
      elseif b >= 0xE0 then char_len = 3
      elseif b >= 0xC0 then char_len = 2 end
      if cut + char_len - 1 > max_bytes then
        cut = cut - 1
      end
      break
    end
  end
  if cut <= 0 then return "…" end
  return s:sub(1, cut) .. "…"
end

local function extract_page_parts(page)
  local parts = {}
  if page == nil then return parts end
  local seen = {}
  pcall(function()
    local ok_go, go = pcall(function() return page.gameObject end)
    if (not ok_go or go == nil) then
      ok_go, go = pcall(function() return page:get_gameObject() end)
    end
    if not ok_go or go == nil then return end
    local comps = go:GetComponentsInChildren(typeof(CS.TMPro.TMP_Text), false)
    if comps == nil then
      comps = go:GetComponentsInChildren(typeof(CS.TMPro.TMP_Text), true)
    end
    if comps == nil then return end
    local n = tonumber(comps.Length) or 0
    for i = 0, math.min(n - 1, 95) do
      local txt = comps[i] and comps[i].text
      if type(txt) == "string" and txt ~= "" then
        local clean = txt:gsub("<[^>]+>", ""):gsub("[%c]+", " "):gsub("^%s+", ""):gsub("%s+$", "")
        if clean ~= "" and not seen[clean] then
          seen[clean] = true
          parts[#parts + 1] = clean
        end
      end
    end
  end)
  return parts
end

local function extract_page_text(page, max_len)
  local joined = table.concat(extract_page_parts(page), " | ")
  return truncate_utf8(joined, max_len)
end

local function text_contains_any(txt, needles)
  if type(txt) ~= "string" or txt == "" then return false end
  local lower_txt = txt:lower()
  for _, kw in ipairs(needles) do
    if txt:find(kw, 1, true) or lower_txt:find(kw:lower(), 1, true) then
      return true
    end
  end
  return false
end

local function has_dual_confirm_buttons(parts)
  if type(parts) ~= "table" then return false end
  local has_cancel, has_confirm = false, false
  for _, seg in ipairs(parts) do
    if type(seg) == "string" then
      local key = seg:lower()
      if CANCEL_BTN_TOKENS[seg] or CANCEL_BTN_TOKENS[key] then
        has_cancel = true
      end
      if CONFIRM_BTN_TOKENS[seg] or CONFIRM_BTN_TOKENS[key] then
        has_confirm = true
      end
      if has_cancel and has_confirm then return true end
    end
  end
  return false
end

-- 对通用提示框做统一分类：
-- 返回 "disconnect_fatal"（顶号/维护/封禁/需重登，绝不自动点确认）、
--      "disconnect_retryable"（瞬时网络断线重连，可按配置自动点确认重试）、
--      "keep"（需人工确认/未知网络框，保留不关）、
--      "close"（可安全自动关闭的无害单按钮提示）
local function classify_tip_popup(page_name, parts)
  local full_body = table.concat(parts or {}, " | ")
  if text_contains_any(full_body, NET_FATAL_KEYWORDS) then
    return "disconnect_fatal", full_body
  end
  if text_contains_any(full_body, NET_RETRYABLE_KEYWORDS) then
    return "disconnect_retryable", full_body
  end
  -- 任何带「取消 + 确认」双按钮的阻塞确认框绝不直接 L_UI:close()，避免绕过按钮回调锁死游戏状态机
  if has_dual_confirm_buttons(parts) then
    return "keep", full_body
  end
  local lower_name = type(page_name) == "string" and page_name:lower() or ""
  local is_net_tip = lower_name == "pagenetcommontip" or lower_name:find("nettip", 1, true) ~= nil
    or lower_name:find("netcommon", 1, true) ~= nil
  if is_net_tip then
    -- 网络通用弹窗采用严格白名单：仅关闭确认无害的单按钮轻提示
    if text_contains_any(full_body, NET_TIP_AUTO_CLOSE_KEYWORDS) then
      return "close", full_body
    end
    return "keep", full_body
  end
  if text_contains_any(full_body, COMMON_TIP_KEEP_KEYWORDS) then
    return "keep", full_body
  end
  return "close", full_body
end

M._classify_tip_popup = classify_tip_popup

local function page_contains_any_text(page, needles)
  if page == nil then return false end
  return text_contains_any(extract_page_text(page, 0), needles)
end

local function is_ui_page_open(l_ui, ui_mgr, name)
  if type(l_ui) == "table" then
    local ok_o, o = pcall(function() return l_ui:checkPageOpen(name) end)
    if ok_o then
      if o == true then return true end
      local ok_s, s = pcall(function() return l_ui:checkPageShown(name) end)
      if ok_s then return s == true end
      return false
    end
  end
  if ui_mgr then
    local ok_u, u = pcall(function() return ui_mgr.IsPageShowed(name) end)
    if ok_u and u == true then return true end
  end
  return false
end

local function get_ui_page_obj(l_ui, ui_mgr, name)
  if type(l_ui) == "table" and l_ui.getPage then
    local ok_p, page = pcall(function() return l_ui:getPage(name) end)
    if ok_p and page ~= nil then return page end
  end
  local c_ui = rawget(_G, "C_UIMgr")
  if c_ui ~= nil and c_ui.GetPage then
    local ok_p, page = pcall(function() return c_ui.GetPage(name) end)
    if ok_p and page ~= nil then return page end
  end
  if ui_mgr ~= nil and ui_mgr.GetPage then
    local ok_p, page = pcall(function() return ui_mgr.GetPage(name) end)
    if ok_p and page ~= nil then return page end
  end
  return nil
end

-- 仅探测当前是否存在断线重连类弹窗（不关闭任何界面），返回 (kind, page_name, summary)
local function find_disconnect_popup(l_ui, ui_mgr)
  local checked = {}
  local function inspect_name(name)
    if type(name) ~= "string" or name == "" or checked[name] then return nil end
    checked[name] = true
    if not is_ui_page_open(l_ui, ui_mgr, name) then return nil end
    local page = get_ui_page_obj(l_ui, ui_mgr, name)
    if page == nil then return nil end
    local parts = extract_page_parts(page)
    local action, full_body = classify_tip_popup(name, parts)
    if action == "disconnect_fatal" or action == "disconnect_retryable" then
      return action, name, truncate_utf8(full_body, 160)
    end
    return nil
  end

  for _, tp_name in ipairs({ "pageNetCommonTip", "pageCommonTip" }) do
    local act, nm, sum = inspect_name(tp_name)
    if act then return act, nm, sum end
  end

  if type(l_ui) == "table" and l_ui.currentPage then
    for _, layer in ipairs({ "tip", "top", "window", "stack", "normal" }) do
      local ok_c, cur_name = pcall(function() return l_ui:currentPage(layer) end)
      if ok_c and type(cur_name) == "string" and cur_name ~= "" and not checked[cur_name] then
        local lower = cur_name:lower()
        local is_tip_page = lower:find("commontip", 1, true) or lower:find("nettip", 1, true)
          or lower:find("errortip", 1, true) or lower:find("msgbox", 1, true)
        if is_tip_page then
          local act, nm, sum = inspect_name(cur_name)
          if act then return act, nm, sum end
        end
      end
    end
  end
  return nil
end

local function format_disconnect_signal(action, page_name, summary)
  local tag = (action == "disconnect_fatal") and "DISCONNECT_FATAL" or "DISCONNECT_RETRY"
  return string.format("%s|%s|%s(%s)", tag, tostring(page_name or ""), tostring(page_name or ""), tostring(summary or ""))
end

-- 只读读取小玉全局「断线自动重连」(kogyoku.reconnect) 共享状态，用于挂机期间暂停等待/恢复协同。
-- 返回 "off" 或 "<phase>|<active_01>|<in_scope_01>|<attempt>|<max_attempts>|<success_count>"
function M.global_reconnect_status()
  local st = package.loaded["__kogyoku_reconnect"]
  if type(st) ~= "table" or st.enabled ~= true then
    return "off"
  end
  return string.format("%s|%d|%d|%d|%d|%d",
    tostring(st.phase or "idle"),
    st.active == true and 1 or 0,
    st.in_scope == true and 1 or 0,
    tonumber(st.attempt) or 0,
    tonumber(st.max_attempts) or 4,
    tonumber(st.success_count) or 0)
end

function M.dismiss_popups(close_catch_tip)
  local closed = {}
  local closed_set = {}
  local l_ui = rawget(_G, "L_UI")
  local ui_mgr = nil
  pcall(function() ui_mgr = CS.Azur.Gameplay.UI.UIManager end)

  local function is_open(name)
    return is_ui_page_open(l_ui, ui_mgr, name)
  end

  local function close_page(name, note)
    if closed_set[name] then return end
    local did = false
    if type(l_ui) == "table" and l_ui.close then
      local ok = pcall(function() l_ui:close(name) end)
      if ok then did = true end
    end
    if not did and ui_mgr and ui_mgr.Close then
      local ok = pcall(function() ui_mgr.Close(name) end)
      if ok then did = true end
    end
    if did then
      closed_set[name] = true
      if note and note ~= "" then
        closed[#closed + 1] = name .. "(" .. note .. ")"
      else
        closed[#closed + 1] = name
      end
    end
  end

  -- 0. 优先检测是否正在显示断线重连弹窗：一旦发现，绝不关闭任何弹窗，立即上报宿主按配置处理
  local dc_act, dc_name, dc_sum = find_disconnect_popup(l_ui, ui_mgr)
  if dc_act then
    return format_disconnect_signal(dc_act, dc_name, dc_sum)
  end

  -- 1. 已知放生材料返还 / 领奖 / 获宠全屏弹窗直接关闭
  for _, p in ipairs(REWARD_POPUP_PAGES) do
    if is_open(p) then
      close_page(p)
    end
  end

  -- 2. 巡回运行中对通用提示框（pageNetCommonTip / pageCommonTip）按完整正文分类处理：
  --    - 断线重连类：已在第 0 步拦截上报；
  --    - 双按钮确认框 / 未知 pageNetCommonTip / 命中保留词：保留不关；
  --    - 其余无害单按钮轻提示：自动关闭并回传正文记日志。
  local inspected_tip = {}
  if close_catch_tip and type(l_ui) == "table" and l_ui.getPage then
    for _, tp_name in ipairs({ "pageNetCommonTip", "pageCommonTip" }) do
      if is_open(tp_name) then
        inspected_tip[tp_name] = true
        local page = get_ui_page_obj(l_ui, ui_mgr, tp_name)
        if page ~= nil then
          local parts = extract_page_parts(page)
          local action, full_body = classify_tip_popup(tp_name, parts)
          if action == "disconnect_fatal" or action == "disconnect_retryable" then
            return format_disconnect_signal(action, tp_name, truncate_utf8(full_body, 160))
          elseif action == "close" then
            close_page(tp_name, truncate_utf8(full_body, 160))
          end
        end
      end
    end
  end

  -- 3. 兜底检查当前各层顶层弹窗：
  --    - 任意层出现「材料返还」直接关闭；
  --    - 运行中若出现未列名的 *CommonTip* / *NetTip* 提示框，复用同一套安全分类规则。
  if type(l_ui) == "table" and l_ui.currentPage and l_ui.getPage then
    local layers = { "normal", "stack", "window", "top", "tip" }
    local checked = {}
    for _, layer in ipairs(layers) do
      local ok_c, cur_name = pcall(function() return l_ui:currentPage(layer) end)
      if ok_c and type(cur_name) == "string" and cur_name ~= ""
        and not checked[cur_name] and not closed_set[cur_name] and not inspected_tip[cur_name] then
        checked[cur_name] = true
        if cur_name ~= "pageMainCity" and cur_name ~= "pageBigMap" then
          local page = get_ui_page_obj(l_ui, ui_mgr, cur_name)
          if page ~= nil then
            local parts = extract_page_parts(page)
            local full_body = table.concat(parts, " | ")
            if text_contains_any(full_body, { "材料返还" }) then
              close_page(cur_name, "材料返还")
            elseif close_catch_tip then
              local lower = cur_name:lower()
              local is_tip_page = lower:find("commontip", 1, true) or lower:find("nettip", 1, true)
                or lower:find("errortip", 1, true) or lower:find("msgbox", 1, true)
              if is_tip_page then
                local action = classify_tip_popup(cur_name, parts)
                if action == "disconnect_fatal" or action == "disconnect_retryable" then
                  return format_disconnect_signal(action, cur_name, truncate_utf8(full_body, 160))
                elseif action == "close" then
                  close_page(cur_name, truncate_utf8(full_body, 160))
                end
              end
            end
          end
        end
      end
    end
  end

  if #closed == 0 then return "" end
  return table.concat(closed, ",")
end

-- 诊断：返回当前顶层遮挡主界面的页面名与简短正文，便于定位未知新弹窗
function M.top_blocking_ui()
  local l_ui = rawget(_G, "L_UI")
  if type(l_ui) ~= "table" or not l_ui.currentPage then return "" end
  local layers = { "tip", "top", "window", "stack", "normal" }
  local seen = {}
  local hits = {}
  for _, layer in ipairs(layers) do
    local ok_c, cur_name = pcall(function() return l_ui:currentPage(layer) end)
    if ok_c and type(cur_name) == "string" and cur_name ~= "" and not seen[cur_name] then
      seen[cur_name] = true
      if cur_name ~= "pageMainCity" and cur_name ~= "pageBigMap" and cur_name ~= "pageLoading" then
        local brief = ""
        if l_ui.getPage then
          local ok_p, page = pcall(function() return l_ui:getPage(cur_name) end)
          if ok_p and page then
            brief = extract_page_text(page, 64)
          end
        end
        if brief ~= "" then
          hits[#hits + 1] = string.format("%s:%s(%s)", layer, cur_name, brief)
        else
          hits[#hits + 1] = string.format("%s:%s", layer, cur_name)
        end
      end
    end
  end
  return table.concat(hits, "; ")
end

-- 按北京时间（UTC+8）每周一 04:00 重置计算当前周次键（格式 YYYY-MM-DD，表示该游戏周的周一日期）
function M.weekly_reset_key()
  local key = ""
  pcall(function()
    local utc = CS.System.DateTimeOffset.UtcNow
    local bj = utc:ToOffset(CS.System.TimeSpan.FromHours(8))
    local shifted = bj:AddHours(-4)
    local dow = enum_val(shifted.DayOfWeek) -- Sunday=0, Monday=1..Saturday=6
    local offset = (dow + 6) % 7
    local monday = shifted:AddDays(-offset)
    key = tostring(monday:ToString("yyyy-MM-dd"))
  end)
  if key ~= "" then return key end
  if type(os) == "table" and type(os.time) == "function" then
    local shifted_ts = safe_num(os.time(), 0) + 8 * 3600 - 4 * 3600
    local days = math.floor(shifted_ts / 86400)
    return "w" .. tostring(math.floor((days + 3) / 7))
  end
  return ""
end

-- 查询当前地图工作奇波固定点位的服务器刷新状态
-- world_id：调用方当前地图 id；ids_csv："4500012,4500029,..."
-- 返回 "id:1,id:0,..."：1=已刷新（active=true 且 complete=false），0=未刷新/冷却中，-1=无法确认
function M.work_live_points(world_id, ids_csv)
  local wid = current_world_id()
  local want_wid = math.floor(safe_num(world_id, 0))
  if wid <= 0 or (want_wid > 0 and want_wid ~= wid) or type(ids_csv) ~= "string" or ids_csv == "" then
    return ""
  end
  local out = {}
  pcall(function()
    local svc = CS.Lens.Gameplay.Modules.Azur.AzurWorld.service
    local map = svc and svc.map or nil
    if not map then return end
    for s in string.gmatch(ids_csv, "[^,]+") do
      local id = math.floor(safe_num(s, 0))
      if id > 0 then
        local state = -1
        pcall(function()
          local rec = nil
          pcall(function() rec = map:GetServerData(id) end)
          local act, comp = nil, nil
          if rec ~= nil then
            pcall(function() act = rec.active end)
            pcall(function() comp = rec.complete end)
          end
          if act == nil then pcall(function() act = map:IsObjectActive(id) end) end
          if comp == nil then pcall(function() comp = map:IsObjectComplete(id) end) end
          if act == true and comp == false then
            state = 1
          elseif act == false or comp == true then
            state = 0
          end
        end)
        out[#out + 1] = string.format("%d:%d", id, state)
      end
    end
  end)
  return table.concat(out, ",")
end

-- 读取本模组状态目录下的持久化文本文件（由宿主 ctx.write_state 写入）
function M.read_state_file(name)
  if type(name) ~= "string" or name == "" or name:find("[/\\:]") or name:find("..", 1, true) then
    return ""
  end
  local ok, text = pcall(function()
    local sep = "\\"
    local base = CS.System.Environment.GetFolderPath(CS.System.Environment.SpecialFolder.LocalApplicationData)
    local path = base .. sep .. "KogyokuBox" .. sep .. "plugins" .. sep .. "pets" .. sep .. "live" .. sep
      .. "runtime" .. sep .. "state" .. sep .. "kogyoku.capture" .. sep .. name
    if not CS.System.IO.File.Exists(path) then return "" end
    return CS.System.IO.File.ReadAllText(path)
  end)
  return (ok and type(text) == "string") and text or ""
end

-- 检测本机主角当前是否处于战斗中（用于切世界等级前判断是否需要跨图脱战）
function M.is_in_battle()
  local in_b = false
  local reason = ""
  pcall(function()
    local az = CS.Lens.Gameplay.Modules.Azur.AzurWorld
    local bm = az and az.BattleMgr or nil
    if bm and bm.IsInBattle ~= nil then
      local pm = az.playerMgr
      local pd = pm and pm.myPlayerUnitAdapter or nil
      if pd then
        local ok_mc, main = pcall(function() return pd:GetPlayerMainControl(false) end)
        if ok_mc and main then
          local ok_v, valid = pcall(function() return main:IsValid() end)
          if ok_v and valid == true then
            local ok_ib, ib = pcall(function() return bm:IsInBattle(main) end)
            if ok_ib and ib == true then
              in_b = true
              reason = "mainInBattle"
              return
            end
          end
        end
        local ok_e, ent = pcall(function() return pd:GetEntity() end)
        if ok_e and ent then
          local data = ent.data
          if data then
            local ok_st, st = pcall(function() return data:get_isInBattleSwtichState() end)
            if ok_st and st == true then
              in_b = true
              reason = "playerBattleState"
              return
            end
          end
        end
      end
    end
  end)
  if in_b then return "1|" .. reason end
  return "0|"
end

local TOUR_DIFF_STATE_KEY = "__kogyoku_capture_tour_diff"

-- 查询指定大世界地图当前世界等级与最高已解锁世界等级，返回 "cur|max"；不可用返回 ""
function M.world_diff_info(map_id)
  map_id = math.floor(safe_num(map_id, 0))
  if map_id <= 0 then map_id = current_world_id() end
  if map_id <= 0 then return "" end
  if type(L_WorldMapLvStore) ~= "table" or not L_WorldMapLvStore.getNowLevel then return "" end
  local ok_cur, cur = pcall(function() return L_WorldMapLvStore:getNowLevel(map_id) end)
  cur = math.floor(safe_num(ok_cur and cur or 0, 0))
  local ok_b, builder = pcall(function() return CS.Lens.Gameplay.UI.MapLvTabDataBuilder end)
  if not ok_b or not builder then return "" end
  local ok_t, tabs = pcall(function() return builder.FromWorldDifficultyCityTable(map_id, cur) end)
  if not ok_t or not tabs then return "" end
  local cnt = math.floor(safe_num(tabs.Count, 0))
  if cnt <= 0 then return "" end
  local max_lv = 0
  for i = 0, cnt - 1 do
    local item = tabs[i]
    if item and item.isUnlocked == true then
      local lv = math.floor(safe_num(item.difficultLv, 0))
      if lv > max_lv then max_lv = lv end
    end
  end
  if cur > max_lv then max_lv = cur end
  if cur <= 0 or max_lv <= 0 then return "" end
  return string.format("%d|%d", cur, max_lv)
end

-- 发起指定大世界地图的世界等级切换请求
function M.world_diff_req(map_id, target_lv)
  map_id = math.floor(safe_num(map_id, 0))
  target_lv = math.floor(safe_num(target_lv, 0))
  if map_id <= 0 or target_lv <= 0 then return "err:bad_args" end
  if type(L_WorldMapLvStore) ~= "table" or not L_WorldMapLvStore.req_worldMapLevel then
    return "err:no_store"
  end
  local st = { done = false, err = -1, map_id = map_id, target = target_lv }
  rawset(_G, TOUR_DIFF_STATE_KEY, st)
  local ok_req, req_err = pcall(function()
    L_WorldMapLvStore:req_worldMapLevel(map_id, target_lv, function(rspData, errorCode)
      local succ = (L_Const and L_Const.errorCode and L_Const.errorCode.ErrCodeSucc) or 0
      local is_ok = (errorCode == nil) or (errorCode == 0) or (errorCode == succ)
      st.done = true
      st.err = is_ok and 0 or math.floor(safe_num(errorCode, -1))
    end)
  end)
  if not ok_req then
    rawset(_G, TOUR_DIFF_STATE_KEY, nil)
    return "err:" .. tostring(req_err)
  end
  return "ok"
end

-- 轮询世界等级切换结果，同时关闭可能弹出的切换提示弹窗
function M.world_diff_poll(map_id, target_lv)
  map_id = math.floor(safe_num(map_id, 0))
  target_lv = math.floor(safe_num(target_lv, 0))
  if type(L_UI) == "table" and L_UI.close then
    for _, pname in ipairs({ "PageWorldLevelChange", "PageWorldMapLvDifficultyChange", "pageWorldLevelChange", "pageWorldMapLvDifficultyChange" }) do
      local ok_o, opened = pcall(function()
        return (L_UI.checkPageOpen and L_UI:checkPageOpen(pname)) or (L_UI.checkPageShown and L_UI:checkPageShown(pname))
      end)
      if ok_o and opened == true then
        pcall(function() L_UI:close(pname) end)
      end
    end
  end
  local cur = 0
  if type(L_WorldMapLvStore) == "table" and L_WorldMapLvStore.getNowLevel then
    local ok_c, v = pcall(function() return L_WorldMapLvStore:getNowLevel(map_id) end)
    cur = math.floor(safe_num(ok_c and v or 0, 0))
  end
  local st = rawget(_G, TOUR_DIFF_STATE_KEY)
  if st and st.done then
    if st.err ~= 0 then
      return string.format("error|%d|%d", math.floor(safe_num(st.err, -1)), cur)
    end
    if cur == target_lv then
      return string.format("done|%d", cur)
    end
    return string.format("syncing|%d", cur)
  end
  if cur == target_lv and target_lv > 0 then
    return string.format("done|%d", cur)
  end
  return string.format("pending|%d", cur)
end

function M.world_diff_clear()
  rawset(_G, TOUR_DIFF_STATE_KEY, nil)
  return "ok"
end

M._ver = 51
package.loaded["__kogyoku_capture"] = M
return "ok"
]]
