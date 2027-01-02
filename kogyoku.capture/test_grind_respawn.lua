-- test_grind_respawn.lua
-- 验证点位刷新冷却持久化（grind_respawn）、服务端 nextRefreshTime 读取、
-- 冷却中的远端未同步点位跳过、单图精确倒计时以及双图重启免切图直接倒计时。

local dir = debug.getinfo(1, "S").source:match("@(.+)[/\\][^/\\]+$") or "."
package.path = dir .. "/?.lua;" .. package.path

local gr = require("grind_respawn")

-- 1. grind_respawn 序列化、反序列化、UID 隔离与来源优先级测试
do
    local store = gr.new()
    local now = 10000
    assert(gr.record(store, 1001, 100, 501, now + 605, "kill", now) == true)
    -- empty 不得覆盖尚未过期的 kill
    assert(gr.record(store, 1001, 100, 501, now + 180, "empty", now) == false)
    local due, src = gr.get_due(store, 1001, 100, 501, now)
    assert(due == now + 605 and src == "kill", "empty 不能截短 kill 冷却")

    -- srv（服务端精确 nextRefreshTime）允许覆盖 kill（哪怕稍早或稍晚）
    assert(gr.record(store, 1001, 100, 501, now + 590, "srv", now) == true)
    due, src = gr.get_due(store, 1001, 100, 501, now)
    assert(due == now + 590 and src == "srv", "srv 应覆盖 kill 冷却")

    -- 超出普通刷新上限（如次日 04:00 每日首领）不得混入普通冷却表
    assert(gr.record(store, 1001, 100, 502, now + 14400, "srv", now) == false)

    -- 另一个 UID 互不干扰
    assert(gr.get_due(store, 2002, 100, 501, now) == nil)
    assert(gr.record(store, 2002, 101, 601, now + 400, "kill", now) == true)

    -- 持久化落盘与重载
    local saved = {}
    assert(gr.flush(store, function(name, text) saved[name] = text; return true end, now, true) == true)
    assert(saved[gr.FILE_NAME] and saved[gr.FILE_NAME]:find("1001\t100\t501\t10590\tsrv", 1, true))

    local store2 = gr.new()
    local loaded = gr.load(store2, function(name) return saved[name] end, now + 100)
    assert(loaded == 2, "重载应恢复 2 条未过期冷却记录")
    local d1, s1 = gr.get_due(store2, 1001, 100, 501, now + 100)
    assert(d1 == now + 590 and s1 == "srv")
    -- 到期自动失效
    assert(gr.get_due(store2, 1001, 100, 501, now + 590) == nil)
    -- 活怪清除
    assert(gr.clear(store2, 2002, 101, 601) == true)
    assert(gr.get_due(store2, 2002, 101, 601, now + 100) == nil)
end

-- 2. kibo_actions 扫描联动测试：跳过冷却中 no_server_data、读取服务端 nextRefreshTime、活怪清除冷却、跨图冷却核对
do
    local now = 20000
    local store = gr.new()
    local uid = 9988
    gr.record(store, uid, 100, 1001, now + 300, "kill", now)
    gr.record(store, uid, 100, 1002, now + 240, "kill", now)
    gr.record(store, uid, 101, 2001, now + 180, "srv", now)

    local respawn_api = {
        now = function() return now end,
        get_due = function(map_id, pid) return gr.get_due(store, uid, map_id, pid, now) end,
        on_server_due = function(map_id, pid, due) gr.record(store, uid, map_id, pid, due, "srv", now) end,
        on_alive = function(map_id, pid) gr.clear(store, uid, map_id, pid) end,
    }

    local function make_list(items)
        return {
            get_Count = function() return #items end,
            get_Item = function(_, idx) return items[idx + 1] end,
        }
    end

    local server_records = {
        -- 1001: 远端未同步 (nil) 且在本地冷却表中 -> 必须跳过
        -- 1002: 服务端已同步且有活怪 -> 必须清除冷却并命中
        [1002] = {
            mapId = 100, active = true, complete = false, nextRefreshTime = now - 10,
            _syncData = setmetatable({
                get_VisibleEnemies = function() return make_list({0}) end,
                get_SpecialType = function() return 0 end,
                get_SpecialIndex = function() return -1 end,
            }, { __tostring = function() return "Azur.Gameplay.World.Service.Map.EnemyGroupSync" end }),
        },
        -- 1003: 服务端已同步但 vis=0（刚手打死），带精确 nextRefreshTime = now + 450 -> 记入冷却表并产出 cooled_due
        [1003] = {
            mapId = 100, active = true, complete = false, nextRefreshTime = now + 450,
            _syncData = setmetatable({
                get_VisibleEnemies = function() return make_list({}) end,
            }, { __tostring = function() return "Azur.Gameplay.World.Service.Map.EnemyGroupSync" end }),
        },
    }

    local wm_rows = {
        ["100:1001"] = { sp = 99010, exp = 101, pos = {x=10,y=0,z=10} },
        ["100:1002"] = { sp = 99010, exp = 101, pos = {x=20,y=0,z=20} },
        ["100:1003"] = { sp = 99010, exp = 101, pos = {x=30,y=0,z=30} },
        ["101:2001"] = { sp = 99010, exp = 101, pos = {x=40,y=0,z=40} },
        ["101:2002"] = { sp = 99013, exp = 202, pos = {x=50,y=0,z=50} }, -- 今日已打满 5 次的首领
    }

    local service = {
        m_ScenePrepared = true,
        m_Server = { GetDynamicObjectsIdByType = function() return make_list({}) end },
        GetObjectsIdByType = function(_, a, b)
            local map_id, typ
            if b ~= nil then map_id, typ = a, b else map_id, typ = 100, a end
            if typ ~= 50 then return make_list({}) end
            if map_id == 100 then return make_list({1001, 1002, 1003}) end
            if map_id == 101 then return make_list({2001, 2002}) end
            return make_list({})
        end,
        IsObjectActive = function() return true end,
        IsObjectComplete = function() return false end,
        GetServerData = function(_, id) return server_records[id] end,
        GetObjectCompleteState = function() return 0 end,
        IsObjectNeedCreate = function() return true end,
        GetBossRefreshCount = function(_, map_id, enemy_id)
            if map_id == 101 and enemy_id == 9002 then return 5 end
            return 0
        end,
    }

    local worldmap_table = {
        GetDataNullable = function(_, id, map_id)
            local r = wm_rows[tostring(map_id) .. ":" .. tostring(id)]
            if not r then return nil end
            return {
                get_spawnerId = function() return r.sp end,
                get_AreaId = function() return 1 end,
                get_expandId = function() return r.exp end,
                get_Position = function() return r.pos end,
            }
        end,
    }
    local group_table = {
        GetData = function(_, gid)
            if gid == 101 then return { GetEnemyList = function() return make_list({9001}) end } end
            if gid == 202 then return { GetEnemyList = function() return make_list({9002}) end } end
            return nil
        end,
    }
    local enemy_table = {
        GetData = function(_, eid)
            if eid == 9001 then
                return {
                    get_enemyType = function() return 3 end,
                    CanCatchPet = function() return true end,
                    get_petId = function() return 500043 end,
                    GetElement = function() return make_list({1}) end,
                    get_name = function() return "小浮蝶" end,
                }
            elseif eid == 9002 then
                return {
                    get_enemyType = function() return 1 end,
                    CanCatchPet = function() return true end,
                    get_petId = function() return 500185 end,
                    GetElement = function() return make_list({2}) end,
                    get_name = function() return "森彩灵蝶" end,
                }
            end
        end,
    }

    local g = {
        find = function(_, name)
            if name == "TDWorldmapTable" then return worldmap_table end
            if name == "TDWorldEnemyGroupTable" then return group_table end
            if name == "TDEnemyTable" then return enemy_table end
            return nil
        end,
        get = function(obj, field) return obj and obj[field] end,
        invoke = function(obj, method, _sig, ...)
            local fn = obj and obj[method]
            if not fn then error("missing method " .. tostring(method)) end
            return fn(obj, ...)
        end,
    }

    local world_obj = {
        get_service = function() return { map = service } end,
        get_WorldMapMgr = function() return { m_AllWorldMapUnits = { ContainsKey = function() return false end } } end,
    }

    local kibo_actions = require("kibo_actions")
    local scene = { g = g, world = world_obj, map_id = 100 }
    local opts = { pet_ids = { [500043] = true, [500185] = true }, kill_boss = true, respawn = respawn_api }

    assert(kibo_actions.begin_scan(scene) == true)
    local matches = kibo_actions.scan_step(scene, opts)
    assert(matches ~= nil)
    assert(matches[1001] == nil, "冷却中的远端 no_server_data 点位 1001 必须被跳过")
    assert(scene.kibo_scan_stats.drops.respawn_cd == 1, "drops.respawn_cd 应记为 1")
    assert(matches[1002] ~= nil, "服务端同步到活怪的点位 1002 必须命中")
    assert(gr.get_due(store, uid, 100, 1002, now) == nil, "活怪点位 1002 应自动清除本地冷却")
    local d3, s3 = gr.get_due(store, uid, 100, 1003, now)
    assert(d3 == now + 450 and s3 == "srv", "服务端 vis=0 的点位 1003 应自动记录 nextRefreshTime")
    assert(scene.kibo_cooled_due == now + 300, "本图最早冷却到期应取 1001(now+300) 与 1003(now+450) 的较小值")

    -- 跨图冷却检查：101 地图上 2001 在冷却中、2002 首领今日已打满 5 次 -> all_cooled = true, min_due = now + 180
    local other = kibo_actions.inspect_other_map_respawn(scene, 101, opts)
    assert(other and other.total == 1 and other.cooled == 1 and other.all_cooled == true and other.min_due == now + 180,
        "另一张图目标全部冷却（含已打满首领排除）时应返回 all_cooled=true")
end

-- 3. 状态机端到端测试：双图重启免切图直接进精确倒计时 & 单图精确剩余倒计时
do
    local noop = function() end
    local no = function() return false end
    local mock_actions = {
        boss_wait_timeout = 12,
        kill_range = 50,
        dismiss_pet_reward = no,
        swimming = no,
        ready = function() return true end,
        clear_catch_card = noop,
        begin_scan = function(sc) sc.kibo_scan = {} end,
        scan_step = function(sc, opts)
            sc.kibo_scan = nil
            sc.kibo_scan_generation = (sc.kibo_scan_generation or 0) + 1
            sc.kibo_targets = {}
            sc.kibo_cooled_due = sc.mock_cooled_due
            return sc.kibo_targets
        end,
        inspect_other_map_respawn = function(sc, target_map_id)
            return sc.mock_other_respawn
        end,
    }
    package.loaded.kibo_actions = mock_actions
    package.loaded.kibo_session = { begin = noop, finish = noop, waiting = noop }
    package.loaded.grind_move = { direct_move_range = 500 }
    package.loaded.grind_world = { player = function() return {x = 0, y = 0, z = 0} end }
    package.loaded.auto_kibo = nil
    local engine = require("auto_kibo")

    -- 3a. 双图：本图与另一张图全部在冷却中 -> 0 切图，直接取最早图(101, +180s)进入 03:00 倒计时，到期切往 101
    local sc = {
        map_id = 100, kibo_scan_generation = 0, now = 30000,
        mock_cooled_due = 30300,
        mock_other_respawn = { total = 6, cooled = 6, all_cooled = true, min_due = 30180 },
        transfers = {},
    }
    local ctx = { world_ready = function() return true end, log = noop, now = function() return sc.now end }
    local st = {}
    engine.start(st, {
        dual_map = true,
        pet_ids = { [500043] = true },
        transfer_world = function(to)
            sc.transfers[#sc.transfers + 1] = to
            sc.next_map = to
            return "ok"
        end,
    }, sc)
    engine.tick(st, ctx, sc, 1, true)
    engine.tick(st, ctx, sc, 1, true)
    assert(#sc.transfers == 0, "双图全冷却时不应来回切图白查")
    assert(st.grind_round.until_at == 30180 and st.grind_round.origin == 101,
        "应直接锁定最早刷新时间 30180 和最早刷新地图 101")
    assert(st.message:find("等待首批奇波刷新（03:00）", 1, true), "应显示精确倒计时而非 10:00: " .. tostring(st.message))

    -- 推进 30 秒，倒计时精确变为 02:30
    sc.now = 30030
    engine.tick(st, ctx, sc, 1, true)
    assert(st.message:find("02:30", 1, true), "倒计时应推进至 02:30: " .. tostring(st.message))

    -- 到期自动切往最早刷新的地图 101
    sc.now = 30180
    engine.tick(st, ctx, sc, 1, true)
    assert(#sc.transfers == 1 and sc.transfers[1] == 101, "冷却到期应切往最早刷新的地图 101")

    -- 3b. 单图模式：全图目标在冷却中（+245s）-> 显示精确剩余 04:05 而非正计时
    local sc2 = { map_id = 100, kibo_scan_generation = 0, now = 40000, mock_cooled_due = 40245 }
    local ctx2 = { world_ready = function() return true end, log = noop, now = function() return sc2.now end }
    local st2 = {}
    engine.start(st2, { dual_map = false, pet_ids = { [500043] = true } }, sc2)
    engine.tick(st2, ctx2, sc2, 1, true)
    engine.tick(st2, ctx2, sc2, 1, true)
    assert(st2.message:find("剩余 04:05", 1, true), "单图模式应显示精确剩余倒计时: " .. tostring(st2.message))
    sc2.now = 40045
    engine.tick(st2, ctx2, sc2, 1, true)
    assert(st2.message:find("剩余 03:20", 1, true), "单图倒计时应随时间精确递减: " .. tostring(st2.message))

    -- 3c. 双图清完一轮：先在 101 清完 -> 切 100 清完 -> 101 全部仍在冷却表内 -> 整轮只切 1 次图直接进倒计时（不传回 101 复查）
    mock_actions.scan_step = function(s_cur)
        s_cur.kibo_scan = nil
        s_cur.kibo_scan_generation = (s_cur.kibo_scan_generation or 0) + 1
        local out = {}
        for id, dist in pairs(s_cur.live[s_cur.map_id] or {}) do
            out[id] = { id = id, x = dist, y = 0, z = 0, kind = "kibo", has_kill = true }
        end
        s_cur.kibo_targets = out
        s_cur.kibo_cooled_due = s_cur.cooled_by_map and s_cur.cooled_by_map[s_cur.map_id]
        return out
    end
    mock_actions.inspect_group = function(s_cur, id)
        local x = s_cur.live[s_cur.map_id] and s_cur.live[s_cur.map_id][id]
        if not x then return "completed", {} end
        return "ready", { server_confirmed = true, catch_members = {}, unloaded_members = {}, kill_members = {
            { entity_id = id * 10, wmid = id, slot = 0, is_kibo = true, special_type = 0, x = x, y = 0, z = 0 },
        } }
    end
    mock_actions.combat_batch = function(_, _, list, fn) for _, m in ipairs(list) do fn(m, 1) end end
    mock_actions.burst_kill = function(s_cur, m)
        s_cur.live[s_cur.map_id][m.wmid] = nil
        return "killed"
    end
    mock_actions.death_confirmed = function() return true end

    local sc3 = {
        map_id = 101, kibo_scan_generation = 0, now = 50000,
        live = { [101] = { [11] = 2 }, [100] = { [21] = 2 } },
        cooled_by_map = { [101] = 50605, [100] = 50640 },
        mock_other_respawn = { total = 1, cooled = 1, all_cooled = true, min_due = 50605 },
        transfers = {},
    }
    mock_actions.inspect_other_map_respawn = function(s_cur, target_map_id)
        if target_map_id == 101 then
            return s_cur.mock_other_respawn
        end
        return { total = 1, cooled = 0, all_cooled = false, min_due = nil }
    end
    local ctx3 = { world_ready = function() return true end, log = noop, now = function() return sc3.now end }
    local st3 = {}
    engine.start(st3, {
        dual_map = true,
        pet_ids = { [500043] = true },
        transfer_world = function(to)
            sc3.transfers[#sc3.transfers + 1] = to
            sc3.next_map = to
            return "ok"
        end,
    }, sc3)
    for _ = 1, 25 do
        if sc3.next_map then sc3.map_id, sc3.next_map = sc3.next_map, nil end
        sc3.now = sc3.now + 2
        engine.tick(st3, ctx3, sc3, 1, true)
    end
    assert(st3.killed == 2, "两张图各 1 只奇波都应击杀，实际=" .. tostring(st3.killed))
    assert(#sc3.transfers == 1 and sc3.transfers[1] == 100,
        "清完 101 切 100 清完后，101 仍在冷却中应直接进倒计时，整轮仅切 1 次图，实际=" .. tostring(#sc3.transfers))
    assert(st3.grind_round.until_at == 50605 and st3.grind_round.origin == 101,
        "应以最早刷新地图 101 的 50605 进入倒计时")
end

print("ALL test_grind_respawn PASSED")
