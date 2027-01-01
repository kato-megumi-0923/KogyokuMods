-- kogyoku.skillfarm 行为测试（不依赖游戏进程）
local dir = debug.getinfo(1, "S").source:sub(2):match("(.*[/\\])") or "./"

local passed, failed = 0, 0
local function check(cond, name)
  if cond then
    passed = passed + 1
  else
    failed = failed + 1
    io.stderr:write("FAIL: " .. tostring(name) .. "\n")
  end
end
local function eq(actual, expected, name)
  check(actual == expected, name .. " (got " .. tostring(actual) .. ", want " .. tostring(expected) .. ")")
end

--------------------------------------------------------------------------------
-- 1. game_bridge.lua 外层与内嵌脚本语法
--------------------------------------------------------------------------------
local ok_outer, src = pcall(dofile, dir .. "game_bridge.lua")
check(ok_outer and type(src) == "string", "game_bridge.lua 返回内嵌脚本源码")
local chunk, load_err = load(src, "@kogyoku.skillfarm.game_bridge")
check(chunk ~= nil, "内嵌脚本可编译: " .. tostring(load_err))

--------------------------------------------------------------------------------
-- 2. 加载游戏侧桥接模块，准备只读 mock
--------------------------------------------------------------------------------
local pets = {
  { petId = 500005, guid = 1005, work_status = 0, work_build = 0, pet_name = "A" },
  { petId = 500002, guid = 1002, work_status = 0, work_build = 0, pet_name = "B" },
  { petId = 500003, guid = 1003, work_status = 0, work_build = 0, pet_name = "C" },
  { petId = 500006, guid = 1006, work_status = 0, work_build = 0, pet_name = "D" },
}
local task_defs = {
  [500005] = { tid = 9105, count = 10 },
  [500002] = { tid = 9102, count = 48 },
  [500003] = { tid = 9103, count = 49 },
  [500006] = { tid = 9106, count = 50 },
}
local task_rows, pet_rows = {}, {}
local pet_catalog = {}
for pid, def in pairs(task_defs) do
  task_rows[def.tid] = { taskcondition = { 13081, 0, 50 }, nextTaskId = 0, taskname = "累计释放测试主动战斗技能" }
  pet_rows[pid] = { name = ({ [500005] = "A", [500002] = "B", [500003] = "C", [500006] = "D" })[pid] }
  pet_catalog[pid] = { tasks = { { task_id = def.tid, count = def.count, complete = false } } }
end
local task_tpl = {}
function task_tpl:getTplById(id) return task_rows[id] end
local pet_tpl = {}
function pet_tpl:getTplById(pid) return pet_rows[pid] end
function pet_tpl:getName(row) return row and row.name or "" end
local gtpl = {}
function gtpl:getIconographyTaskTpl() return task_tpl end
function gtpl:getPetTpl() return pet_tpl end
local formation = { getCurFormationType = function() return 1 end, getUsingTeamIndex = function() return 1 end }
function formation:getFormationPosPetGuid() return 0 end
L_CatalogStore = { data = { petCatalog = pet_catalog } }
L_PetStore = {}
function L_PetStore:getPetList() return pets end
L_GameTpl = gtpl
L_FormationManager = formation
L_PlayerManager = { getMainControlEntityPos = function() return { x = 0, y = 0, z = 0 } end }
L_Net = nil

assert(chunk, load_err)
local ok_run, run_err = pcall(chunk)
check(ok_run, "内嵌脚本初始化: " .. tostring(run_err))
local M = package.loaded["__kogyoku_skillfarm"]
check(type(M) == "table", "桥接模块已注册 package.loaded")
check(rawget(_G, "KogyokuSkillFarm") == M, "桥接模块已注册 _G")
if not M then os.exit(1) end

local function split_pipe(s)
  local out = {}
  for p in (s .. "|"):gmatch("([^|]*)|") do out[#out + 1] = p end
  return out
end

--------------------------------------------------------------------------------
-- 3. 扫描与 3 槽排班
--------------------------------------------------------------------------------
check(M.scan(true) == true, "M.scan 读取图鉴与闲置奇波")
local pack = split_pipe(M.get_status_pack())
eq(#pack, 17, "状态包字段数")
eq(pack[1], "0", "扫描后未运行")
eq(pack[8], "4", "图鉴总数 4")
eq(pack[9], "1", "已满 50 的数量 1")
eq(pack[10], "3", "待刷数量 3")
eq(pack[11], "0", "缺闲置数量 0")
eq(pack[12], "4", "小屋闲置 4")
eq(pack[13], "0", "小屋打工 0")

local tsv = M.get_workflow_tsv()
local wf_lines = {}
for line in tsv:gmatch("[^\r\n]+") do wf_lines[#wf_lines + 1] = line end
eq(#wf_lines, 3, "排班批次数 3")
eq(wf_lines[1], "1\tA(40)\tB(2)\tC(1)\t1", "第 1 批排班")
eq(wf_lines[2], "2\tA(39)\tB(1)\t-\t1", "第 2 批排班")
eq(wf_lines[3], "3\tA(38)\t-\t-\t38", "第 3 批排班")

-- 允许打工奇波进入排班时，闲置/打工统计保持正确
pets[1].work_status = 1
check(M.scan(true) == true, "重新扫描（含打工奇波）")
pack = split_pipe(M.get_status_pack())
eq(pack[11], "1", "排除打工后缺少闲置 1")
eq(pack[12], "3", "闲置数量 3")
eq(pack[13], "1", "打工数量 1")
M.apply_config({ excludeWorking = false })
check(M.scan(true) == true, "不排除打工奇波重新扫描")
pack = split_pipe(M.get_status_pack())
eq(pack[11], "0", "不排除打工时缺闲置 0")
pets[1].work_status = 0

--------------------------------------------------------------------------------
-- 4. 启动失败路径与运行锁
--------------------------------------------------------------------------------
eq(M.tick_farm(0.1), "idle", "未运行时 tick 返回 idle")

M.apply_config({ farmMode = 1 })
eq(M.start_farm(), "abyss_locked", "日渡尘影未解锁时拒绝启动")
eq(M.lock_owner(), "", "启动失败释放运行锁")

M.apply_config({ farmMode = 0, dungeonKeyword = "不存在的副本XYZ", enterMode = 0 })
-- search_dungeons 在缺少副本配置表时应安全失败并返回 no_dungeon
eq(M.start_farm(), "no_dungeon", "找不到副本时拒绝启动")
eq(M.lock_owner(), "", "找不到副本时释放运行锁")

package.loaded["__kogyoku_runner_lock"] = { owner = "kogyoku.capture", stop_fn = nil }
eq(M.start_farm(), "busy:kogyoku.capture", "运行锁被其他模组占用时拒绝启动")
eq(M.lock_owner(), "kogyoku.capture", "被拦截时不抢占运行锁")
package.loaded["__kogyoku_runner_lock"] = nil

--------------------------------------------------------------------------------
-- 5. 日志增量与停止
--------------------------------------------------------------------------------
local seq = tonumber(split_pipe(M.get_status_pack())[16]) or 0
local logs0 = M.get_logs_since(0)
check(type(logs0) == "string" and logs0:find("Kogyoku SkillFarm Lua 模块已加载", 1, true) ~= nil, "日志包含模块加载记录")
check(type(logs0) == "string" and logs0:find("扫描完成", 1, true) ~= nil, "日志包含扫描记录")
eq(M.get_logs_since(seq), "", "没有新日志时返回空串")
eq(M.stop_farm("测试停止"), "stopped", "stop_farm 返回 stopped")
local logs_text = M.get_logs_text()
check(type(logs_text) == "string" and logs_text:find("测试停止", 1, true) ~= nil, "日志包含停止原因")

--------------------------------------------------------------------------------
-- 6. 宿主 main.lua 基础行为（无游戏环境时安全等待）
--------------------------------------------------------------------------------
package.loaded["game_bridge"] = "return 'mock-bridge-source'"
local ok_mod, mod = pcall(dofile, dir .. "main.lua")
check(ok_mod and type(mod) == "table", "main.lua 可加载")
if ok_mod and type(mod) == "table" then
  local settings = { farm_mode = "daily" }
  local host_logs, host_reports = {}, {}
  local ctx = {
    game = { find = function() return nil end },
    setting = function(k, d) local v = settings[k]; if v == nil then return d end; return v end,
    log = function(m) host_logs[#host_logs + 1] = tostring(m) end,
    report = function(s, m) host_reports[#host_reports + 1] = { s, m } end,
  }
  check(mod.on_start(ctx) == true, "on_start 返回 true")
  check(#host_reports >= 1 and host_reports[#host_reports][1] == "starting", "on_start 上报 starting")
  settings.revision = "1"
  settings.action = "start"
  mod.on_tick(ctx, 0.1)
  check(#host_logs >= 2 and host_logs[1]:find("插件版本：kogyoku.skillfarm", 1, true) ~= nil and host_logs[#host_logs]:find("游戏 Lua 环境尚未就绪", 1, true) ~= nil, "无游戏环境时提示等待")
  local log_count = #host_logs
  mod.on_tick(ctx, 0.1)
  eq(#host_logs, log_count, "同一动作不会重复触发")
  check(mod.on_stop(ctx) == true, "on_stop 返回 true")
  check(host_reports[#host_reports][1] == "idle", "on_stop 上报 idle")
end

--------------------------------------------------------------------------------
-- 7. 宿主 <-> 桥接端到端（mock DoString）：安装、推送配置、动作与日志
--------------------------------------------------------------------------------
do
  local do_string_calls = 0
  local mock_lua_mgr = { name = "LuaManager" }
  local function mock_exec(code)
    do_string_calls = do_string_calls + 1
    local c, e = load(code, "@mock_dostring")
    if not c then return nil, e end
    local r = table.pack(pcall(c))
    if not r[1] then return nil, r[2] end
    return { [0] = r[2] }
  end
  local g = { find = function() return mock_lua_mgr end }
  function g.invoke(obj, method, sig, a, b)
    if method == "IsLuaStarted" then return true end
    if method == "DoString" then return mock_exec(a) end
    if method == "GetValue" then return obj[0] end
    return nil
  end

  package.loaded["game_bridge"] = src
  local fresh = dofile(dir .. "main.lua")
  local settings = { farm_mode = "daily", dungeon_keyword = "不存在的副本XYZ" }
  local host_logs, host_reports = {}, {}
  local ctx = {
    game = g,
    setting = function(k, d) local v = settings[k]; if v == nil then return d end; return v end,
    log = function(m) host_logs[#host_logs + 1] = tostring(m) end,
    report = function(s, m) host_reports[#host_reports + 1] = { s, m } end,
  }
  fresh.on_start(ctx)
  settings.revision = "r1"
  settings.action = "scan"
  fresh.on_tick(ctx, 0.1)
  check(do_string_calls > 0, "端到端：已向游戏侧注入脚本")
  check(package.loaded["__kogyoku_skillfarm"] ~= nil, "端到端：桥接模块已注册")
  local found_scan = false
  for _, line in ipairs(host_logs) do
    if line:find("扫描完成", 1, true) then found_scan = true end
  end
  check(found_scan, "端到端：刷新排班日志回传到宿主")

  settings.revision = "r2"
  settings.action = "start"
  fresh.on_tick(ctx, 0.4)
  local found_fail = false
  for _, line in ipairs(host_logs) do
    if line:find("启动失败", 1, true) and line:find("未找到目标副本 ID", 1, true) then found_fail = true end
  end
  check(found_fail, "端到端：启动失败原因回传到宿主")
  check(package.loaded["__kogyoku_runner_lock"] == nil or package.loaded["__kogyoku_runner_lock"].owner == nil,
    "端到端：启动失败后不残留运行锁")
  check(fresh.on_stop(ctx) == true, "端到端：on_stop 正常")

  settings.revision = "r3"
  settings.action = "start"
  settings.farm_mode = "abyss"
  fresh.on_start(ctx)
  settings.revision = "r4"
  settings.action = "start"
  fresh.on_tick(ctx, 0.1)
  check(do_string_calls > 0, "端到端：切换方案后仍可驱动")
end

if failed > 0 then
  io.stderr:write(string.format("Tests: %d passed, %d failed\n", passed, failed))
  os.exit(1)
end
print(string.format("Tests: %d passed", passed))
