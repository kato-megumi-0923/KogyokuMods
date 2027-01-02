-- 使用真实刷怪状态机，模拟地图快照、击杀确认和宿主时钟，不操作游戏。
local rounds = require("grind_round")
local actions = {boss_wait_timeout = 12, kill_range = 50}
local function noop() end
local function no() return false end
actions.dismiss_pet_reward, actions.swimming = no, no
actions.ready, actions.clear_catch_card = function() return true end, noop
actions.begin_scan = function(sc) sc.kibo_scan = {} end
actions.scan_step = function(sc)
    sc.kibo_scan = nil
    sc.kibo_scan_generation = sc.kibo_scan_generation + 1
    local list = {}
    for id, distance in pairs(sc.live[sc.map_id]) do
        list[id] = {id = id, x = math.abs(distance), y = 0, z = 0, kind = "kibo",
            has_kill = true, no_server_data = distance < 0}
    end
    sc.kibo_targets = list
    return list
end
actions.inspect_group = function(sc, id)
    local x = sc.live[sc.map_id][id]
    if not x or x < 0 then return "completed", {} end
    return "ready", {server_confirmed = true, catch_members = {}, unloaded_members = {}, kill_members = {
        {entity_id = id * 10, wmid = id, slot = 0, is_kibo = true, special_type = 0, x = x, y = 0, z = 0},
    }}
end
actions.combat_batch = function(_, _, list, fn) for _, m in ipairs(list) do fn(m, 1) end end
actions.burst_kill = function(sc, m)
    sc.live[sc.map_id][m.wmid] = nil
    sc.kills[#sc.kills + 1] = m.wmid
    return "killed"
end
actions.death_confirmed = function() return true end
package.loaded.kibo_actions = actions
package.loaded.kibo_session = {begin = noop, finish = noop, waiting = noop}
package.loaded.grind_move = {direct_move_range = 500}
package.loaded.grind_world = {player = function() return {x = 0, y = 0, z = 0} end}
local engine = require("auto_kibo")

local function start(once)
    local sc = {map_id = 100, kibo_scan_generation = 0, live = {[100] = {}, [101] = {}},
        kills = {}, transfers = {}, now = 1000}
    local ctx = {world_ready = function() return true end, log = noop, now = function() return sc.now end}
    local s = {}
    engine.start(s, {dual_map = true, once = once, pet_ids = {[500064] = true}, transfer_world = function(to)
        sc.transfers[#sc.transfers + 1] = to
        if sc.fail then return "failed" end
        sc.next_map = to
        return "ok"
    end}, sc)
    local function tick(n)
        for _ = 1, n or 1 do
            if sc.next_map then sc.map_id, sc.next_map = sc.next_map, nil end
            engine.tick(s, ctx, sc, 1, true)
        end
    end
    return s, sc, tick, s.grind_round
end

-- 首杀与第二图收获相隔 4 分钟。确认后只补剩余时间，首轮点位不受距离反转影响。
do
    local s, sc, tick, r = start()
    sc.live[100] = {[11] = 1, [12] = 4}
    sc.live[101] = {[11] = 3}
    tick(2)
    assert(r.first == 1000 and s.killed == 1 and sc.kills[1] == 11, "首杀应记录宿主时间")
    sc.now = 1015
    tick()
    assert(r.first == 1000 and sc.kills[2] == 12, "第二次击杀不能延后首批时间")
    sc.now = 1240
    tick(9)
    assert(s.killed == 3 and r.empty == 0 and r.count == 3, "换图有收获应重新计算空图，同编号跨图独立")
    assert(r.maps[101].points[11].due == 1840 and r.maps[100].points[11].due == 1600)
    sc.now = 1420
    tick(30)
    -- 地图 101 清完确认空 -> 切 100 确认也空 -> 双图均已确认，无需再切回 101！
    assert(#sc.transfers == 2 and r.empty == 1 and r.until_at == 1600, "双图确认空无需多传回当前世界")
    assert(s.message:find("03:00", 1, true), s.message)
    sc.live[100] = {[11] = -3, [45] = -5}
    sc.now = 1599
    tick(3)
    assert(#sc.transfers == 2 and s.killed == 3 and not s.current, "未同步静态目标不能打断等待")
    sc.live[100] = {[11] = 8, [12] = 1, [13] = 3}
    sc.now = 1600
    tick(3)
    assert(r.number == 2 and sc.map_id == 100 and sc.kills[4] == 11, "到期应回到首次击杀地图，按首轮先后选点")
    tick(2)
    assert(sc.kills[5] == 12 and sc.kills[6] == 13 and r.count == 4, "已确认的旧点优先，新点应补入路线")
    assert(r.first == 1600 and r.maps[100].points[11].due == 2200, "新一轮首杀必须独立计时")
end

-- 首轮无击杀，空点被处理和每 12 组回绕都不构成实际收获。
do
    local s, sc, tick, r = start()
    sc.live[100][90], sc.live[101][91] = -4, -6
    s.groups_done = 11
    s.hard_cooldowns[55], s.cooldowns[56] = 180, 90
    tick(40)
    assert(r.empty == 1 and #sc.transfers == 1 and not r.first and r.until_at == 1600)
    assert(sc.map_id == 101 and r.maps[100].hard[55] == 180 and r.maps[100].soft[56] == 90 and not s.hard_cooldowns[55])
    sc.now = 1600
    tick(40)
    assert(#sc.transfers == 2 and r.number == 2 and r.until_at == 2200, "兜底到期只需再跨图确认一次另一张图")
end

-- 本图有确认的活怪时可提前恢复；抓捕重置连续空图，不写入击杀点或延长首杀时间。
do
    local s, sc, tick, r = start()
    tick(30)
    sc.now, sc.live[sc.map_id][22] = 1010, 3
    tick(2)
    assert(s.killed == 1 and r.number == 2 and r.first == 1010 and not r.until_at and r.empty == 0)
    r.empty, r.now = 1, 1200
    rounds.credit(s, 56, false)
    rounds.kill(s, 22)
    assert(r.empty == 0 and r.first == 1010 and r.count == 1 and r.maps[sc.map_id].points[22].due == 1610)
end

do
    local s, sc, tick, r = start(true)
    tick(10)
    assert(not s.round_complete, "本图确认空后仍需去另一张图确认，不能在首图提前结束每日任务")
    tick(25)
    assert(s.round_complete and #sc.transfers == 1 and not r.until_at, "双图各确认空一次后即结束，不再多切回首图")
end

do
    local s, sc, tick, r = start()
    sc.fail = true
    tick(20)
    assert(#sc.transfers == 1 and r.empty == 0 and not r.until_at, "传送失败不得记作空图，也不能每帧重试")
    sc.fail = false
    tick(45)
    assert(#sc.transfers == 2 and r.until_at, "传送恢复后确认另一张图为空即进入等待")
    s.options.dual_map = false
    tick(30)
    assert(not s.grind_round.until_at and #sc.transfers == 2, "关闭双图应恢复单图策略")
end

do
    local s, sc, tick, r = start()
    sc.live[100][11], sc.live[101][12] = 2, 3
    tick(3)
    sc.now = 1700
    tick(16)
    assert(r.number == 2 and not r.until_at and sc.transfers[2] == 100, "首杀已满十分钟，双图清完后应直接回起点")
end

do
    local s, sc, tick, r = start()
    tick(1)
    s.late_deaths = {[101] = {member = {}, wmid = 33, deadline = 3}}
    tick()
    assert(s.killed == 1 and r.first == 1000 and r.maps[100].points[33], "延迟确认也应保留点位编号")
end

-- 扫描结果仍带旧目标时，不能让首站重复抢占本轮其余点。静态点到预计时间后才可复查。
do
    local s, sc, tick, r = start()
    tick()
    rounds.kill(s, 9)
    rounds.finished(s, {id = 9})
    assert(not rounds.available(s, 9))
    r.number, r.checked, r.now = 2, {}, 1599
    assert(not rounds.allow_static(s, 9))
    r.now = 1600
    assert(rounds.allow_static(s, 9) and rounds.available(s, 9))
    s.hybrid_fallback = true
    rounds.kill(s, 10)
    assert(not r.maps[100].points[10], "元素兜底不应污染主系列路线")
end

-- 传送到第二张地图后，首次扫描没有记录，复扫时目标才同步。
do
    local s, sc, tick, r = start()
    tick(11)
    assert(sc.map_id == 101 and r.empty == 1 and r.check_at)
    sc.live[101][123] = 5
    tick(6)
    assert(sc.kills[1] == 123 and r.empty == 0 and #sc.transfers == 1, "复扫有收获应取消空图确认")
end

-- 双图倒计时期间弹出游戏界面/暂停恢复，或撞上分帧重扫，都必须保持倒计时文案，不得被覆写成单图「已等 X秒」。
do
    local s, sc, tick, r = start()
    sc.live[100][11] = 2
    tick(2)
    assert(r.first == 1000 and s.killed == 1)
    sc.now = 1100
    tick(35)
    assert(r.until_at == 1600 and s.waiting_respawn, "应进入双图刷新倒计时")
    assert(s.message:find("双图暂无目标", 1, true) and s.message:find("08:20", 1, true), s.message)

    -- 模拟弹窗/打开界面触发 paused_by_ui，同时时间过去 60 秒且恢复瞬间正处于分帧扫描中。
    local orig_scan_step = actions.scan_step
    local ctx = {world_ready = function() return true end, log = noop, now = function() return sc.now end}
    engine.tick(s, ctx, sc, 1, false, "等待世界界面")
    assert(s.paused_by_ui == true)

    sc.now = 1160
    sc.kibo_scan = {}
    actions.scan_step = function() return nil end
    engine.tick(s, ctx, sc, 1, true)
    assert(s.message:find("双图暂无目标", 1, true) and s.message:find("07:20", 1, true),
        "界面恢复且扫描未完时必须保持双图倒计时，实际=" .. tostring(s.message))
    assert(not s.message:find("已等", 1, true), "不得被覆写为单图正计时: " .. tostring(s.message))

    -- 分帧扫描持续期间倒计时仍应随时间推进。
    sc.now = 1165
    engine.tick(s, ctx, sc, 1, true)
    assert(s.message:find("07:15", 1, true), "分帧扫描期间倒计时应继续刷新，实际=" .. tostring(s.message))
    actions.scan_step = orig_scan_step
    sc.kibo_scan = nil
end

print("双图刷怪轮次测试通过")
