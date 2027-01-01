-- test.lua / 离线自检脚本（用于验证数据表、规划器与选卡/筛选逻辑）
local planner = require("planner")

local route_boss = planner.build_route(100, "boss", 0, 100, 0, {})
assert(#route_boss > 0, "boss route for map 100 should not be empty")

local route_work = planner.build_route(100, "work", 0, 100, 0, { work_job = 1 })
assert(#route_work > 0, "work route for job 1 on map 100 should not be empty")

-- 世界等级加分与工具箱「图鉴 · 家园配置」保持一致
local min_b, max_b = planner.labor_world_bonus(24)
assert(min_b == 0 and max_b == 0, "lv24 should have no world bonus")
min_b, max_b = planner.labor_world_bonus(25)
assert(min_b == 2 and max_b == 3, "lv25 should grant +2/+3")
min_b, max_b = planner.labor_world_bonus(50)
assert(min_b == 9 and max_b == 11, "lv50 should grant +9/+11")
min_b, max_b = planner.labor_world_bonus(66)
assert(min_b == 15 and max_b == 18, "lv66 should grant +15/+18")
local lo, hi = planner.work_score_range(90, 95, 66)
assert(lo == 100 and hi == 100, "adjusted labor score range should cap at 100")
assert(planner.work_recommended_score(11, 66) == 88, "job 11 max score at lv66 should be 88")
assert(planner.work_recommended_score(6, 67) > 0, "job 6 should have a world score ceiling")
assert(planner.work_recommended_score(0, 67) == 0, "unknown work job should have no score ceiling")

-- 锻造(11) 80 分线：星识 Lv.66 上限 +18 后，只有基础上限 70 的竖耳蝠/嘻哈蝠/笑面蝠可达标
local all_job11 = planner.work_pet_set(11)
local eligible = planner.work_pet_set(11, 66, 80)
local eligible_count = 0
for _ in pairs(eligible) do eligible_count = eligible_count + 1 end
assert(all_job11[500304] ~= nil, "unfiltered job 11 should include 库库")
assert(eligible[500179] ~= nil and eligible[500180] ~= nil and eligible[500181] ~= nil,
  "lv66 score 80 should keep the three bats")
assert(eligible[500304] == nil and eligible[500213] == nil,
  "species whose adjusted upper limit is below 80 must be skipped")
assert(eligible_count == 3, "only 3 job-11 species can reach 80 at lv66, got " .. eligible_count)
local eligible78 = planner.work_pet_set(11, 66, 78)
assert(eligible78[500304] ~= nil and eligible78[500305] ~= nil and eligible78[500306] ~= nil,
  "lv66 score 78 should also keep base 60 species")
local low_eligible = planner.work_pet_set(11, 24, 80)
assert(next(low_eligible) == nil, "no job-11 species can reach 80 without world bonus")
local unknown_lv = planner.work_pet_set(11, 0, 80)
assert(unknown_lv[500213] ~= nil, "unknown player level should fall back to unfiltered set")
local route_work_80 = planner.build_route(101, "work", 0, 100, 0,
  { work_job = 11, work_min_score = 80, work_player_lv = 66 })
assert(#route_work_80 > 0, "job 11 score 80 route on map 101 should contain bat points")
for _, stop in ipairs(route_work_80) do
  assert(stop.pet == 500179 or stop.pet == 500180 or stop.pet == 500181,
    "filtered route must only contain eligible species, got " .. tostring(stop.pet))
end

-- 双图预检应能识别仅在另一张地图存在的达标职业点位。
local watering_opts = { work_job = 6, work_min_score = 83, work_player_lv = 67 }
assert(#planner.build_route(100, "work", 0, 0, 0, watering_opts) == 0,
  "map 100 should have no watering points meeting 83 at lv67")
assert(#planner.build_route(101, "work", 0, 0, 0, watering_opts) > 0,
  "map 101 should have watering points meeting 83 at lv67")

-- 多选工种：解析去重排序、推荐上限区段、多工种合集与路线合并
local parsed_jobs, parsed_set = planner.parse_work_jobs("11,6,6,99,1")
assert(#parsed_jobs == 3 and parsed_jobs[1] == 1 and parsed_jobs[2] == 6 and parsed_jobs[3] == 11,
  "parse_work_jobs should deduplicate and sort by WORK_JOBS order")
assert(parsed_set[1] and parsed_set[6] and parsed_set[11] and not parsed_set[99],
  "parse_work_jobs should ignore invalid job ids")
assert(planner.format_work_jobs("11,6,1") == "1,6,11", "format_work_jobs should normalize csv")
local max_v, min_v = planner.work_recommended_score("1,7", 67)
assert(max_v == 93 and min_v == 83, "multi-job recommendation should return max=93 and min=83 at lv67")
local multi_set = planner.work_pet_set("6,11", 67, 80)
assert(multi_set[500179] ~= nil, "multi-job set should contain job 11 bats")
local only_job6 = planner.work_pet_set(6, 67, 80)
for pid in pairs(only_job6) do
  assert(multi_set[pid] ~= nil, "multi-job set must be a superset of each selected job")
end
local route_multi = planner.build_route(101, "work", 0, 0, 0,
  { work_jobs = { 6, 11 }, work_min_score = 80, work_player_lv = 67 })
assert(#route_multi > 0, "multi-job route on map 101 should contain job 11 stops")

-- 方案 A 自动高档筛选与按工种单独设阈值
assert(planner.work_auto_min_score(1, 67) == 88, "job 1 auto threshold at lv67 should be 88")
assert(planner.work_auto_min_score(3, 67) == 78, "job 3 auto threshold at lv67 should be 78")
assert(planner.work_auto_min_score(5, 67) == 83, "job 5 auto threshold at lv67 should be 83")
assert(planner.work_auto_min_score(6, 67) == 88, "job 6 auto threshold at lv67 should be 88")
assert(planner.work_auto_min_score(7, 67) == 83, "job 7 auto threshold at lv67 should be 83")
assert(planner.work_auto_min_score(9, 67) == 93, "job 9 auto threshold at lv67 should be 93")
local auto_th = planner.resolve_work_thresholds({ 1, 5, 6, 7 }, 67, "auto", "", 60)
assert(auto_th[1] == 88 and auto_th[5] == 83 and auto_th[6] == 88 and auto_th[7] == 83,
  "auto mode should resolve per-job top spawnable tiers")
local manual_th = planner.resolve_work_thresholds({ 5, 6, 7 }, 67, "manual", "5:80,6:90", 75)
assert(manual_th[5] == 80 and manual_th[6] == 90 and manual_th[7] == 83,
  "manual mode should apply per-job scores and match UI auto-tier default for unset jobs when lv > 0")
local manual_th_offline = planner.resolve_work_thresholds({ 5, 7 }, 0, "manual", "5:80", 75)
assert(manual_th_offline[5] == 80 and manual_th_offline[7] == 75,
  "manual mode should fall back to fallback_min_score when player_lv is unavailable")
local per_job_set = planner.work_pet_set({ 6, 7 }, 67, { [6] = 88, [7] = 83 })
assert(next(per_job_set) ~= nil, "per-job threshold map should include top watering and mining species")

local sample = "101\t9001\t500214\t3001\t2\t0\t1\t0\t0\t100\t100\t10\t20\t30\t12.5\t燃喵\n"
  .. "102\t9002\t500231\t3002\t0\t1\t1\t1\t0\t500\t500\t50\t20\t30\t25.0\t铁鬃霸主"
local mons = planner.parse_monsters(sample)
assert(#mons == 2, "should parse 2 monsters")
assert(mons[1].special == 2 and mons[1].name == "燃喵", "special monster should sort first")

local cards = { [1000001] = 20, [1000004] = 5, [1000091] = 1 }
local b1 = planner.pick_ball(mons[1], cards, 1000001, { shiny_prismatic = true, special_ball = 1000004 })
assert(b1 == 1000091, "pure shiny should pick prismatic card when enabled")

-- 幻彩星结卡（1000091）不能用于本身已有星彩/异色的奇波或无变色幻域兽，必须自动跳过并顺延
for _, case in ipairs({
  { name = "异色", special = 1, pet_id = 500213 },
  { name = "闪光异色", special = 3, pet_id = 500213 },
  { name = "星彩", special = 4, pet_id = 500213 },
  { name = "闪光星彩", special = 5, pet_id = 500213 },
  { name = "周限幻域兽(阿玛尔蒂亚)", special = 0, pet_id = 500364, is_boss = true },
  { name = "周限幻域兽(柯瑞夏)", special = 0, pet_id = 500537, is_boss = true },
}) do
  local target = { pet_id = case.pet_id, name = case.name, special = case.special, is_boss = case.is_boss == true, rare = false, dist = 5 }
  local picked = planner.pick_ball(target, { [1000091] = 3, [1000009] = 2 }, 1000091, {
    shiny_prismatic = true,
    special_card_priority = "1000091,1000009",
    fallback_hand_card = true,
  })
  assert(picked == 1000009, case.name .. " must skip prismatic card 1000091 and fall through to 1000009, got " .. tostring(picked))
end

-- 可配置星结卡优先级：完整档位、用完顺延、不混入列表外卡
local normal_mon = { pet_id = 500213, name = "菇噜噜", special = 0, is_boss = false, rare = false, dist = 5 }
local special_mon = { pet_id = 500213, name = "菇噜噜", special = 2, is_boss = false, rare = false, dist = 5 }
local order_all = planner.parse_card_priority(
  "1000006,1000004,1000005,1000009,1000003,1000008,1000007,1000002,1000001,1000091")
assert(#order_all == 10, "priority parser should keep all 10 tiers")
local b2 = planner.pick_ball(normal_mon, { [1000004] = 2, [1000001] = 5 }, 1000001,
  { normal_card_priority = "1000006,1000004,1000001" })
assert(b2 == 1000004, "卓然 out of stock should fall through to 闪耀 in configured order")
local b3 = planner.pick_ball(normal_mon, { [1000001] = 5, [1000009] = 9 }, 1000009,
  { normal_card_priority = "1000006,1000004,1000001" })
assert(b3 == 1000001, "exhausted higher-priority cards should use next listed card")
local b4 = planner.pick_ball(normal_mon, { [1000009] = 9 }, 1000009,
  { normal_card_priority = "1000006,1000004,1000001" })
assert(b4 == 0, "explicit priority list must not silently use unlisted card or hand card")
local b5 = planner.pick_ball(special_mon, { [1000006] = 3, [1000005] = 1 }, 1000001,
  { special_card_priority = "1000006,1000005" })
assert(b5 == 1000006, "special target should follow configured priority top card")
local b6 = planner.pick_ball(special_mon, { [1000005] = 1 }, 1000001,
  { special_card_priority = "1000006,1000005" })
assert(b6 == 1000005, "special target should fall through to next configured card")
local b7 = planner.pick_ball(normal_mon, { [1000004] = 1, [1000001] = 2 }, 1000001,
  { normal_ball = 1000004 })
assert(b7 == 1000004, "legacy normal_ball should remain first when priority list is absent")
local b8 = planner.pick_ball(normal_mon, { [1000001] = 2 }, 1000001,
  { normal_ball = 1000004 })
assert(b8 == 1000001, "legacy mode should fall back to low-to-high default order")
-- 开关：优先级列表全部无库存时回退当前手持卡（普通与特殊/首领均生效）
local hand_cards = { [1000009] = 7 }
local b9 = planner.pick_ball(normal_mon, hand_cards, 1000009,
  { normal_card_priority = "1000004,1000006,1000003,1000008" })
assert(b9 == 0, "without fallback switch exhausted priority list should not use hand card")
local b10 = planner.pick_ball(normal_mon, hand_cards, 1000009,
  { normal_card_priority = "1000004,1000006,1000003,1000008", fallback_hand_card = true })
assert(b10 == 1000009, "fallback switch should use held card when priority list is exhausted")
local b11 = planner.pick_ball(special_mon, hand_cards, 1000009,
  { special_card_priority = "1000005,1000006", fallback_hand_card = true })
assert(b11 == 1000009, "fallback switch should also work for special/boss targets")
local b12 = planner.pick_ball(normal_mon, {}, 1000009,
  { normal_card_priority = "1000004", fallback_hand_card = true })
assert(b12 == 0, "fallback switch must still require held card to have stock")

local act_boss = planner.decide_action(mons[2], "boss", { range = 50, rarity_filter = "special", boss_kill_normal = true }, nil, {})
assert(act_boss == "kill", "normal boss should be killed in boss mode when boss_kill_normal=true")

-- 工作奇波模式不受其他模式隐藏残留的 keywords / rarity_filter 影响
local work_r = planner.build_route(100, "work", 0, 0, 0, {
  work_jobs = { 3 }, work_job = 3, work_score_mode = "auto", work_player_lv = 65,
  keywords = "不存在的奇波名",
})
assert(#work_r > 0, "work mode route should ignore hidden keywords from nearby/route mode")
local work_mon = { pet_id = 500214, name = "燃喵", special = 0, is_boss = false, rare = false, catchable = true, dist = 10 }
local act_work = planner.decide_action(work_mon, "work",
  { range = 50, rarity_filter = "special", require_catchable = true },
  { [500214] = { hi = 70 } },
  planner.parse_keywords("不存在的奇波名"))
assert(act_work == "catch", "work mode action should ignore hidden keywords and rarity_filter")
assert(planner.format_work_thresholds_label({ 3 }, { [3] = 78 }, true) == "伐木 78档",
  "human-readable work threshold label should format job name and tier")

-- 首领 / 特殊奇波应使用特殊/首领卡优先级并拥有更高的单目标重试预算
local boss_mon = { pet_id = 500082, name = "雷冠牦", special = 0, is_boss = true, rare = false, dist = 10 }
local b_boss = planner.pick_ball(boss_mon, { [1000004] = 160, [1000005] = 513, [1000009] = 1482 }, 1000004, {
  normal_card_priority = "1000004,1000006,1000003,1000008",
  special_card_priority = "1000009,1000005",
})
assert(b_boss == 1000009, "boss should pick special_card_priority top card (无瑕 1000009), got " .. tostring(b_boss))
assert(planner.effective_max_tries(normal_mon, { max_tries = 4 }) == 4, "normal monster should use configured max_tries")
assert(planner.effective_max_tries(boss_mon, { max_tries = 4 }) == 12, "boss should have at least 12 retries")
assert(planner.effective_max_tries(special_mon, { max_tries = 4 }) == 12, "special monster should have at least 12 retries")
assert(planner.effective_max_tries(boss_mon, { max_tries = 18 }) == 18, "higher user max_tries should be preserved")

-- 客户端瞬时 catchable=false（但物种本身 table_catchable=true）不应在 planner 层静默跳过；
-- 配置表明确不可星结（table_catchable=false）才直接跳过。
local temp_uncatchable = {
  pet_id = 500214, name = "燃喵", special = 0, is_boss = false, rare = false,
  catchable = false, table_catchable = true, hostile = true, hp = 1, max_hp = 100, dist = 12,
}
assert(planner.decide_action(temp_uncatchable, "work",
  { range = 50, require_catchable = true, press_hp = true },
  { [500214] = { hi = 70 } }, {}) == "catch",
  "temporarily uncatchable species should still be handed to main.lua wait/probe state machine")
local never_catchable = {
  pet_id = 500214, name = "不可抓怪", special = 0, is_boss = false, rare = false,
  catchable = false, table_catchable = false, hostile = true, hp = 1, max_hp = 100, dist = 12,
}
assert(planner.decide_action(never_catchable, "work",
  { range = 50, require_catchable = true, press_hp = true },
  { [500214] = { hi = 70 } }, {}) == "skip",
  "species with table_catchable=false should be skipped immediately")

local parsed19 = planner.parse_monsters("201\t9101\t500214\t3001\t0\t0\t0\t1\t0\t1\t100\t1\t2\t3\t12.0\t燃喵\t1\t-1\t0\n")
assert(#parsed19 == 1 and parsed19[1].catchable == false and parsed19[1].table_catchable == false,
  "19th TSV column should parse table_catchable=false")

-- 一键刷怪（grind_targets）特殊奇波判定与元素匹配测试
local grind_targets = require("grind_targets")
assert(grind_targets.kibo_special_action(1, true) == "catch", "异色 must be caught")
assert(grind_targets.kibo_special_action(4, true) == "catch", "星彩 must be caught")
assert(grind_targets.kibo_special_action(2, true) == "keep", "纯闪光 with keep_flash=true must be kept")
assert(grind_targets.kibo_special_action(2, false) == "catch", "纯闪光 with keep_flash=false must be caught")
assert(grind_targets.kibo_special_action(0, true) == "kill", "普通怪 must be killed")
assert(grind_targets.kibo_element_match({1, 4}, {[4] = true}) == true, "element match should succeed")
assert(grind_targets.kibo_element_match({1}, {[4] = true}) == false, "element mismatch should return false")

-- 首领巡回：默认跳过幻域兽（阿玛尔蒂亚/柯瑞夏），显式勾选才跑；方案 A 顶配工作首领必抓；清空占位符 "none" 视为空
assert(#planner.parse_keywords("none") == 0, "placeholder 'none' should parse as empty keywords")
local route_boss_101 = planner.build_route(101, "boss", 0, 0, 0, {})
for _, stop in ipairs(route_boss_101) do
  assert(not planner.is_mythical_boss(stop.pet),
    "default boss route on map 101 must skip mythical bosses, got " .. tostring(stop.pet))
end
local route_boss_myth = planner.build_route(101, "boss", 0, 0, 0, { boss_targets = "500364,500537" })
assert(#route_boss_myth == 2, "explicitly selected mythical bosses should enter boss route, got " .. #route_boss_myth)

-- 解耦验证：开启 boss_include_mythical 后全图巡回包含幻域兽；若白名单只选炎鬃霸主，即使开开关也只跑炎鬃霸主；
-- 同时首领模式彻底忽略附近/全图星结模式残留的 keywords
local route_boss_all_with_myth = planner.build_route(101, "boss", 0, 0, 0, {
  boss_include_mythical = true,
  keywords = "500214",
})
assert(#route_boss_all_with_myth == #route_boss_101 + 2,
  "boss_include_mythical=true should include 2 mythical bosses alongside all normal bosses (and ignore hidden keywords)")
local route_boss_whitelist_only = planner.build_route(101, "boss", 0, 0, 0, {
  boss_targets = "500814",
  boss_include_mythical = true,
})
assert(#route_boss_whitelist_only == 1 and route_boss_whitelist_only[1].pet == 500814,
  "whitelist boss_targets must override boss_include_mythical and only run selected boss")
assert(planner.decide_action({
  pet_id = 500364, name = "阿玛尔蒂亚", special = 0, is_boss = true, rare = true,
  hostile = true, catchable = true, table_catchable = true, dist = 10, boss_remain = 5,
  catch_ratio = 0.18, mythical_catch_avail = true,
}, "boss", {
  range = 50, rarity_filter = "special", boss_kill_normal = true, boss_include_mythical = true,
}, nil, {}) == "catch", "boss_include_mythical=true should catch mythical boss in full-boss mode")
assert(planner.decide_action({
  pet_id = 500364, name = "阿玛尔蒂亚", special = 0, is_boss = true, rare = true,
  hostile = true, catchable = true, table_catchable = true, dist = 10, boss_remain = 5,
  catch_ratio = 0.18, mythical_catch_avail = true,
}, "boss", {
  range = 50, rarity_filter = "special", boss_kill_normal = true, boss_targets = "500814", boss_include_mythical = true,
}, nil, planner.parse_keywords("500814")) == "skip", "whitelist without mythical boss must skip mythical even if boss_include_mythical=true")

-- 仅存在每日词缀首领（live_fixed 为空）时不得把固定首领全部过滤掉
local only_daily_tsv = "100.0\t200.0\t300.0\t1\t1\t1\t1\t0\t0\t每日首领\n"
local route_with_daily = planner.build_route(101, "boss", 0, 0, 0, {}, only_daily_tsv)
assert(#route_with_daily == #route_boss_101 + 1,
  "daily affix boss alone must not wipe fixed bosses from route")

-- 方案 A：顶配工作首领在「特殊与稀有 + 击杀普通首领」下普通色也星结，非顶配照常击杀
local top_boss_mon = {
  pet_id = 500814, name = "炎鬃霸主", special = 0, is_boss = true, rare = false,
  hostile = true, catchable = true, table_catchable = true, dist = 10, boss_remain = 5,
}
assert(planner.is_top_work_boss(500814, 67) == true, "炎鬃霸主 should be top work boss")
assert(planner.is_top_work_boss(500715, 67) == true, "蓝晶刺 should be top work boss")
assert(planner.is_top_work_boss(500082, 67) == true, "雷冠牦 should be top work boss")
assert(planner.is_top_work_boss(500131, 67) == true, "环影猴 should be top work boss")
assert(planner.is_top_work_boss(500231, 67) == false, "铁鬃霸主 should not be top work boss")
assert(planner.decide_action(top_boss_mon, "boss", {
  range = 50, rarity_filter = "special", boss_kill_normal = true, boss_catch_work_top = true, work_player_lv = 67,
}, nil, {}) == "catch", "top work boss should be caught when boss_catch_work_top=true")
assert(planner.decide_action(top_boss_mon, "boss", {
  range = 50, rarity_filter = "special", boss_kill_normal = true, boss_catch_work_top = false, work_player_lv = 67,
}, nil, {}) == "kill", "top work boss should be killed when boss_catch_work_top=false")

-- 幻域兽（阿玛尔蒂亚）未勾选跳过；显式勾选时按周限次数决定星结或击杀
local myth_boss_avail = {
  pet_id = 500364, name = "阿玛尔蒂亚", special = 0, is_boss = true, rare = true,
  hostile = true, catchable = true, table_catchable = true, dist = 10, boss_remain = 5,
  catch_ratio = 0.18, mythical_catch_avail = true,
}
local myth_boss_spent = {
  pet_id = 500364, name = "阿玛尔蒂亚", special = 0, is_boss = true, rare = true,
  hostile = true, catchable = false, table_catchable = true, dist = 10, boss_remain = 5,
  catch_ratio = 0.18, mythical_catch_avail = false,
}
assert(planner.decide_action(myth_boss_avail, "boss", {
  range = 50, rarity_filter = "special", boss_kill_normal = true, boss_catch_work_top = true,
}, nil, {}) == "skip", "unselected mythical boss must be skipped")
assert(planner.decide_action(myth_boss_avail, "boss", {
  range = 50, rarity_filter = "special", boss_kill_normal = true, boss_targets = "500364",
}, nil, planner.parse_keywords("500364")) == "catch", "selected mythical boss with weekly count should be caught")
assert(planner.decide_action(myth_boss_spent, "boss", {
  range = 50, rarity_filter = "special", boss_kill_normal = false, boss_targets = "500364",
}, nil, planner.parse_keywords("500364")) == "kill", "selected mythical boss without weekly count must directly kill even if boss_kill_normal=false")

-- 22 列 TSV 解析 catch_ratio / mythical_catch_avail / catch_reject
local parsed21 = planner.parse_monsters("301\t9201\t500364\t400072\t0\t1\t0\t1\t1\t1000\t1000\t1\t2\t3\t12.0\t阿玛尔蒂亚\t1\t5\t1\t0.180\t0\t6\n")
assert(#parsed21 == 1 and math.abs(parsed21[1].catch_ratio - 0.18) < 0.001
  and parsed21[1].mythical_catch_avail == false and parsed21[1].catch_reject == 6,
  "22-column TSV should parse catch_ratio, mythical_catch_avail and catch_reject")

-- 补图鉴（dex）按未满图鉴精准规划：仅飞未满图鉴物种；全满时返回空路线；未就绪时回退全图
local species_csv = planner.world_species_csv(0)
assert(species_csv:find("500023", 1, true) and species_csv:find("500214", 1, true), "world_species_csv should list world 100/101 species")
local has_dex, dex_set, dex_cnt = planner.parse_dex_incomplete("ok:500023,500214")
assert(has_dex and dex_cnt == 2 and dex_set[500023] and dex_set[500214], "parse_dex_incomplete should parse ok list")
local route_dex_filtered = planner.build_route(100, "dex", 0, 0, 0, {}, "", "ok:500023")
assert(#route_dex_filtered > 0, "dex route with incomplete 500023 on map 100 should not be empty")
for _, stop in ipairs(route_dex_filtered) do
  assert(stop.pet == 500023, "dex route must only include incomplete species, got " .. tostring(stop.pet))
end
local route_dex_done = planner.build_route(100, "dex", 0, 0, 0, {}, "", "ok:")
assert(#route_dex_done == 0, "dex route should be empty when catalog is complete")
local route_dex_fallback = planner.build_route(100, "dex", 0, 0, 0, {}, "", "unavailable")
assert(#route_dex_fallback > 100, "dex route should fall back to full map when catalog query is unavailable")

-- 全图星结（route）：未显式指定幻域兽时跳过周限幻域兽；显式勾选则纳入
local route_all_101 = planner.build_route(101, "route", 0, 0, 0, {})
for _, stop in ipairs(route_all_101) do
  assert(not planner.is_mythical_boss(stop.pet), "default route mode must skip mythical bosses, got " .. tostring(stop.pet))
end
local route_myth_explicit = planner.build_route(101, "route", 0, 0, 0, { keywords = "500364" })
assert(#route_myth_explicit == 1 and route_myth_explicit[1].pet == 500364, "explicit mythical keyword should enter route")

-- 非首领模式（nearby / dex / route）遇到本周次数用完的幻域兽应直接跳过
assert(planner.decide_action(myth_boss_spent, "nearby", { range = 50, rarity_filter = "all" }, nil, {}) == "skip",
  "nearby mode must skip exhausted mythical boss")
assert(planner.decide_action(myth_boss_spent, "route", { range = 50, rarity_filter = "all" }, nil, {}) == "skip",
  "route mode must skip exhausted mythical boss")
local myth_dex_spent = {
  pet_id = 500364, name = "阿玛尔蒂亚", special = 0, is_boss = true, rare = true, in_dex = false,
  hostile = true, catchable = false, table_catchable = true, dist = 10, boss_remain = 5,
  catch_ratio = 0.18, mythical_catch_avail = false,
}
assert(planner.decide_action(myth_dex_spent, "dex", { range = 50 }, nil, {}) == "skip",
  "dex mode must skip exhausted mythical boss")

-- 跨模式速抓最近一只（once_unfiltered=true）不应被隐藏的 keywords / rarity_filter 误过滤
assert(planner.decide_action(normal_mon, "nearby", {
  range = 50, rarity_filter = "flash_astral", once_unfiltered = true,
}, nil, planner.parse_keywords("不存在的物种")) == "catch",
  "once_unfiltered should ignore hidden rarity_filter and keywords")

-- 小捕捉范围（如 5m）应自动收紧点位合并半径，避免吞掉相邻点位
local route_small_r = planner.build_route(100, "route", 0, 0, 0, { range = 5 })
local route_default_r = planner.build_route(100, "route", 0, 0, 0, { range = 45 })
assert(#route_small_r > #route_default_r, "smaller capture range should use tighter merge radius")

-- 一键刷怪多选配置解析（新版 kibo_series / kibo_elements + 兼容旧 kibo_series_1..3 / kibo_elem_1..9）
local s_new = grind_targets.parse_series_ids("500043+500044+500045+500185,500132", true, { "500214" })
assert(s_new and s_new[500043] and s_new[500185] and s_new[500132] and not s_new[500214],
  "new kibo_series should parse '+' and ',' joined ids and ignore legacy fields")
local s_cleared = grind_targets.parse_series_ids("", true, { "500214" })
assert(s_cleared == nil, "explicitly cleared kibo_series must not fall back to legacy kibo_series_1")
local s_legacy = grind_targets.parse_series_ids("", false, { "500214,500215", "none", "500132" })
assert(s_legacy and s_legacy[500214] and s_legacy[500215] and s_legacy[500132],
  "unmigrated config should fall back to legacy kibo_series_1..3")

local e_new, e_any = grind_targets.parse_elements_map("1,6,9", { [1] = false, [2] = true })
assert(e_any and e_new[1] and e_new[6] and e_new[9] and not e_new[2],
  "new kibo_elements should select only listed element ids")
local e_legacy, e_legacy_any = grind_targets.parse_elements_map(nil, { [1] = false, [2] = true, [3] = false, [4] = false, [5] = false, [6] = false, [7] = false, [8] = false, [9] = false })
assert(e_legacy_any and e_legacy[2] and not e_legacy[1],
  "unmigrated config should fall back to legacy kibo_elem_1..9")

-- 工作奇波实时刷新查询：map_id 映射、查询 id 拼接、结果解析与路线过滤
assert(planner.work_point_map_id(101, 733.19, 205.597, 264.69) == 4500012,
  "站 1 小星喵应映射到 worldmap id 4500012")
assert(planner.work_point_map_id(101, 0, 0, 0) == nil, "非工作点位坐标不应有 map_id")

local q_route_101 = planner.build_route(101, "work", 0, 100, 0, watering_opts)
assert(#q_route_101 > 0, "watering work route on map 101 should not be empty")
local mapped_nodes = 0
for _, node in ipairs(q_route_101) do
  local mids = planner.node_map_ids(node)
  if #mids > 0 then
    mapped_nodes = mapped_nodes + 1
    assert(node.map_id and node.map_id > 0, "map_id should be positive")
    if (node.cluster_size or 1) == 1 then
      assert(planner.work_point_map_id(101, node.x, node.y, node.z) == node.map_id,
        "单点路线节点坐标应能反查同一 map_id")
    end
  end
end
assert(mapped_nodes > 0, "工作路线节点应带上 worldmap map_id 供实时刷新查询")

-- 质心聚类保留所有成员 map_ids，不再丢失相邻被合并点位（6600381/6600385/6600390 及蓝角刺三点合站）
local work_679 = planner.build_route(101, "work", 0, 100, 0, {
  work_jobs = { 6, 7, 9 }, work_score_mode = "auto", work_player_lv = 72, range = 45,
})
local all_mids_679 = {}
local blue_thorn_cluster = nil
for _, node in ipairs(work_679) do
  local mids = planner.node_map_ids(node)
  for _, mid in ipairs(mids) do all_mids_679[mid] = true end
  local has_396, has_395, has_393 = false, false, false
  for _, mid in ipairs(mids) do
    if mid == 6600396 then has_396 = true end
    if mid == 6600395 then has_395 = true end
    if mid == 6600393 then has_393 = true end
  end
  if has_396 and has_395 and has_393 then blue_thorn_cluster = node end
end
assert(all_mids_679[6600381] and all_mids_679[6600385] and all_mids_679[6600390],
  "质心聚类合并后必须保留被吸收点位的全部 map_id")
assert(blue_thorn_cluster ~= nil, "间距 18~20m 的 3 个蓝角刺点位应质心聚类合为 1 站")

-- 多 map_ids 站点过滤：只要任一成员已刷新就保留，全部未刷新才过滤
local multi_node = { map_id = 6600393, map_ids = { 6600393, 6600395, 6600396 } }
assert(#planner.filter_work_route({ multi_node }, { [6600396] = true }) == 1,
  "主 map_id 未刷新但同站其他成员已刷新时应保留站点")
assert(#planner.filter_work_route({ multi_node }, {}) == 0,
  "站点全部 map_ids 未刷新时应过滤掉")

-- 工作奇波模式普通色首领按普通卡优先级抓捕（不烧无瑕卡）；异色/闪光首领仍走特卡；首领模式普通首领仍走特卡
local card_bag = { [1000004] = 160, [1000005] = 513, [1000009] = 1482 }
local work_normal_boss_ball = planner.pick_ball(boss_mon, card_bag, 1000004, {
  mode = "work",
  normal_card_priority = "1000004,1000005",
  special_card_priority = "1000009,1000005",
})
assert(work_normal_boss_ball == 1000004,
  "work mode normal boss should use normal_card_priority (闪耀 1000004), got " .. tostring(work_normal_boss_ball))
local shiny_boss = { pet_id = 500082, name = "雷冠牦", special = 2, is_boss = true, rare = false, dist = 10 }
local work_shiny_boss_ball = planner.pick_ball(shiny_boss, card_bag, 1000004, {
  mode = "work",
  normal_card_priority = "1000004,1000005",
  special_card_priority = "1000009,1000005",
})
assert(work_shiny_boss_ball == 1000009,
  "work mode shiny boss must still use special_card_priority (无瑕 1000009), got " .. tostring(work_shiny_boss_ball))
local boss_mode_ball = planner.pick_ball(boss_mon, card_bag, 1000004, {
  mode = "boss",
  normal_card_priority = "1000004,1000005",
  special_card_priority = "1000009,1000005",
})
assert(boss_mode_ball == 1000009,
  "boss mode normal boss should keep using special_card_priority (无瑕 1000009), got " .. tostring(boss_mode_ball))

local q_ids = planner.work_live_query_ids(q_route_101)
assert(q_ids ~= "" and q_ids:find(",", 1, true) ~= nil, "查询 id 应以逗号拼接")
local q_first = tonumber(q_ids:match("^%d+"))
assert(q_first and q_first > 0, "查询 id 应按数值升序并以数字开头")
assert(planner.work_live_query_ids({ { map_id = q_first }, { map_id = q_first } }) == tostring(q_first),
  "重复 map_id 在查询 id 中应去重")
assert(planner.work_live_query_ids({}) == "", "空路线查询 id 应为空串")

local ready = planner.parse_work_live_points(tostring(q_first) .. ":1,999999999:0,888888888:-1")
assert(ready[q_first] == true, "state=1 应判定为已刷新")
assert(ready[999999999] == nil and ready[888888888] == nil, "state=0/-1 不应判定为已刷新")
assert(next(planner.parse_work_live_points(nil)) == nil, "空返回不应产生已刷新点位")

local test_route = { { map_id = q_first }, { map_id = 999999999 }, {} }
local filtered = planner.filter_work_route(test_route, ready)
assert(#filtered == 2 and filtered[1].map_id == q_first and filtered[2].map_id == nil,
  "过滤应只保留已刷新的 map_id 点位并保留无 map_id 的旧点位")

-- 自定义纯闪光奇波用卡优先级：仅对所选奇波且严格为纯闪光（special==2，排除星彩/异色）生效；
-- 设定的星结卡全无库存时返回 0, "custom_shiny_missing"，绝不回退特殊卡或手持卡。
local custom_opts = {
  custom_shiny_species = "500213,500369",
  custom_shiny_card_priority = "1000091,1000006",
  special_card_priority = "1000009,1000005",
  normal_card_priority = "1000001",
  shiny_prismatic = true,
  fallback_hand_card = true,
}
assert(planner.has_custom_shiny_rule(custom_opts) == true, "已选奇波与卡片时应激活自定义纯闪光规则")
assert(planner.has_custom_shiny_rule({ custom_shiny_species = "500213", custom_shiny_card_priority = "" }) == false,
  "未配自定义卡片优先级时不应激活自定义规则")

local pure_shiny_match = { pet_id = 500213, name = "菇噜噜", special = 2, is_boss = false, rare = false, dist = 6 }
local c1, r1 = planner.pick_ball(pure_shiny_match, { [1000091] = 2, [1000009] = 5 }, 1000009, custom_opts)
assert(c1 == 1000091 and r1 == "custom_shiny", "命中自定义纯闪光应优先用自定义列表第一张(幻彩)")

local c2, r2 = planner.pick_ball(pure_shiny_match, { [1000006] = 3, [1000009] = 5 }, 1000009, custom_opts)
assert(c2 == 1000006 and r2 == "custom_shiny", "自定义列表首卡无库存应顺延自定义列表第二张(卓然)")

local c3, r3 = planner.pick_ball(pure_shiny_match, { [1000009] = 5, [1000005] = 5 }, 1000009, custom_opts)
assert(c3 == 0 and r3 == "custom_shiny_missing",
  "自定义纯闪光所列卡均无库存时必须直接返回 custom_shiny_missing 停手，绝不回退特卡或手持卡，got " .. tostring(c3) .. "/" .. tostring(r3))

-- 同一奇波处于普通(0)/异色(1)/闪光异色(3)/星彩(4)/闪光星彩(5)时，绝不能触发自定义纯闪光规则
for _, sp in ipairs({ 0, 1, 3, 4, 5 }) do
  local non_pure = { pet_id = 500213, name = "菇噜噜", special = sp, is_boss = false, rare = false, dist = 6 }
  local picked, reason = planner.pick_ball(non_pure, { [1000009] = 5, [1000001] = 5 }, 1000009, custom_opts)
  assert(reason ~= "custom_shiny" and reason ~= "custom_shiny_missing",
    "非纯闪光(special=" .. tostring(sp) .. ")不得触发自定义纯闪光规则")
  local expect = (sp == 0) and 1000001 or 1000009
  assert(picked == expect, "非纯闪光(special=" .. tostring(sp) .. ")应走常规优先级，got " .. tostring(picked))
end

-- 未在自定义清单内的其他奇波纯闪光：仍走原有 shiny_prismatic / special_card_priority 逻辑
local other_shiny = { pet_id = 500214, name = "燃喵", special = 2, is_boss = false, rare = false, dist = 6 }
local c_other, r_other = planner.pick_ball(other_shiny, { [1000009] = 5 }, 1000009, custom_opts)
assert(c_other == 1000009 and r_other ~= "custom_shiny_missing", "未选物种的纯闪光应回落到常规特殊卡优先级")

-- 验证 results.emit_shiny_card_alert 写出持久弹窗 JSON
local results = require("results")
local alert_written = {}
local ok_alert = results.emit_shiny_card_alert({
  write_state = function(name, content) alert_written[name] = content end,
}, {
  clock = 1234,
  pet_id = 500213,
  pet_name = "菇噜噜",
  cards_label = "幻彩星结卡",
  mode = "tour",
  map_name = "弗利斯城邦",
})
assert(ok_alert == true, "emit_shiny_card_alert 应返回 true")
local alert_json = alert_written["shiny-card-alert.json"] or ""
assert(alert_json:find('"kind":"custom_shiny_no_card"', 1, true) ~= nil, "应包含 custom_shiny_no_card 类型")
assert(alert_json:find("菇噜噜", 1, true) ~= nil and alert_json:find("幻彩星结卡", 1, true) ~= nil,
  "弹窗文案应包含奇波名称与设定卡片")

print("kogyoku.capture planner self-test ok")
