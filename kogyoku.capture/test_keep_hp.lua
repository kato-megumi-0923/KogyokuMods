-- test_keep_hp.lua / 离线验证常驻锁 1 血（KeepOneHp）的副本自动暂停、残留清锁与个体过滤逻辑
local world_id = 100
local is_dungeon_scene = false
local catch_allowed_scene = true
local city_rows = {
  [100] = { id = 100, type = 1, playModule = "MainCity" },
  [101] = { id = 101, type = 1, playModule = "MainCity" },
  [300] = { id = 300, type = 2, playModule = "Dungeon" },
  [620] = { id = 620, type = 12, playModule = "MultiDungeon" },
  [1002] = { id = 1002, type = 1, playModule = "KiBoDuel" },
  [6800] = { id = 6800, type = 26, playModule = "" },
}

local monsters = {}
local by_eid = {}
local lock_seq = 0

local function make_monster(opts)
  local locks = {}
  local removed_count = 0
  local ap = {
    hpCount = opts.hp_count or 1,
    AddLockHpData = function(_, min_hp, denom, total)
      lock_seq = lock_seq + 1
      locks[lock_seq] = { min_hp = min_hp, denom = denom, total = total }
      return lock_seq
    end,
    RemoveLockHpData = function(_, lid)
      if locks[lid] then
        locks[lid] = nil
        removed_count = removed_count + 1
      end
    end,
  }
  local row = {
    id = opts.cfg_id,
    petId = opts.pet_id or 0,
    enemyType = opts.is_boss and 1 or 0,
    name = { value = opts.name or "测试怪" },
    GetBasePetId = function() return opts.pet_id or 0 end,
    CanCatchPet = function() return opts.can_catch ~= false end,
  }
  local data = {
    entityId = opts.eid,
    configId = opts.cfg_id,
    configName = opts.name or "测试怪",
    entityType = opts.is_boss and 3 or 2,
    campType = 1,
    SpecialTypeParam = opts.special or 0,
    config = row,
    aliveProperty = ap,
    GetPosition = function() return { x = opts.x or 5, y = 0, z = 0 } end,
    NotCanBePetcatchType = function() return opts.not_catch_type == true end,
  }
  local handle = {
    IsValid = function() return true end,
    entity = { data = data },
    _locks = locks,
    _removed = function() return removed_count end,
    _lock_count = function()
      local n = 0
      for _ in pairs(locks) do n = n + 1 end
      return n
    end,
  }
  by_eid[opts.eid] = handle
  monsters[#monsters + 1] = handle
  return handle
end

local hero_handle = {
  IsValid = function() return true end,
  entity = {
    data = {
      entityId = 1,
      GetPosition = function() return { x = 0, y = 0, z = 0 } end,
    },
  },
}

local function make_list(arr)
  local list = { Count = #arr }
  for i = 1, #arr do list[i - 1] = arr[i] end
  return list
end

CS = {
  UnityEngine = { Time = { realtimeSinceStartup = 100 } },
  Lens = {
    Gameplay = {
      Modules = {
        Azur = {
          AzurWorld = {
            proxyCenter = setmetatable({}, {
              __index = function(_, k)
                if k == "curWorldId" then return world_id end
              end,
            }),
            DungeonMgr = {
              CheckIsDungeonScene = function() return is_dungeon_scene end,
            },
          },
        },
        BigWorld = {
          EEntityType = { Monster = 1, KiBoMonster = 2, KiBoBoss = 3 },
          ECampType = { Monster = 1, Monster2 = 7 },
          EntityManager = {
            ControllingHeroEntity = hero_handle,
            GetAllMonsters = function() return make_list(monsters) end,
            GetEntity = function(eid) return by_eid[eid] end,
            IsEntityDead = function() return false end,
          },
          PetCatchManager = {
            IsCurrentScenePetCatchAllowed = function() return catch_allowed_scene end,
          },
        },
      },
    },
  },
  Azur = {
    Gameplay = {
      Table = {
        TDWorldCityTable = {
          GetData = function(id) return city_rows[id] end,
        },
      },
    },
  },
}

assert(load(dofile("game_bridge.lua")))()
local bridge = package.loaded["__kogyoku_capture"]
assert(bridge and bridge._ver >= 40, "bridge version should be >= 40")

local m_kibo = make_monster({ eid = 101, cfg_id = 3001, pet_id = 500214, name = "燃喵", can_catch = true })
local m_boss = make_monster({ eid = 102, cfg_id = 3002, pet_id = 500364, name = "阿玛尔蒂亚", can_catch = true, is_boss = true, hp_count = 3 })
local m_nocatch = make_monster({ eid = 103, cfg_id = 3003, pet_id = 500214, name = "剧情不可捉奇波", can_catch = false })
local m_nonpet = make_monster({ eid = 104, cfg_id = 3004, pet_id = 0, name = "大世界机关敌怪", can_catch = true })
local m_notype = make_monster({ eid = 105, cfg_id = 3005, pet_id = 500214, name = "禁星结类型奇波", can_catch = true, not_catch_type = true })

-- 1. 大世界：仅锁可星结的奇波（含首领），自动跳过不可捉/非奇波/禁星结类型怪
local cnt = bridge.keep_one_hp_pass(35, true, false, false)
assert(cnt == "2", "expected 2 catchable kibos locked in overworld, got " .. tostring(cnt))
assert(m_kibo._lock_count() == 1, "catchable kibo should be locked")
assert(m_boss._lock_count() == 1, "catchable boss should be locked")
assert(m_nocatch._lock_count() == 0, "canCatch=false enemy must not be locked")
assert(m_nonpet._lock_count() == 0, "petId=0 enemy must not be locked")
assert(m_notype._lock_count() == 0, "NotCanBePetcatchType enemy must not be locked")

-- 2. 进入副本（CheckIsDungeonScene = true）：跳过锁血且自动清理之前残留的锁
is_dungeon_scene = true
cnt = bridge.keep_one_hp_pass(35, true, false, false)
assert(cnt == "0", "dungeon scene must lock 0 monsters, got " .. tostring(cnt))
assert(m_kibo._lock_count() == 0 and m_boss._lock_count() == 0, "entering dungeon must clear existing hp locks")
assert(m_kibo._removed() == 1 and m_boss._removed() == 1, "RemoveLockHpData should be invoked on dungeon entry")

-- 3. 回到大世界：自动恢复锁血
is_dungeon_scene = false
cnt = bridge.keep_one_hp_pass(35, true, false, false)
assert(cnt == "2", "returning to overworld should resume locking, got " .. tostring(cnt))
assert(m_kibo._lock_count() == 1 and m_boss._lock_count() == 1)

-- 4. 禁星结场景（IsCurrentScenePetCatchAllowed = false，即使 CheckIsDungeonScene = false）：同样暂停并清锁
catch_allowed_scene = false
cnt = bridge.keep_one_hp_pass(35, true, false, false)
assert(cnt == "0", "catch-disallowed scene must lock 0 monsters")
assert(m_kibo._lock_count() == 0 and m_boss._lock_count() == 0, "catch-disallowed scene must clear hp locks")

-- 5. TDWorldCityTable 兜底拦截（playModule=Dungeon / MultiDungeon / KiBoDuel / type=26 深渊）：
catch_allowed_scene = true
for _, blocked_wid in ipairs({ 300, 620, 1002, 6800 }) do
  world_id = 100
  assert(bridge.keep_one_hp_pass(35, true, false, false) == "2")
  world_id = blocked_wid
  cnt = bridge.keep_one_hp_pass(35, true, false, false)
  assert(cnt == "0", "blocked world " .. blocked_wid .. " must lock 0 monsters")
  assert(m_kibo._lock_count() == 0 and m_boss._lock_count() == 0,
    "blocked world " .. blocked_wid .. " must clear hp locks")
end

-- 6. 回到地图 101（弗利斯城邦）恢复正常
world_id = 101
cnt = bridge.keep_one_hp_pass(35, true, false, false)
assert(cnt == "2", "map 101 overworld should lock 2 monsters, got " .. tostring(cnt))

print("test_keep_hp OK")
