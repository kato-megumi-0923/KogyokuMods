-- test_no_server_data.lua / 离线单测：验证一键刷怪冷启动时未同步（GetServerData == nil）静态固定点位的扫描、优先级排序、inspect_group 与超时硬冷却。

package.path = "D:/WindowsDev/KogyokuMods/kogyoku.capture/?.lua;" .. package.path

local function make_list(items)
    return {
        _items = items,
        get_Count = function(self) return #self._items end,
        get_Item = function(self, idx) return self._items[idx + 1] end,
    }
end

local function make_vec3(x, y, z)
    return {x = x, y = y, z = z}
end

local function make_lang(text)
    return {get_value = function() return text end}
end

local function make_sync(class_name, vis_slots, st, si)
    return setmetatable({
        get_VisibleEnemies = function() return make_list(vis_slots or {}) end,
        get_SpecialType = function() return st or 0 end,
        get_SpecialIndex = function() return si or -1 end,
    }, {
        __tostring = function() return class_name end,
    })
end

-- 构造反射代理 g（模拟 AzurLuaHost 的 g.find / g.get / g.invoke）
local function make_mock_env(cfg)
    local world_cls = {
        get_Instance = function()
            return {get_CurWorldId = function() return cfg.map_id or 100 end}
        end,
        get_service = function()
            return {map = cfg.service}
        end,
        get_WorldMapMgr = function()
            return cfg.world_map_mgr
        end,
        get_AOI = function()
            return cfg.aoi
        end,
        get_playerMgr = function()
            return {
                get_myPlayerData = function()
                    return {
                        get_mainControlPosition = function() return cfg.player_pos or make_vec3(0, 0, 0) end,
                        get_isMountMainControl = function() return false end,
                    }
                end,
            }
        end,
    }

    local classes = {
        ["Lens.Gameplay.Modules.Azur.AzurWorld"] = world_cls,
        ["Azur.Gameplay.Units.World.WorldUnit"] = {},
        ["Azur.Gameplay.Table.TDWorldmapTable"] = cfg.worldmap_table,
        ["Azur.Gameplay.Table.TDWorldEnemyGroupTable"] = cfg.group_table,
        ["Azur.Gameplay.Table.TDEnemyTable"] = cfg.enemy_table,
        ["System.Array"] = {},
    }

    local g = {}
    function g.find(ns, name)
        return classes[ns .. "." .. name]
    end
    function g.reflection_type(t) return t end
    function g.get(obj, field)
        if type(obj) ~= "table" then return nil end
        return obj[field]
    end
    function g.invoke(obj, method, _sig, ...)
        if type(obj) ~= "table" then return nil end
        local fn = obj[method]
        if type(fn) ~= "function" then
            error("missing method: " .. tostring(method))
        end
        return fn(obj, ...)
    end
    return g, world_cls
end

local actions = require("kibo_actions")
local grind_world = require("grind_world")

-- ============================================================
-- 1. 冷启动扫描测试：GetServerData == nil 的静态固定点位应被纳入，
--    随机组 / Boss / 已完成 / 无需创建 / record!=nil但无sync 应被正确过滤
-- ============================================================
do
    local rows = {
        -- 1001: 静态固定蝴蝶点位，未同步 GetServerData == nil -> 应命中 (no_server_data = true)
        [1001] = {
            get_spawnerId = function() return 99011 end,
            get_AreaId = function() return 1 end,
            get_expandId = function() return 2001 end,
            get_Position = function() return make_vec3(-300, 150, 50) end,
        },
        -- 1002: 随机组 (99012)，未同步 -> 必须过滤
        [1002] = {
            get_spawnerId = function() return 99012 end,
            get_AreaId = function() return 1 end,
            get_expandId = function() return 2001 end,
            get_Position = function() return make_vec3(-310, 150, 50) end,
        },
        -- 1003: Boss 点位 (99013)，未同步 -> 必须过滤
        [1003] = {
            get_spawnerId = function() return 99013 end,
            get_AreaId = function() return 1 end,
            get_expandId = function() return 2002 end,
            get_Position = function() return make_vec3(-320, 150, 50) end,
        },
        -- 1004: 静态点位但 GetObjectCompleteState == 2 (已完成) -> 必须过滤
        [1004] = {
            get_spawnerId = function() return 99011 end,
            get_AreaId = function() return 1 end,
            get_expandId = function() return 2001 end,
            get_Position = function() return make_vec3(-330, 150, 50) end,
        },
        -- 1005: 静态点位但 IsObjectNeedCreate == false -> 必须过滤
        [1005] = {
            get_spawnerId = function() return 99011 end,
            get_AreaId = function() return 1 end,
            get_expandId = function() return 2001 end,
            get_Position = function() return make_vec3(-340, 150, 50) end,
        },
        -- 1006: record != nil 但 _syncData == nil -> 绝不能误判为 no_server_data
        [1006] = {
            get_spawnerId = function() return 99011 end,
            get_AreaId = function() return 1 end,
            get_expandId = function() return 2001 end,
            get_Position = function() return make_vec3(-350, 150, 50) end,
        },
        -- 1007: 本地周边已同步点位（非蝴蝶：苗鸡），模拟玩家出生点周围活跃但不命中蝴蝶
        [1007] = {
            get_spawnerId = function() return 99011 end,
            get_AreaId = function() return 1 end,
            get_expandId = function() return 2003 end,
            get_Position = function() return make_vec3(10, 100, 10) end,
        },
        -- 1008: 静态点位但组内唯一成员是 enemyType==1 的 Boss（即使 spawnerId 不是 99013）-> 未同步时必须过滤
        [1008] = {
            get_spawnerId = function() return 99011 end,
            get_AreaId = function() return 1 end,
            get_expandId = function() return 2002 end,
            get_Position = function() return make_vec3(-360, 150, 50) end,
        },
        -- 1009: 静态未同步蝴蝶点位，但明确在 m_FilteredOutIds 中 -> 必须过滤
        [1009] = {
            get_spawnerId = function() return 99011 end,
            get_AreaId = function() return 1 end,
            get_expandId = function() return 2001 end,
            get_Position = function() return make_vec3(-370, 150, 50) end,
        },
    }

    local groups = {
        [2001] = {GetEnemyList = function() return make_list({3001}) end}, -- 小浮蝶
        [2002] = {GetEnemyList = function() return make_list({3002}) end}, -- Boss 森彩灵蝶
        [2003] = {GetEnemyList = function() return make_list({3003}) end}, -- 苗鸡
    }

    local enemies = {
        [3001] = {
            get_enemyType = function() return 3 end,
            CanCatchPet = function() return true end,
            get_petId = function() return 500043 end, -- 小浮蝶
            GetElement = function() return make_list({2, 8}) end,
            get_name = function() return make_lang("小浮蝶") end,
        },
        [3002] = {
            get_enemyType = function() return 1 end, -- Boss
            CanCatchPet = function() return true end,
            get_petId = function() return 500185 end, -- 森彩灵蝶
            GetElement = function() return make_list({2, 8}) end,
            get_name = function() return make_lang("森彩灵蝶") end,
        },
        [3003] = {
            get_enemyType = function() return 3 end,
            CanCatchPet = function() return true end,
            get_petId = function() return 500023 end, -- 苗鸡
            GetElement = function() return make_list({4}) end,
            get_name = function() return make_lang("苗鸡") end,
        },
    }

    local server_records = {
        [1006] = {mapId = 100, active = true, complete = false, _syncData = nil},
        [1007] = {mapId = 100, active = true, complete = false, _syncData = make_sync("Azur.Gameplay.World.Service.Map.EnemyGroupSync", {0})},
    }

    local service = {
        m_ScenePrepared = true,
        m_Server = {
            GetDynamicObjectsIdByType = function() return make_list({}) end,
        },
        GetObjectsIdByType = function(_, obj_type)
            if obj_type == 50 then
                return make_list({1001, 1002, 1003, 1004, 1005, 1006, 1007, 1008, 1009})
            end
            return make_list({})
        end,
        IsObjectActive = function() return true end,
        IsObjectComplete = function() return false end,
        GetServerData = function(_, id) return server_records[id] end,
        GetObjectCompleteState = function(_, id) return id == 1004 and 2 or 0 end,
        IsObjectNeedCreate = function(_, id) return id ~= 1005 end,
        GetDynamicData = function() return nil end,
    }

    -- 真实冷启动状态：出生点周边已有 82 个 unit/brief（Count > 0），
    -- 但远处未同步点位 1001 尚未被服务端下发，因此 IsWorldMapExist(1001) == false！
    local world_map_mgr = {
        m_AllWorldMapUnits = {
            get_Count = function() return 82 end,
            ContainsKey = function() return false end,
        },
        m_WorldMapId2BriefIdDict = {get_Count = function() return 82 end},
        m_FilteredOutIds = {Contains = function(_, id) return id == 1009 end},
        IsWorldMapExist = function(_, id) return id == 1007 end,
    }

    local g = make_mock_env({
        map_id = 100,
        service = service,
        world_map_mgr = world_map_mgr,
        worldmap_table = {GetDataNullable = function(_, id, _mid) return rows[id] end},
        group_table = {GetData = function(_, gid) return groups[gid] end},
        enemy_table = {GetData = function(_, eid) return enemies[eid] end},
    })

    local scene = grind_world.new(g)
    scene.map_id = 100
    assert(actions.begin_scan(scene) == true, "begin_scan should succeed")

    local options = {
        pet_ids = {[500043] = true, [500185] = true}, -- 只勾蝴蝶系列
        elements = {},
        any_elem = false,
        keep_flash = true,
        kill_boss = true,
    }

    local matches = nil
    for _ = 1, 10 do
        matches = actions.scan_step(scene, options)
        if matches then break end
    end
    assert(matches ~= nil, "scan_step should finish")
    assert(matches[1001] ~= nil and matches[1001].no_server_data == true and matches[1001].has_kill == true,
        "static unconfirmed butterfly point 1001 must match with no_server_data=true")
    assert(matches[1001].x == -300 and matches[1001].y == 150 and matches[1001].z == 50,
        "unconfirmed point should resolve static row coordinates")
    assert(matches[1002] == nil, "random group 99012 must not match when unconfirmed")
    assert(matches[1003] == nil, "boss spawner 99013 must not match when unconfirmed")
    assert(matches[1004] == nil, "complete_state==2 must not match")
    assert(matches[1005] == nil, "IsObjectNeedCreate==false must not match")
    assert(matches[1006] == nil, "record~=nil with _syncData==nil must not fall back to no_server_data")
    assert(matches[1007] == nil, "non-butterfly synced point must not match")
    assert(matches[1008] == nil, "unconfirmed point with Boss enemyType==1 must not match")
    assert(matches[1009] == nil, "unconfirmed point in m_FilteredOutIds must not match")
    assert(scene.kibo_scan_stats.active == 1, "active_count should count synced group 1007 only")
    assert(scene.kibo_scan_stats.unconfirmed == 3, "unconfirmed_count should count 1001, 1008, 1009")
    assert(scene.kibo_scan_stats.matched == 1, "matched_count should be 1")

    -- ============================================================
    -- 2. inspect_group 对 no_server_data 点位的状态判定
    -- ============================================================
    -- 2a. 未到场（无 record、无 unit、且 IsWorldMapExist==false）-> loading 且 server_confirmed ~= true
    local st1, info1 = actions.inspect_group(scene, 1001, options, {}, {})
    assert(st1 == "loading" and info1.load_stage == 3 and not info1.server_confirmed,
        "no_server_data without unit (even when IsWorldMapExist==false) should return loading stage 3")

    -- 2a2. 明确在 m_FilteredOutIds 中的未同步点位 -> excluded
    local st_filt = actions.inspect_group(scene, 1009, options, {}, {}, {id = 1009, no_server_data = true})
    assert(st_filt == "excluded", "no_server_data in m_FilteredOutIds must return excluded")

    -- 2b. IsObjectNeedCreate 变为 false -> excluded
    service.IsObjectNeedCreate = function(_, id) return id ~= 1001 end
    local st2 = actions.inspect_group(scene, 1001, options, {}, {})
    assert(st2 == "excluded", "no_server_data with IsObjectNeedCreate=false should return excluded")
    service.IsObjectNeedCreate = function() return true end

    -- 2c. 到场后 unit 创建且 unit.m_SyncData 报告 VisibleEnemies 为空 -> completed
    local empty_unit = {
        IsDispose = function() return false end,
        m_SyncData = make_sync("Azur.Gameplay.World.Service.Map.EnemyGroupSync", {}),
    }
    world_map_mgr.m_AllWorldMapUnits = {
        get_Count = function() return 1 end,
        ContainsKey = function(_, id) return id == 1001 end,
        get_Item = function(_, id) return id == 1001 and empty_unit or nil end,
    }
    local st3 = actions.inspect_group(scene, 1001, options, {}, {})
    assert(st3 == "completed", "no_server_data with empty unit.m_SyncData should return completed")
end

-- ============================================================
-- 3. auto_kibo：三级目标优先级（特殊 > 已同步 > 未同步）与未同步加载停滞硬冷却
-- ============================================================
do
    local logs = {}
    local moved_to = nil
    local inspect_mode = "loading_unconfirmed"

    local fake_actions = {
        kill_range = 50,
        ready = function() return true end,
        swimming = function() return false end,
        airborne = function() return false end,
        pet_box_full = function(sc)
            assert(sc and sc.g ~= nil, "pet_box_full must receive scene (not state)")
            return false
        end,
        best_catch_card = function(sc)
            assert(sc and sc.g ~= nil, "best_catch_card must receive scene (not state)")
            return {id = 1000091}
        end,
        clear_catch_card = function() end,
        begin_scan = function(scene)
            scene.kibo_scan_generation = (scene.kibo_scan_generation or 0) + 1
            return true
        end,
        scan_step = function() return nil end,
        refresh_bosses = function() end,
        dismiss_pet_reward = function() return false end,
        find_loaded_nearby_group = function() return nil end,
        preload_terrain = function() return nil end,
        move_to = function(_, target)
            moved_to = target.id
            return "moved"
        end,
        inspect_group = function(_, wmid)
            if inspect_mode == "loading_unconfirmed" then
                return "loading", {any_loading = true, load_stage = 3, server_confirmed = false}
            end
            return "completed"
        end,
        party_health = function() return {dead = 0, alive = 3, total = 3} end,
    }
    local fake_world = {
        map_id = function(s) return s.map_id end,
        player = function() return make_vec3(0, 0, 0), false end,
        frame_expired = function() return false end,
    }
    local fake_session = {
        begin = function() end,
        finish = function() end,
        start = function() end,
        stop = function() end,
        tick = function() end,
        waiting = function() end,
        prepare = function() end,
    }
    local fake_placement = {
        should_teleport = function() return false end,
        release_terrain = function() end,
    }

    local orig_loaded = {
        kibo_actions = package.loaded["kibo_actions"],
        grind_world = package.loaded["grind_world"],
        kibo_session = package.loaded["kibo_session"],
        grind_move = package.loaded["grind_move"],
        auto_kibo = package.loaded["auto_kibo"],
    }
    package.loaded["kibo_actions"] = fake_actions
    package.loaded["grind_world"] = fake_world
    package.loaded["kibo_session"] = fake_session
    package.loaded["grind_move"] = fake_placement
    package.loaded["auto_kibo"] = nil

    local auto_kibo = require("auto_kibo")

    local ctx = {
        world_ready = function() return true end,
        log = function(msg) logs[#logs + 1] = msg end,
    }
    local g = {
        get = function(o, k) return o[k] end,
    }
    local scene = {
        g = g,
        map_id = 100,
        kibo_scan_generation = 1,
        kibo_targets = {
            -- 2001: 很近但未同步
            [2001] = {id = 2001, x = 20, y = 0, z = 0, has_kill = true, no_server_data = true, wanted_slots = {[0] = true}},
            -- 2002: 较远但已同步
            [2002] = {id = 2002, x = 200, y = 0, z = 0, has_kill = true, wanted_slots = {[0] = true}},
        },
        kibo_scan_stats = {total = 549, active = 1, unconfirmed = 1, matched = 2, special = 0},
    }

    -- 3a. 同时存在已同步(2002)和更近的未同步(2001)时，必须优先选已同步 2002
    local state = {}
    auto_kibo.start(state, {pet_ids = {[500043] = true}, kill_boss = false}, scene)
    scene.kibo_scan_generation = (state.await_scan or 0) + 1
    auto_kibo.tick(state, ctx, scene, 0.05, true)
    assert(state.current and state.current.id == 2002,
        "confirmed target 2002 must take priority over closer unconfirmed target 2001")

    -- 3b. 当仅剩未同步点位 2001（模拟冷启动当前区块命中 0）时，立即选中 2001，不进入等待刷新
    scene.kibo_targets[2002] = nil
    state.current = nil
    auto_kibo.tick(state, ctx, scene, 0.05, true)
    assert(state.current and state.current.id == 2001,
        "unconfirmed static target 2001 must be selected when no confirmed targets exist")
    assert(not state.waiting_respawn, "must not stall in waiting_respawn when unconfirmed target exists")

    -- 3b2. 在 step_travel 期间若发现特殊奇波 2003，can_catch_now 必须传入 scene（而非 state）并正确抢抓切换
    scene.kibo_targets[2003] = {id = 2003, x = 50, y = 0, z = 0, has_catch = true, special_type = 1, wanted_slots = {[0] = true}}
    state.current.phase = "travel"
    auto_kibo.tick(state, ctx, scene, 0.05, true)
    assert(state.current and state.current.id == 2003,
        "step_travel should preempt to special kibo 2003 without swapping (scene, state)")
    scene.kibo_targets[2003] = nil
    state.current = nil
    auto_kibo.tick(state, ctx, scene, 0.05, true)
    assert(state.current and state.current.id == 2001, "should reselect 2001 after removing 2003")

    -- 3c. 未同步点位加载停滞且无 server_confirmed -> 写入长硬冷却（180s）并记录原因
    state.current.phase = "wait_load"
    state.current.load_started = state.clock
    for _ = 1, 60 do
        auto_kibo.tick(state, ctx, scene, 0.4, true)
        if state.hard_cooldowns and state.hard_cooldowns[2001] then break end
    end
    assert(state.hard_cooldowns and state.hard_cooldowns[2001] and (state.hard_cooldowns[2001] - state.clock) >= 150,
        "unconfirmed target stalling without server confirmation must enter long hard_cooldown (>=150s)")
    local saw_unconfirmed_skip = false
    for _, line in ipairs(logs) do
        if line:find("未确认奇波点位无刷怪，跳过", 1, true) then
            saw_unconfirmed_skip = true
            break
        end
    end
    assert(saw_unconfirmed_skip, "log should explain unconfirmed point skip")

    -- 3d. 连续 10 次加载停滞（模拟断线僵尸态）必须触发熔断自动停机，避免无限空转
    local state2 = {}
    local logs2 = {}
    local ctx2 = {
        world_ready = function() return true end,
        log = function(msg) logs2[#logs2 + 1] = msg end,
    }
    local scene2 = {
        g = g,
        map_id = 100,
        kibo_scan_generation = 1,
        kibo_targets = {},
        kibo_scan_stats = {total = 549, active = 0, unconfirmed = 12, matched = 12, special = 0},
    }
    for i = 1, 12 do
        scene2.kibo_targets[3000 + i] = {
            id = 3000 + i, x = 20 * i, y = 0, z = 0, has_kill = true, no_server_data = true, wanted_slots = {[0] = true},
        }
    end
    auto_kibo.start(state2, {pet_ids = {[500043] = true}, kill_boss = false}, scene2)
    scene2.kibo_scan_generation = (state2.await_scan or 0) + 1
    for _ = 1, 800 do
        if not state2.running then break end
        if state2.current and state2.current.phase == "travel" then
            state2.current.phase = "wait_load"
            state2.current.load_started = state2.clock
        end
        auto_kibo.tick(state2, ctx2, scene2, 0.4, true)
    end
    assert(not state2.running, "10 consecutive load stalls must stop auto_kibo automatically")
    assert(state2.consecutive_load_stalls == 10,
        "should stop right at 10 consecutive stalls, got: " .. tostring(state2.consecutive_load_stalls))
    local saw_circuit_break = false
    for _, line in ipairs(logs2) do
        if line:find("连续 10 次奇波加载停滞", 1, true) then
            saw_circuit_break = true
            break
        end
    end
    assert(saw_circuit_break, "log should record consecutive load stall circuit breaker")

    -- 恢复 package.loaded
    for k, v in pairs(orig_loaded) do package.loaded[k] = v end
end

-- ============================================================
-- 4. diagnose_nearby_skipped：异常实体 / 友方奇波不崩溃，且正确报告敌对奇波跳过原因
-- ============================================================
do
    local broken_entity = {
        IsValid = function() return true end,
        get_entity = function()
            return {
                data = {
                    get_campType = function() return 1 end,
                    get_entityId = function() return 9001 end,
                    get_aliveProperty = function() error("no aliveProperty") end,
                },
            }
        end,
    }
    local friendly_kibo = {
        IsValid = function() return true end,
        get_entity = function()
            return {
                data = {
                    get_campType = function() return 2 end, -- camp_player
                    get_entityId = function() return 9002 end,
                    get_aliveProperty = function() return {get_TotalHp = function() return 100 end} end,
                    GetPosition = function() return make_vec3(3, 0, 0) end,
                    get_configId = function() return 3003 end,
                },
            }
        end,
    }
    local hostile_filtered = {
        IsValid = function() return true end,
        get_entity = function()
            return {
                data = {
                    get_campType = function() return 1 end,
                    get_entityId = function() return 9003 end,
                    get_aliveProperty = function() return {get_TotalHp = function() return 500 end} end,
                    GetPosition = function() return make_vec3(8, 0, 0) end,
                    get_configId = function() return 3003 end,
                    get_SpecialTypeParam = function() return 0 end,
                },
            }
        end,
    }
    local wm_cls = {
        get_Instance = function()
            return {
                m_entityManager = {
                    m_monsterList = make_list({broken_entity, hostile_filtered}),
                    m_kiBoEntityList = make_list({friendly_kibo}),
                },
            }
        end,
    }
    local g = make_mock_env({
        map_id = 100,
        player_pos = make_vec3(0, 0, 0),
        service = {},
        enemy_table = {
            GetData = function(_, eid)
                if eid == 3003 then
                    return {
                        get_enemyType = function() return 3 end,
                        CanCatchPet = function() return true end,
                        get_petId = function() return 500023 end,
                        GetElement = function() return make_list({4}) end,
                        get_name = function() return make_lang("苗鸡") end,
                    }
                end
            end,
        },
    })
    local orig_find = g.find
    g.find = function(ns, name)
        if ns == "Lens.Gameplay.Modules.BigWorld" and name == "WorldManager" then return wm_cls end
        return orig_find(ns, name)
    end
    local scene = grind_world.new(g)
    scene.map_id = 100
    local diag = actions.diagnose_nearby_skipped(scene, {pet_ids = {[500043] = true}, elements = {}, keep_flash = true}, 50)
    assert(diag == "苗鸡(filter)", "expected 苗鸡(filter), got: " .. tostring(diag))
end

-- ============================================================
-- 5. 表缓存防投毒测试：首次流式加载返回空/未就绪时绝不写入负面缓存，下次扫描自动恢复
-- ============================================================
do
    local ready = false
    local rows = {
        [6101479] = {
            get_spawnerId = function() return 99010 end,
            get_AreaId = function() return 100029 end,
            get_expandId = function() return ready and 5516 or 0 end,
            get_Position = function() return ready and make_vec3(88, 102, 503) or make_vec3(0, 0, 0) end,
        },
    }
    local service = {
        m_ScenePrepared = true,
        m_Server = {GetDynamicObjectsIdByType = function() return make_list({}) end},
        GetObjectsIdByType = function(_, t) return make_list(t == 50 and {6101479} or {}) end,
        IsObjectActive = function() return true end,
        IsObjectComplete = function() return false end,
        GetServerData = function() return nil end,
        GetObjectCompleteState = function() return 0 end,
        IsObjectNeedCreate = function() return true end,
        GetDynamicData = function() return nil end,
    }
    local g = make_mock_env({
        map_id = 100,
        service = service,
        world_map_mgr = {
            m_AllWorldMapUnits = {get_Count = function() return 10 end, ContainsKey = function() return false end},
            m_WorldMapId2BriefIdDict = {get_Count = function() return 10 end},
            m_FilteredOutIds = {Contains = function() return false end},
            IsWorldMapExist = function() return false end,
        },
        worldmap_table = {GetDataNullable = function(_, id) return ready and rows[id] or nil end},
        group_table = {
            GetData = function(_, gid)
                if not ready or gid ~= 5516 then return {GetEnemyList = function() return make_list({}) end} end
                return {GetEnemyList = function() return make_list({310376, 310376}) end}
            end,
        },
        enemy_table = {
            GetData = function(_, eid)
                if eid ~= 310376 then return nil end
                return {
                    get_enemyType = function() return 3 end,
                    CanCatchPet = function() return ready and true or nil end,
                    get_petId = function() return ready and 500304 or 0 end,
                    GetElement = function() return make_list({2, 6}) end,
                    get_name = function() return make_lang("库库") end,
                }
            end,
        },
    })
    local scene = grind_world.new(g)
    scene.map_id = 100
    local opts = {pet_ids = {[500304] = true}, elements = {}, any_elem = false, keep_flash = true, kill_boss = false}

    -- 第 1 轮表数据未就绪：命中 0，但不能投毒缓存
    assert(actions.begin_scan(scene) == true)
    local m1 = actions.scan_step(scene, opts)
    assert(m1 ~= nil and m1[6101479] == nil, "first scan before tables ready should miss 6101479")

    -- 第 2 轮表数据就绪：立刻命中 6101479
    ready = true
    assert(actions.begin_scan(scene) == true)
    local m2 = actions.scan_step(scene, opts)
    assert(m2 ~= nil and m2[6101479] ~= nil and m2[6101479].has_kill == true,
        "second scan after tables ready must hit 6101479 without stale cache poisoning")
end

-- ============================================================
-- 6. 近身活怪兜底测试：record~=nil 但 _syncData==nil、m_monsterList 仅 mdata:get_worldMapId() 可读
--    且本地 unit 已加载时，find_loaded_nearby_group 与 inspect_group 必须直接命中就地击杀
-- ============================================================
do
    local live_pos = make_vec3(88, 102, 503)
    local kuku_data = {
        UUID = "u-kuku-1",
        get_campType = function() return 1 end,
        get_entityId = function() return 77001 end,
        get_configId = function() return 310376 end,
        get_worldMapId = function() return 6101479 end,
        get_BelongUnit = function() return nil end,
        get_SpecialTypeParam = function() return 0 end,
        GetPosition = function() return live_pos end,
        get_aliveProperty = function()
            return {
                get_TotalHp = function() return 1000 end,
                get_totalMaxHp = function() return 1000 end,
            }
        end,
    }
    local kuku_handle = setmetatable({
        IsValid = function() return true end,
        get_entity = function() return {data = kuku_data} end,
    }, {
        __tostring = function() return "Lens.Gameplay.Modules.BigWorld.EntityHandle" end,
    })
    local kuku_mem = {
        get_ObjIndex = function() return 0 end,
        IsAlive = function() return true end,
        IsDeadBySyncData = function() return false end,
        m_IsRemoving = false,
        get_monsterEntity = function() return kuku_handle end,
        get_SpecialTypeParam = function() return 0 end,
        GetPosition = function() return live_pos end,
    }
    local kuku_unit = {
        IsDispose = function() return false end,
        m_SyncData = nil,
        m_IsAOICreationBlockedByGroup = false,
        get_Group = function() return {m_EnemyUnitList = make_list({kuku_mem})} end,
    }
    local wm_cls = {
        get_Instance = function()
            return {
                m_entityManager = {
                    m_monsterList = make_list({kuku_handle}),
                    m_kiBoEntityList = make_list({}),
                },
            }
        end,
    }
    local service = {
        m_ScenePrepared = true,
        IsObjectActive = function() return true end,
        IsObjectComplete = function() return false end,
        GetServerData = function(_, id)
            if id == 6101479 then
                return {mapId = 100, active = true, complete = false, _syncData = nil}
            end
        end,
        IsObjectNeedCreate = function() return true end,
        GetDynamicData = function() return nil end,
    }
    local g = make_mock_env({
        map_id = 100,
        player_pos = make_vec3(85, 102, 500),
        service = service,
        world_map_mgr = {
            m_AllWorldMapUnits = {
                get_Count = function() return 1 end,
                ContainsKey = function(_, id) return id == 6101479 end,
                get_Item = function(_, id) return id == 6101479 and kuku_unit or nil end,
            },
            m_FilteredOutIds = {Contains = function() return false end},
            IsWorldMapExist = function() return true end,
        },
        worldmap_table = {
            GetDataNullable = function(_, id)
                if id == 6101479 then
                    return {
                        get_spawnerId = function() return 99010 end,
                        get_AreaId = function() return -1 end, -- 即使静态 area_id < 0，近身实体活怪也不应误拦
                        get_expandId = function() return 5516 end,
                        get_Position = function() return live_pos end,
                    }
                end
            end,
        },
        enemy_table = {
            GetData = function(_, eid)
                if eid == 310376 then
                    return {
                        get_enemyType = function() return 3 end,
                        CanCatchPet = function() return true end,
                        get_petId = function() return 500304 end,
                        GetElement = function() return make_list({2, 6}) end,
                        get_name = function() return make_lang("库库") end,
                    }
                end
            end,
        },
    })
    local orig_find = g.find
    g.find = function(ns, name)
        if ns == "Lens.Gameplay.Modules.BigWorld" and name == "WorldManager" then return wm_cls end
        return orig_find(ns, name)
    end
    local scene = grind_world.new(g)
    scene.map_id = 100
    scene.kibo_targets = {}
    local opts = {pet_ids = {[500304] = true}, elements = {}, any_elem = false, keep_flash = true, kill_boss = false}

    local entry, info = actions.find_loaded_nearby_group(scene, opts, false, nil, 50)
    assert(entry ~= nil and entry.id == 6101479, "find_loaded_nearby_group must catch live nearby Kuku 6101479")
    assert(info ~= nil and #info.kill_members == 1 and info.kill_members[1].name == "库库",
        "inspect_group must return ready with live Kuku kill_member even when record._syncData is nil")
end

print("ALL test_no_server_data PASS")
