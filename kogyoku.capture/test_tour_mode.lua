-- test_tour_mode.lua / 验证方案 A「巡回星结 (tour)」多选目标路由、并集决策与幻兽/首领协同
local planner = require("planner")

-- 1. 特殊奇波 + 珍稀首领 + 幻兽 全开（每日推荐组合）
local opts_daily = {
  mode = "tour",
  tour_special = true,
  tour_boss = true,
  tour_mythical = true,
  tour_dex = false,
  tour_species = false,
  rarity_filter = "special",
  boss_kill_normal = true,
  boss_catch_work_top = false,
  always_catch_special = true,
  range = 45,
}

-- 特殊普通怪 → catch
assert(planner.decide_action({
  pet_id = 500369, name = "乐乐蛙", is_boss = false, special = 1, rare = false, in_dex = true, dist = 10,
}, "tour", opts_daily, nil, {}) == "catch")

-- 普通无特效野怪 → skip
assert(planner.decide_action({
  pet_id = 500369, name = "乐乐蛙", is_boss = false, special = 0, rare = false, in_dex = true, dist = 10,
}, "tour", opts_daily, nil, {}) == "skip")

-- 普通首领（未满 0/5，boss_kill_normal=true）→ kill 催刷新
assert(planner.decide_action({
  pet_id = 500814, name = "炎鬃霸主", is_boss = true, special = 0, rare = false, in_dex = true, dist = 10, boss_remain = 3,
}, "tour", opts_daily, nil, {}) == "kill")

-- 特殊色首领 → catch
assert(planner.decide_action({
  pet_id = 500814, name = "炎鬃霸主", is_boss = true, special = 2, rare = false, in_dex = true, dist = 10, boss_remain = 3,
}, "tour", opts_daily, nil, {}) == "catch")

-- 幻兽有本周余次 → catch
assert(planner.decide_action({
  pet_id = 500364, name = "阿玛尔蒂亚", is_boss = true, special = 0, rare = false, in_dex = true, dist = 10, mythical_catch_avail = true,
}, "tour", opts_daily, nil, {}) == "catch")

-- 幻兽本周已无余次（且 boss_kill_normal=true）→ kill
assert(planner.decide_action({
  pet_id = 500364, name = "阿玛尔蒂亚", is_boss = true, special = 0, rare = false, in_dex = true, dist = 10, mythical_catch_avail = false,
}, "tour", opts_daily, nil, {}) == "kill")

-- 关闭幻兽开关 → 幻兽 skip
local opts_no_myth = {}
for k, v in pairs(opts_daily) do opts_no_myth[k] = v end
opts_no_myth.tour_mythical = false
assert(planner.decide_action({
  pet_id = 500364, name = "阿玛尔蒂亚", is_boss = true, special = 0, rare = false, in_dex = true, dist = 10, mythical_catch_avail = true,
}, "tour", opts_no_myth, nil, {}) == "skip")

-- 2. 仅勾选补图鉴：未满图鉴怪 → catch，已满普通怪 → skip
local opts_dex = {
  mode = "tour",
  tour_special = false,
  tour_boss = false,
  tour_mythical = false,
  tour_dex = true,
  tour_species = false,
  always_catch_special = false,
  range = 45,
}
assert(planner.decide_action({
  pet_id = 500369, name = "乐乐蛙", is_boss = false, special = 0, rare = false, in_dex = false, dist = 10,
}, "tour", opts_dex, nil, {}) == "catch")
assert(planner.decide_action({
  pet_id = 500369, name = "乐乐蛙", is_boss = false, special = 0, rare = false, in_dex = true, dist = 10,
}, "tour", opts_dex, nil, {}) == "skip")

-- 3. 路由规划：勾选特殊+首领+幻兽能在新芽山谷(100)产出合并去重后的非空路线
local route = planner.build_route(100, "tour", 0, 0, 0, opts_daily, "", "")
assert(#route > 0, "tour 路线不应为空")

-- 4. 仅勾珍稀首领（可含幻兽）：boss_route_summary 应与 build_route 保持一致，不受 boss_targets 屏蔽独立幻兽开关
local opts_boss_tour = {
  mode = "tour",
  tour_special = false,
  tour_boss = true,
  tour_mythical = true,
  tour_dex = false,
  tour_species = false,
  boss_targets = "500814", -- 仅指定炎鬃霸主（弗利斯城邦）
  boss_kill_normal = true,
  rarity_filter = "special",
  range = 45,
}
local sum_myth = planner.boss_route_summary(101, opts_boss_tour, "")
local sum_no_myth = planner.boss_route_summary(101, {
  mode = "tour",
  tour_boss = true,
  tour_mythical = false,
  boss_targets = "500814",
}, "")
assert(sum_myth.total_bosses_left == sum_no_myth.total_bosses_left + 2,
  "tour 模式下勾了幻兽时，即使指定了普通首领白名单，boss_route_summary 也应计入弗利斯城邦 2 只幻兽")

print("PASS test_tour_mode (kogyoku.capture)")
