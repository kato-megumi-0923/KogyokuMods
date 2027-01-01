-- 离线行为测试：用假 ctx 覆盖倍攻配置、启用/关闭、失败重试与状态上报，不依赖游戏。
local path = arg and arg[0] and arg[0]:gsub("test%.lua$", "main.lua") or "main.lua"

local function new_env(opts)
  opts = opts or {}
  local state = {
    settings = { enabled = "false", count = "10" },
    calls = {},
    logs = {},
    reports = {},
    world = opts.world ~= false,
    missing_apply = opts.missing_apply or false,
    apply_results = opts.apply_results or {},
    status_text = opts.status_text or "on x10 applied=0 repeated=0 refused=0",
  }
  for k, v in pairs(opts.settings or {}) do state.settings[k] = v end

  local ctx = {}
  function ctx.setting(key, default)
    local value = state.settings[key]
    if value == nil then return default end
    if type(default) == "number" then return tonumber(value) or default end
    if type(default) == "boolean" then
      local s = tostring(value):lower()
      return s == "true" or s == "1" or s == "yes"
    end
    return value
  end
  function ctx.log(message) state.logs[#state.logs + 1] = tostring(message) end
  function ctx.report(st, message)
    state.reports[#state.reports + 1] = { state = st, message = tostring(message) }
  end
  function ctx.world_ready() return state.world end
  if not state.missing_apply then
    function ctx.damage_apply(enabled, count)
      state.calls[#state.calls + 1] = { enabled = enabled, count = count }
      if enabled and #state.apply_results > 0 then
        local res = table.remove(state.apply_results, 1)
        if res ~= nil then return res end
      end
      return enabled and "on" or "off"
    end
    function ctx.damage_status() return state.status_text end
  end
  return state, ctx
end

local function last_report(state)
  local item = state.reports[#state.reports]
  return item and item.state or "", item and item.message or ""
end

local function step(mod, ctx, seconds, dt)
  dt = dt or 0.25
  local elapsed = 0
  while elapsed < seconds - 1e-9 do
    local slice = math.min(dt, seconds - elapsed)
    mod.on_tick(ctx, slice)
    elapsed = elapsed + slice
  end
end

local passed = 0
local function check(name, cond, detail)
  if not cond then error("测试失败: " .. name .. (detail and ("：" .. tostring(detail)) or ""), 2) end
  passed = passed + 1
  print("ok " .. passed .. " - " .. name)
end

-- 1. 默认关闭：启动时调用关闭，状态行待命
do
  local mod = assert(loadfile(path))()
  local state, ctx = new_env()
  mod.on_start(ctx)
  step(mod, ctx, 0.25)
  local st, msg = last_report(state)
  check("默认关闭", st == "idle" and msg:find("倍攻未开启", 1, true) ~= nil, st .. "|" .. msg)
  check("默认关闭调用关闭接口", #state.calls >= 1 and state.calls[#state.calls].enabled == false)
  mod.on_stop(ctx)
end

-- 2. 启用倍攻：调用 damage_apply(true, count)，状态显示倍率
do
  local mod = assert(loadfile(path))()
  local state, ctx = new_env({ settings = { enabled = "true", count = "5" } })
  mod.on_start(ctx)
  step(mod, ctx, 0.25)
  local last = state.calls[#state.calls]
  check("启用调用正参数", last and last.enabled == true and last.count == 5)
  local st, msg = last_report(state)
  check("启用状态运行中", st == "active" and msg:find("×5", 1, true) ~= nil, st .. "|" .. msg)
  mod.on_stop(ctx)
end

-- 3. 重放次数显示
do
  local mod = assert(loadfile(path))()
  local state, ctx = new_env({
    settings = { enabled = "true", count = "3" },
    status_text = "on x3 applied=12 repeated=24 refused=1",
  })
  mod.on_start(ctx)
  step(mod, ctx, 0.75)
  local st, msg = last_report(state)
  check("显示已重放次数", st == "active" and msg:find("已重放 24 次", 1, true) ~= nil, st .. "|" .. msg)
  mod.on_stop(ctx)
end

-- 4. 倍率边界与钳制
do
  local mod = assert(loadfile(path))()
  local state, ctx = new_env({ settings = { enabled = "true", count = "99999" } })
  mod.on_start(ctx)
  step(mod, ctx, 0.25)
  local last = state.calls[#state.calls]
  check("倍率上限钳制 20", last and last.enabled == true and last.count == 20, last and last.count)
  mod.on_stop(ctx)

  mod = assert(loadfile(path))()
  state, ctx = new_env({ settings = { enabled = "true", count = "0" } })
  mod.on_start(ctx)
  step(mod, ctx, 0.25)
  last = state.calls[#state.calls]
  check("倍率下限钳制为 1 且不启用", last and last.enabled == false and last.count == 1, last and (tostring(last.enabled) .. ":" .. tostring(last.count)))
  local st, msg = last_report(state)
  check("倍率为 1 状态提示", st == "idle" and msg:find("1", 1, true) ~= nil, st .. "|" .. msg)
  mod.on_stop(ctx)
end

-- 5. 关闭倍攻
do
  local mod = assert(loadfile(path))()
  local state, ctx = new_env({ settings = { enabled = "true", count = "8" } })
  mod.on_start(ctx)
  step(mod, ctx, 0.25)
  state.settings.enabled = "false"
  step(mod, ctx, 0.25)
  local last = state.calls[#state.calls]
  check("关闭调用关闭接口", last and last.enabled == false and last.count == 8)
  local st, msg = last_report(state)
  check("关闭后待命", st == "idle" and msg:find("倍攻未开启", 1, true) ~= nil, st .. "|" .. msg)
  mod.on_stop(ctx)
end

-- 6. 未进入大世界
do
  local mod = assert(loadfile(path))()
  local state, ctx = new_env({ settings = { enabled = "true", count = "6" }, world = false })
  mod.on_start(ctx)
  step(mod, ctx, 0.25)
  local st, msg = last_report(state)
  check("未进大世界等待提示", st == "waiting_world" and msg:find("×6", 1, true) ~= nil, st .. "|" .. msg)
  mod.on_stop(ctx)
end

-- 7. 缺少宿主接口
do
  local mod = assert(loadfile(path))()
  local state, ctx = new_env({ settings = { enabled = "true", count = "4" }, missing_apply = true })
  mod.on_start(ctx)
  step(mod, ctx, 0.25)
  local st, msg = last_report(state)
  check("缺少接口报错", st == "error" and msg:find("AzurLuaHost", 1, true) ~= nil, st .. "|" .. msg)
  mod.on_stop(ctx)
end

-- 8. 启用失败后重试
do
  local mod = assert(loadfile(path))()
  local state, ctx = new_env({
    settings = { enabled = "true", count = "7" },
    apply_results = { "error: 游戏类型不可用", "on" },
  })
  mod.on_start(ctx)
  step(mod, ctx, 0.25)
  local st, msg = last_report(state)
  check("启用失败显示错误", st == "error" and msg:find("游戏类型不可用", 1, true) ~= nil, st .. "|" .. msg)
  local calls_after_fail = #state.calls
  step(mod, ctx, 1.0)
  check("失败后未到重试时间不重复调用", #state.calls == calls_after_fail)
  step(mod, ctx, 1.25)
  st, msg = last_report(state)
  check("重试成功后运行中", st == "active" and msg:find("×7", 1, true) ~= nil, st .. "|" .. msg)
  mod.on_stop(ctx)
end

-- 9. 停用还原
do
  local mod = assert(loadfile(path))()
  local state, ctx = new_env({ settings = { enabled = "true", count = "9" } })
  mod.on_start(ctx)
  step(mod, ctx, 0.25)
  mod.on_stop(ctx)
  local last = state.calls[#state.calls]
  check("停用调用关闭接口", last and last.enabled == false and last.count == 9)
end

print(("全部通过：%d 项"):format(passed))
