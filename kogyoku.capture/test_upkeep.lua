-- 用假仓库和假回包验证评分、放生与保护逻辑，不访问游戏。
assert(load(dofile("game_bridge.lua")))()
local bridge = package.loaded["__kogyoku_capture"]
local time, owner, request = 0, "42", nil
local pets = {}
local function add(guid, grade, locked, other_job, other_grade)
  local labor_info = {{laborId = 11, laborGrade = grade}}
  if other_job then labor_info[#labor_info + 1] = {laborId = other_job, laborGrade = other_grade} end
  pets[guid] = {guid = guid, petId = 500180, pet_name = "嘻哈蝠", is_lock = locked, laborInfoList = labor_info}
end
L_PlayerStore = {getPlayerId = function() return owner end}
L_PetStore = {
  getPetList = function() return pets end,
  getIsFlash = function() return false end,
  getIsColor = function() return false end,
  getIsSpecial = function() return false end,
  getCsPetData = function(_, guid)
    local comprehension = {Count = 6}
    for i = 0, 5 do comprehension[i] = {level = 1} end
    return {guid = guid, configId = 500180, comprehension = comprehension}
  end,
}
CS = {
  UnityEngine = {Time = setmetatable({}, {__index = function() return time end})},
  Lens = {Gameplay = {Modules = {Azur = {AzurWorld = {petMgr = {
    ReqRemovePet = function(_, guids, reply)
      assert(not request, "不能同时发送两次放生")
      request = {guid = guids[1], guids = guids, reply = reply}
    end,
  }}}}}},
  Azur = {Gameplay = {Table = {TDPetTable = {GetData = function() return {petrare = 1} end}}}},
}

add("1", 60)
bridge.upkeep_reset()
local tracked
for i = 1, debug.getinfo(bridge.upkeep_step, "u").nups do
  local name, value = debug.getupvalue(bridge.upkeep_step, i)
  if name == "tracked_catches" then tracked = value end
end
assert(tracked)
for _, guid in ipairs({"2", "3", "4", "5", "7"}) do
  tracked[guid] = {started = time, card_detail = "目标=嘻哈蝠"}
end
add("2", 80)
add("3", 79)
add("4", 79, true)
add("5", nil)
add("6", 60) -- 未出现在星结回包中的另一路入库
add("7", 75, false, 2, 95) -- 目标浇水未达标，但手工评分很高
bridge.upkeep_step(1, 11, 80, 0, 0, 0, 7, 1, 80)
time = 3
owner = "43"
bridge.upkeep_step(1, 11, 80, 0, 0, 0, 7, 1, 80)
assert(not request)
owner = "42"
assert(bridge.upkeep_step(1, 11, 80, 0, 0, 0, 7, 1, 80):match("^ok|0|1|3|"))
assert(request and request.guid == "3")
local log = bridge.upkeep_audit()
assert(log:find("入库ID=2", 1, true) and log:find("原因=locked", 1, true))
assert(log:find("其他工种=2 评分=95 保护线=80", 1, true))
assert(not log:find("入库ID=1", 1, true) and not log:find("入库ID=6", 1, true))
assert(tracked["7"].finished and request.guid == "3")
request.reply({code = 0})
assert(bridge.upkeep_audit() == "", "收到回包但仍在仓库，不能报成功")
pets["3"] = nil
assert(bridge.upkeep_audit():find("已确认离库", 1, true))
time = 16
assert(bridge.upkeep_step(1, 11, 80, 0, 0, 0, 7, 1, 80):match("^ok|1|1|3|"))
bridge.upkeep_audit()

local rank_keep_reason
for i = 1, debug.getinfo(bridge.upkeep_step, "u").nups do
  local name, keep = debug.getupvalue(bridge.upkeep_step, i)
  if name == "pet_keep_reason" then
    for j = 1, debug.getinfo(keep, "u").nups do
      local key, value = debug.getupvalue(keep, j)
      if key == "rank_keep_reason" then rank_keep_reason = value end
    end
  end
end
assert(rank_keep_reason)
local function rank_reason(levels, rules)
  local comprehension = {Count = #levels}
  for i, level in ipairs(levels) do comprehension[i - 1] = {level = level} end
  return rank_keep_reason({comprehension = comprehension}, rules)
end
local mixed = {7, 7, 8, 6, 6, 6}
assert(not rank_reason(mixed, {3, 0, 0, group = 7, minimum = 0}))
assert(rank_reason(mixed, {0, 0, 0, group = 3, minimum = 3}))
assert(not rank_reason({7, 7, 9, 6, 6, 6}, {0, 0, 0, group = 3, minimum = 3}))
assert(rank_reason({7, 7, 9, 6, 6, 6}, {0, 0, 1, group = 3, minimum = 3}))
assert(rank_reason({7, 7, 7, 6, 6, 6}, {3, 0, 0, group = 7, minimum = 0}))
assert(rank_reason({6, 6}, {0, 0, 0, group = 7, minimum = 0}) == "unread")

local results = require("results")
local saved = {}
local ctx = {write_state = function(name, text) saved[name] = text end}
local first = results.start(1797933600, "work", 11, 80)
results.event(first, "caught", "1", "嘻哈蝠", "1000004")
results.event(first, "releasing", "1", nil, nil, "79")
results.finish("stopped", "已手动停止")
local second = results.start(1797933600, "work", 11, 80)
results.event(first, "released", "1", nil, nil, nil, "已确认离库")
results.event("不存在的轮次", "caught", "1", "串轮", "1000004")
results.flush(ctx)
local previous = assert(saved["result-" .. first .. ".json"])
assert(previous:find('"state":"stopped"', 1, true) and previous:find('"state":"released"', 1, true))
assert(previous:find('"score":79', 1, true) and previous:find('"card":1000004', 1, true))
assert(saved["result-" .. second .. ".json"]:find('"rows":[]', 1, true))

-- 动态按仓库各工种评分+天赋保护线测试（采矿前 5、其余前 3、孵化/播种等效效率、收获/牧场纯评分、返料优先 Lv.3）
pets = {}
request = nil
time = 100
local function add_t(guid, grade, other_job, other_grade, talents)
  local labor_info = {{laborId = 11, laborGrade = grade}}
  if other_job then labor_info[#labor_info + 1] = {laborId = other_job, laborGrade = other_grade} end
  pets[guid] = {guid = guid, petId = 500180, pet_name = "嘻哈蝠", is_lock = false, laborInfoList = labor_info, talent_id = talents or {}}
end
-- 仓库：
-- 照料：3 只高分 + 促进孵化 Lv.3 (-1800s)：85/83/81
add_t("101", 60, 9, 85, {50010230})
add_t("102", 60, 9, 83, {50010230})
add_t("103", 60, 9, 81, {50010230})
-- 采矿：5 只带采矿先锋/直觉 Lv.3（66+先锋10% 等，效率 ~39.5%+）
add_t("201", 60, 7, 66, {20030130})
add_t("202", 60, 7, 66, {20030130})
add_t("203", 60, 7, 65, {20030130})
add_t("204", 60, 7, 65, {20030130})
add_t("205", 60, 7, 66, {20030230})
-- 燃火返料：仓库暂无 Lv.3（不足 1 只），新抓到的 Lv.3 返料应无条件保留补齐
bridge.upkeep_reset("dyn-run")
for i = 1, debug.getinfo(bridge.upkeep_step, "u").nups do
  local name, value = debug.getupvalue(bridge.upkeep_step, i)
  if name == "tracked_catches" then tracked = value end
end
local max_spec = "1:93,2:88,3:88,4:88,5:88,6:88,7:83,9:93,11:88"
local snap = bridge.work_protect_snapshot(max_spec, 67)
assert(snap:find('"schema":2', 1, true) and snap:find('"id":"care_hatch"', 1, true))
-- 新抓 3 只锻造(11)未达标 83 的奇波：
-- 301: 采矿 74 分白板（效率 ~30.5%，打不过第 5 只 66+双倍10% 的 39.5%）→ 应放生！
-- 302: 采矿 70 分 + 采矿先锋 Lv.3（效率 ~43.2% > 39.5%）→ 应保护保留！
-- 303: 燃火 50 分 + 熔炼天性 Lv.3（低分但 Lv.3 返料不足 1 只）→ 应特别保护保留！
tracked["301"] = {started = time, eid = "e1", card_detail = "目标=嘻哈蝠"}
tracked["302"] = {started = time, eid = "e2", card_detail = "目标=嘻哈蝠"}
tracked["303"] = {started = time, eid = "e3", card_detail = "目标=嘻哈蝠"}
add_t("301", 70, 7, 74, {})
add_t("302", 70, 7, 70, {20030130})
add_t("303", 70, 1, 50, {30030230})
bridge.upkeep_step(1, 11, 83, 0, 0, 0, 7, 1, 80, "auto", max_spec)
time = 104
bridge.upkeep_step(1, 11, 83, 0, 0, 0, 7, 1, 80, "auto", max_spec)
assert(tracked["302"].finished and tracked["303"].finished, "高总效率采矿与Lv.3返料应立即保护")
assert(request and request.guid == "301", "采矿74分白板总效率低于带天赋前5应放生")
local dlog = bridge.upkeep_audit()
assert(dlog:find("采矿·矿场(7)", 1, true) and dlog:find("燃火·熔炉返料(1)", 1, true))
assert(tonumber(bridge.upkeep_pending_count()) == 1, "放生尚未离库确认前 pending_count 应为 1")
request.reply({code = 0})
pets["301"] = nil
bridge.upkeep_audit()
assert(tonumber(bridge.upkeep_pending_count()) == 0, "全部确认离库后 pending_count 应归零")

-- 补图鉴 / 附近 / 全图使用全工种 + auto（小玉自动放生）与全部放生（release_mode=2, job_spec=""）验证
pets = {}
request = nil
time = 200
add_t("401", 60, 7, 66, {20030130})
bridge.upkeep_reset("dex-run")
for i = 1, debug.getinfo(bridge.upkeep_step, "u").nups do
  local name, value = debug.getupvalue(bridge.upkeep_step, i)
  if name == "tracked_catches" then tracked = value end
end
tracked["501"] = {started = time, eid = "ed1", card_detail = "目标=嘻哈蝠"}
add_t("501", 50, 7, 50, {})
bridge.upkeep_step(1, "1,2,3,4,5,6,7,9,11", "0", 0, 0, 0, 7, 1, 0, "auto", max_spec)
time = 204
bridge.upkeep_step(1, "1,2,3,4,5,6,7,9,11", "0", 0, 0, 0, 7, 1, 0, "auto", max_spec)
assert(request and request.guid == "501", "小玉自动放生应放生全赛道不达标普通奇波")
request.reply({code = 0})
pets["501"] = nil
bridge.upkeep_audit()
request = nil
tracked["502"] = {started = time, eid = "ed2", card_detail = "目标=嘻哈蝠"}
add_t("502", 60, 7, 83, {20030130})
bridge.upkeep_step(2, "", "0", 0, 0, 0, 7, 1, 0, "auto", max_spec)
time = 208
bridge.upkeep_step(2, "", "0", 0, 0, 0, 7, 1, 0, "auto", max_spec)
assert(request and request.guid == "502", "全部放生(release_mode=2, job_spec空)应按资质/稀有/锁定外全部放生")
request.reply({code = 0})
pets["502"] = nil
bridge.upkeep_audit()

-- dex_incomplete_pets 批量图鉴查询测试（C# 回退路径）
CS.Lens.Gameplay.Modules.Azur.AzurWorld.petMgr.m_PetStore = {
  GetPetCatalogInfo = function(_, pid)
    if pid == 500023 then return {Item1 = 2, Item2 = 5} end
    if pid == 500214 then return {Item1 = 5, Item2 = 5} end
    return {Item1 = 0, Item2 = 5}
  end,
}
assert(bridge.dex_incomplete_pets("500023,500214") == "ok:500023", "dex_incomplete_pets 应仅返回未满图鉴物种")
assert(bridge.dex_incomplete_pets("500214") == "ok:", "全部满图鉴时应返回 ok:")

-- dex_incomplete_pets 优先读取 L_CatalogStore 测试（实机主路径，m_PetStore 不可用时生效）
CS.Lens.Gameplay.Modules.Azur.AzurWorld.petMgr.m_PetStore = nil
L_CatalogStore = {
  getAllCatalog = function()
    return {
      petCatalog = {
        [500897] = { obtainCount = 2, reportRewardTimes = 2 },
        [500419] = { obtainCount = 12, reportRewardTimes = 5 },
      },
      petCatalogMap = { [500897] = 3, [500419] = 3 },
    }
  end,
}
assert(bridge.dex_incomplete_pets("500897,500419,500999") == "ok:500897,500999", "L_CatalogStore 应准确识别未满(2/5)与未解锁(0/5)物种")
assert(bridge.dex_incomplete_pets("500419") == "ok:", "L_CatalogStore 全部满图鉴时应返回 ok:")
L_CatalogStore = nil

-- 批量聚合放生测试：未满批阈值先攒队，满批或 flush_now / 超时后一次 ReqRemovePet 合并提交
pets = {}
request = nil
time = 300
bridge.upkeep_reset("batch-run")
for i = 1, debug.getinfo(bridge.upkeep_step, "u").nups do
  local name, value = debug.getupvalue(bridge.upkeep_step, i)
  if name == "tracked_catches" then tracked = value end
end
tracked["601"] = {started = time, eid = "eb1", card_detail = "目标=嘻哈蝠"}
tracked["602"] = {started = time, eid = "eb2", card_detail = "目标=嘻哈蝠"}
add("601", 60)
add("602", 60)
bridge.upkeep_step(1, 11, 80, 0, 0, 0, 7, 1, 80, "fixed", "", 3, false)
time = 303
bridge.upkeep_step(1, 11, 80, 0, 0, 0, 7, 1, 80, "fixed", "", 3, false)
assert(request == nil, "仅 2 只未达 batch_min=3 时不应提前发 ReqRemovePet")
assert(tonumber(bridge.upkeep_pending_count()) == 2, "队列中待批量提交的 2 只应计入 pending_count")
-- 再入第 3 只 -> 满 batch_min=3，一次性打包 3 个 guid 提交
tracked["603"] = {started = time, eid = "eb3", card_detail = "目标=嘻哈蝠"}
add("603", 60)
bridge.upkeep_step(1, 11, 80, 0, 0, 0, 7, 1, 80, "fixed", "", 3, false)
time = 306
bridge.upkeep_step(1, 11, 80, 0, 0, 0, 7, 1, 80, "fixed", "", 3, false)
assert(request ~= nil and #request.guids == 3, "攒满 3 只后应一次性发送包含 3 个 guid 的 ReqRemovePet")
assert(tonumber(bridge.upkeep_pending_count()) == 3, "在途批量放生 3 只应计入 pending_count")
request.reply({code = 0})
pets["601"], pets["602"], pets["603"] = nil, nil, nil
local batch_log = bridge.upkeep_audit()
assert(batch_log:find("批量提交 3 只", 1, true) and batch_log:find("入库ID=603", 1, true), "批量放生日志应包含批量摘要与明细")
assert(tonumber(bridge.upkeep_pending_count()) == 0, "全部离库后 pending_count 应归零")
assert(bridge.upkeep_step(1, 11, 80, 0, 0, 0, 7, 1, 80, "fixed", "", 3, false):match("^ok|3|"), "批量确认后 release_total 应为 3")
-- 不满批但 flush_now=true（轮末/停跑排空）应立刻冲刷提交
request = nil
tracked["604"] = {started = time, eid = "eb4", card_detail = "目标=嘻哈蝠"}
add("604", 60)
bridge.upkeep_step(1, 11, 80, 0, 0, 0, 7, 1, 80, "fixed", "", 6, false)
time = 309
bridge.upkeep_step(1, 11, 80, 0, 0, 0, 7, 1, 80, "fixed", "", 6, true)
assert(request ~= nil and #request.guids == 1 and request.guids[1] == "604", "flush_now=true 应立即冲刷队列")
request.reply({code = 0})
pets["604"] = nil
-- 不先调 upkeep_audit，直接走下一拍 upkeep_step 验证开头自动 upkeep_confirm 并衔接下一批
request = nil
tracked["605"] = {started = time, eid = "eb5", card_detail = "目标=嘻哈蝠"}
tracked["606"] = {started = time, eid = "eb6", card_detail = "目标=嘻哈蝠"}
add("605", 60)
add("606", 60)
bridge.upkeep_step(1, 11, 80, 0, 0, 0, 7, 1, 80, "fixed", "", 3, false)
time = 313
-- 605/606 评分完成进入 release_queue（未满 3 只暂不发包）
bridge.upkeep_step(1, 11, 80, 0, 0, 0, 7, 1, 80, "fixed", "", 3, false)
assert(request == nil and tonumber(bridge.upkeep_pending_count()) == 2, "605/606 应已进入待批量队列")
-- 模拟 606 在批量提交前已离库，flush_now 冲刷时应跳过 606（写跳过审计）并正常提交 605
pets["606"] = nil
bridge.upkeep_step(1, 11, 80, 0, 0, 0, 7, 1, 80, "fixed", "", 3, true)
assert(request ~= nil and #request.guids == 1 and request.guids[1] == "605", "仅剩在库 605 应正常提交")
request.reply({code = 0})
pets["605"] = nil
local auto_log = bridge.upkeep_audit()
assert(auto_log:find("批量提交前已不在仓库", 1, true) and auto_log:find("入库ID=606", 1, true), "606 提交前已离库应记录明确跳过日志")
assert(auto_log:find("入库ID=605", 1, true), "605 离库确认应记录在审计日志")
assert(tonumber(bridge.upkeep_pending_count()) == 0, "最终 pending_count 应归零")

print("kogyoku.capture upkeep self-test ok")
