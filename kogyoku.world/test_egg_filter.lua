-- test_egg_filter.lua
package.path = "D:\\WindowsDev\\KogyokuMods\\kogyoku.world\\?.lua;" .. package.path
local ef = require("egg_filter")

local function make_ctx(tbl)
    return {
        setting = function(k, def)
            if tbl[k] ~= nil then return tbl[k] end
            return def
        end
    }
end

local function assert_eq(a, b, msg)
    if a ~= b then
        error(("ASSERT FAILED [%s]: got=%s want=%s"):format(msg or "", tostring(a), tostring(b)), 2)
    end
end

-- 1. 默认配置：2/3/4★ 野外蛋 + 全部产蛋窝
do
    local f = ef.from_settings(make_ctx({}))
    assert_eq(f.wild_enabled, true, "default wild_enabled")
    assert_eq(f.nests_enabled, true, "default nests_enabled")
    assert_eq(ef.matches(f, {kind = "egg", spawner_id = 550001}, 1), true, "default 2* general")
    assert_eq(ef.matches(f, {kind = "egg", spawner_id = 550022}, 2), true, "default 3* ice")
    assert_eq(ef.matches(f, {kind = "egg", spawner_id = 550031}, 3), true, "default 4* gold")
    assert_eq(ef.matches(f, {kind = "egg_nest", event_id = 100013}, 4800008), true, "default butterfly nest")
    assert_eq(ef.matches(f, {kind = "egg_nest", event_id = 100002}, 4800006), true, "default chick nest")
end

-- 2. 仅收 3★/4★ 蛋（跳过 2★ 蓝蛋）
do
    local f = ef.from_settings(make_ctx({egg_rarities = "3,4", collect_egg_nests = false}))
    assert_eq(ef.matches(f, {kind = "egg", spawner_id = 550001}, 1), false, "skip 2* general 100")
    assert_eq(ef.matches(f, {kind = "egg", spawner_id = 550018}, 2), false, "skip 2* general 101")
    assert_eq(ef.matches(f, {kind = "egg", spawner_id = 550003}, 3), true, "keep 3* fire")
    assert_eq(ef.matches(f, {kind = "egg", spawner_id = 550012}, 4), true, "keep 4* gold")
    assert_eq(ef.matches(f, {kind = "egg"}, 2100020), false, "fixed 2* huohuaque skipped")
    assert_eq(ef.matches(f, {kind = "egg"}, 300031), true, "fixed 3* roufengying kept")
    assert_eq(ef.matches(f, {kind = "egg_nest", event_id = 100013}, 4800008), false, "nest disabled")
end

-- 3. 按蛋种筛选（只要火属性蛋 + 灼华之蛋）
do
    local f = ef.from_settings(make_ctx({egg_rarities = "2,3,4", egg_types = "elem_1,gold_zhuohua"}))
    assert_eq(ef.matches(f, {kind = "egg", spawner_id = 550003}, 1), true, "fire 100")
    assert_eq(ef.matches(f, {kind = "egg", spawner_id = 550020}, 2), true, "fire 101")
    assert_eq(ef.matches(f, {kind = "egg", spawner_id = 550004}, 3), false, "water rejected")
    assert_eq(ef.matches(f, {kind = "egg", spawner_id = 550012}, 4), true, "gold zhuohua 100")
    assert_eq(ef.matches(f, {kind = "egg", spawner_id = 550029}, 5), true, "gold zhuohua 101")
    assert_eq(ef.matches(f, {kind = "egg", spawner_id = 550031}, 6), false, "gold baolan rejected")
end

-- 4. 不收野外散蛋 + 只蹲「小浮蝶」产蛋窝（100013）
do
    local f = ef.from_settings(make_ctx({
        egg_rarities = "",
        collect_egg_nests = true,
        egg_nest_targets = "100013",
    }))
    assert_eq(f.wild_enabled, false, "wild disabled")
    assert_eq(ef.matches(f, {kind = "egg", spawner_id = 550031}, 1), false, "wild 4* skipped")
    assert_eq(ef.matches(f, {kind = "egg_nest", event_id = 100013}, 4800008), true, "butterfly nest kept")
    assert_eq(ef.matches(f, {kind = "egg_nest", event_id = 100017}, 4800012), false, "other nest skipped")
    -- 小浮蝶窝孵出的蛋（带 nest_event_id 或 event_id）必须放行
    assert_eq(ef.matches(f, {kind = "egg", spawner_id = 551104, nest_event_id = 100013}, 9001), true, "butterfly hatched egg kept")
    assert_eq(ef.matches(f, {kind = "egg", event_id = 100013}, 4800008), true, "butterfly event egg kept")
    assert_eq(ef.matches(f, {kind = "egg", spawner_id = 551100, nest_event_id = 100002}, 9002), false, "chick hatched egg skipped")
end

-- 5. 野外只要 4★ 金蛋 + 指定小浮蝶产蛋窝：小浮蝶窝孵出的 3★ 蛋不应被野外 4★ 规则误杀
do
    local f = ef.from_settings(make_ctx({
        egg_rarities = "4",
        collect_egg_nests = true,
        egg_nest_targets = "100013",
    }))
    assert_eq(ef.matches(f, {kind = "egg", spawner_id = 550022}, 1), false, "wild 3* skipped")
    assert_eq(ef.matches(f, {kind = "egg", spawner_id = 550031}, 2), true, "wild 4* kept")
    assert_eq(ef.matches(f, {kind = "egg", spawner_id = 551104, nest_event_id = 100013}, 9001), true, "butterfly nest egg kept even when wild=4*")
end

local desc = ef.describe(ef.from_settings(make_ctx({egg_rarities="3,4", egg_nest_targets="100013"})))
assert_eq(desc, "4★/5★奇波蛋与指定产蛋窝(1个)", "describe 4*/5* stars")

-- 6. 大世界标注筛选：默认只标 4★ 紫蛋 + 5★ 金蛋，屏蔽 3★ 蓝蛋（含固定蓝蛋与蓝蛋产蛋窝）
do
    local mf = ef.from_marker_settings(make_ctx({}))
    assert_eq(mf.enabled, true, "marker default enabled")
    assert_eq(mf.sig, "3,4|", "marker default sig")
    assert_eq(ef.matches_marker_egg(mf, {kind = "egg", spawner_id = 550001}, 1), false, "marker default skips 3* blue general")
    assert_eq(ef.matches_marker_egg(mf, {kind = "egg", spawner_id = 550018}, 2), false, "marker default skips 3* blue 101")
    assert_eq(ef.matches_marker_egg(mf, {kind = "egg"}, 2100020), false, "marker default skips fixed 3* huohuaque")
    assert_eq(ef.matches_marker_egg(mf, {kind = "egg", event_id = 100002}, 4800006), false, "marker default skips 3* chick nest egg")
    assert_eq(ef.matches_marker_egg(mf, {kind = "egg", spawner_id = 550003}, 3), true, "marker default keeps 4* purple fire")
    assert_eq(ef.matches_marker_egg(mf, {kind = "egg", spawner_id = 550012}, 4), true, "marker default keeps 5* gold")
    assert_eq(ef.matches_marker_egg(mf, {kind = "egg"}, 300031), true, "marker default keeps fixed 4* roufengying")
    assert_eq(ef.matches_marker_egg(mf, {kind = "egg", event_id = 100013}, 4800008), true, "marker default keeps 4* butterfly nest egg")
    assert_eq(ef.matches_marker_egg(mf, {kind = "egg", spawner_id = 999999}, 5), false, "marker narrowed skips unknown spawner")
    assert_eq(ef.matches_marker_egg(mf, {kind = "chest", chest_type = "purple"}, 6), true, "marker non-egg unaffected")
end

-- 7. 大世界标注筛选：仅标 5★ 金蛋或指定蛋种
do
    local mf = ef.from_marker_settings(make_ctx({marker_egg_rarities = "4", marker_egg_types = "gold_zhuohua"}))
    assert_eq(mf.enabled, true, "marker gold only enabled")
    assert_eq(mf.sig, "4|gold_zhuohua", "marker gold sig")
    assert_eq(ef.matches_marker_egg(mf, {kind = "egg", spawner_id = 550003}, 1), false, "marker gold skips 4* fire")
    assert_eq(ef.matches_marker_egg(mf, {kind = "egg", spawner_id = 550012}, 2), true, "marker gold keeps zhuohua")
    assert_eq(ef.matches_marker_egg(mf, {kind = "egg", spawner_id = 550014}, 3), false, "marker gold skips baolan")
end

-- 8. 大世界标注筛选：星级全取消 -> 禁用标蛋
do
    local mf = ef.from_marker_settings(make_ctx({marker_egg_rarities = ""}))
    assert_eq(mf.enabled, false, "marker empty disables egg")
    assert_eq(ef.matches_marker_egg(mf, {kind = "egg", spawner_id = 550012}, 1), false, "marker empty blocks 5* gold")
end

print("ALL egg_filter TESTS PASSED! desc=" .. desc)
