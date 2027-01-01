-- daily_job.lua / 一键每日 RunOnce Job 协议模块（kogyoku.world）
-- 协议文件（均位于当前模组 state 目录，通过宿主沙盒 ctx.read_state / ctx.write_state 读写）：
--   下发：daily_job.ini（[job] id / action / run_once / created_at + [options] 内存覆盖键值）
--   回执：daily_job_result.json（job_id / state / phase / progress / summary / error / updated_at）
-- 约束：执行期间仅在内存中临时覆盖配置，绝不修改、绝不写回 options.ini。

local M = {}

local JOB_FILE = "daily_job.ini"
local RESULT_FILE = "daily_job_result.json"
local MAX_STALE_SEC = 7200

local function trim(s)
  return tostring(s or ""):gsub("^%s+", ""):gsub("%s+$", "")
end

local function json_str(s)
  return '"' .. tostring(s or "")
    :gsub("\\", "\\\\")
    :gsub('"', '\\"')
    :gsub("\r", " ")
    :gsub("\n", " ") .. '"'
end

local function host_now(ctx)
  if ctx and type(ctx.now) == "function" then
    local ok, v = pcall(ctx.now)
    if ok and type(v) == "number" and v > 0 then return math.floor(v) end
  end
  if type(os) == "table" and type(os.time) == "function" then
    local ok, v = pcall(os.time)
    if ok and type(v) == "number" and v > 0 then return math.floor(v) end
  end
  return 0
end

function M.parse_ini(raw)
  if type(raw) ~= "string" or raw == "" then return nil end
  raw = raw:gsub("^\239\187\191", "")
  local job = {
    id = "",
    action = "",
    run_once = true,
    created_at = 0,
    options = {},
  }
  local section = ""
  for line in (raw .. "\n"):gmatch("([^\r\n]*)\r?\n") do
    local s = trim(line)
    if s ~= "" and s:sub(1, 1) ~= ";" and s:sub(1, 1) ~= "#" then
      local sec = s:match("^%[([^%]]+)%]$")
      if sec then
        section = trim(sec):lower()
      else
        local eq = s:find("=", 1, true)
        if eq then
          local k = trim(s:sub(1, eq - 1))
          local v = trim(s:sub(eq + 1))
          if section == "job" then
            local kl = k:lower()
            if kl == "id" then
              job.id = v
            elseif kl == "action" then
              job.action = v:lower()
            elseif kl == "run_once" then
              job.run_once = (v:lower() ~= "false" and v ~= "0")
            elseif kl == "created_at" then
              job.created_at = math.floor(tonumber(v) or 0)
            end
          elseif section == "options" and k ~= "" then
            job.options[k] = v
          end
        end
      end
    end
  end
  if job.id == "" or job.action == "" then return nil end
  return job
end

local function decode_opt_token(s)
  return (tostring(s or ""):gsub("%%(%x%x)", function(hex)
    return string.char(tonumber(hex, 16))
  end))
end

local function parse_compact_opts(raw)
  local opts = {}
  raw = trim(raw)
  if raw == "" then return opts end
  for seg in (raw .. ";"):gmatch("([^;]*);") do
    local s = trim(seg)
    if s ~= "" then
      local eq = s:find("=", 1, true)
      if eq then
        local k = trim(decode_opt_token(s:sub(1, eq - 1)))
        local v = trim(decode_opt_token(s:sub(eq + 1)))
        if k ~= "" then
          opts[k] = v
        end
      end
    end
  end
  return opts
end

local function poll_settings_job(ctx)
  if not ctx or type(ctx.setting) ~= "function" then return nil end
  local jid = trim(ctx.setting("daily_job_id", ""))
  local act = trim(ctx.setting("daily_job_action", "")):lower()
  if jid == "" or act == "" then return nil end
  local created = math.floor(tonumber(ctx.setting("daily_job_created_at", "0")) or 0)
  local opts = parse_compact_opts(ctx.setting("daily_job_opts", ""))
  return {
    id = jid,
    action = act,
    run_once = true,
    created_at = created,
    options = opts,
  }
end

local function unescape_json_str(s)
  return (tostring(s or ""):gsub('\\(["\\/])', "%1"))
end

local function is_job_terminal_in_result(ctx, job_id)
  if not ctx or type(ctx.read_state) ~= "function" then return false end
  if type(job_id) ~= "string" or job_id == "" then return false end
  local ok, raw = pcall(ctx.read_state, RESULT_FILE)
  if not ok or type(raw) ~= "string" or raw == "" then return false end
  local rid = raw:match('"job_id"%s*:%s*"([^"]*)"')
  local rstate = raw:match('"state"%s*:%s*"([^"]*)"')
  if not rid or not rstate then return false end
  if unescape_json_str(rid) ~= job_id then return false end
  rstate = rstate:lower()
  return rstate == "done" or rstate == "stopped" or rstate == "error"
end

function M.poll_file(ctx, active_job_id)
  if not ctx then return nil end
  local job = poll_settings_job(ctx)
  if not job and type(ctx.read_state) == "function" then
    local ok, raw = pcall(ctx.read_state, JOB_FILE)
    if ok and type(raw) == "string" and raw ~= "" then
      job = M.parse_ini(raw)
    end
  end
  if not job then return nil end
  if job.id ~= active_job_id then
    if job.action == "start" and is_job_terminal_in_result(ctx, job.id) then
      return nil
    end
    if job.created_at > 0 then
      local now = host_now(ctx)
      if now > 0 and (now - job.created_at) > MAX_STALE_SEC then
        return nil
      end
    end
  end
  return job
end

function M.wrap_ctx(ctx, overrides)
  if type(overrides) ~= "table" then return ctx end
  local proxy = {}
  for k, v in pairs(ctx) do
    proxy[k] = v
  end
  proxy._daily_override = true
  proxy.setting = function(key, def)
    local raw = overrides[key]
    if raw == nil then
      return ctx.setting(key, def)
    end
    if type(def) == "boolean" then
      local low = tostring(raw):lower()
      if low == "true" or low == "1" then return true end
      if low == "false" or low == "0" then return false end
      return def
    elseif type(def) == "number" then
      local n = tonumber(raw)
      if n ~= nil then return n end
      return def
    end
    return tostring(raw)
  end
  return proxy
end

-- resolve_world_actions 根据方案配置决定本次每日采集要依次入队哪些动作（egg_start / chest_start / gather_start / explore_start）。
-- 优先直接读取方案里保存的顶部多选勾选（task_egg / task_chest / task_gather / task_explore），所见即所得；
-- 兼容旧方案未携带这些键时再回落自动推断。
function M.resolve_world_actions(eff_ctx)
  local explicit = trim(eff_ctx.setting("daily_actions", ""))
  if explicit ~= "" then
    local out, seen = {}, {}
    for tok in explicit:gmatch("[^,%s;]+") do
      local act = tok:lower()
      if (act == "egg_start" or act == "chest_start" or act == "gather_start" or act == "explore_start")
        and not seen[act] then
        seen[act] = true
        out[#out + 1] = act
      end
    end
    return out
  end

  local raw_egg = eff_ctx.setting("task_egg", "__unset__")
  local raw_chest = eff_ctx.setting("task_chest", "__unset__")
  local raw_gather = eff_ctx.setting("task_gather", "__unset__")
  local raw_explore = eff_ctx.setting("task_explore", "__unset__")
  if raw_egg ~= "__unset__" or raw_chest ~= "__unset__" or raw_gather ~= "__unset__" or raw_explore ~= "__unset__" then
    local out = {}
    if eff_ctx.setting("task_egg", true) == true then out[#out + 1] = "egg_start" end
    if eff_ctx.setting("task_chest", true) == true then out[#out + 1] = "chest_start" end
    if eff_ctx.setting("task_gather", true) == true then out[#out + 1] = "gather_start" end
    if eff_ctx.setting("task_explore", false) == true then out[#out + 1] = "explore_start" end
    return out
  end

  local actions = {}
  -- 兼容旧方案：未保存 task_* 时按内容推断
  local egg_nests = eff_ctx.setting("egg_collect_nests", false) == true
  local egg_rarities = trim(eff_ctx.setting("egg_rarities", ""))
  local egg_tiers = trim(eff_ctx.setting("egg_tiers", ""))
  local egg_wild = (egg_rarities ~= "" or egg_tiers ~= "")
  if egg_wild or egg_nests then
    actions[#actions + 1] = "egg_start"
  end

  local chest_scope = trim(eff_ctx.setting("chest_scope", "purple")):lower()
  if chest_scope ~= "" and chest_scope ~= "none" and chest_scope ~= "off" then
    actions[#actions + 1] = "chest_start"
  end

  local any_gather = eff_ctx.setting("gather_items", true) == true
    or eff_ctx.setting("gather_shrubs", false) == true
    or eff_ctx.setting("gather_trees", true) == true
    or eff_ctx.setting("gather_mining", true) == true
    or eff_ctx.setting("gather_attack", true) == true
    or trim(eff_ctx.setting("gather_selected", "")) ~= ""
  if any_gather then
    actions[#actions + 1] = "gather_start"
  end
  return actions
end

function M.new_state()
  return {
    id = "",
    overrides = nil,
    eff_ctx = nil,
    last_cmd_sig = "",
    last_result_sig = "",
    started = false,
    dispatched = false,
    total_done = 0,
    total_failed = 0,
    next_poll_at = 0,
    next_report_at = 0,
  }
end

function M.write_result(st, ctx, job_id, state_name, phase, progress, summary, err_msg)
  if not ctx or type(ctx.write_state) ~= "function" then return false end
  if type(job_id) ~= "string" or job_id == "" then return false end
  local sig = table.concat({
    job_id,
    tostring(state_name or ""),
    tostring(phase or ""),
    tostring(progress or ""),
    tostring(summary or ""),
    tostring(err_msg or ""),
  }, "\n")
  if st and st.last_result_sig == sig then
    return false
  end
  if st then st.last_result_sig = sig end
  local payload = string.format(
    '{"job_id":%s,"state":%s,"phase":%s,"progress":%s,"summary":%s,"error":%s,"updated_at":%d}',
    json_str(job_id),
    json_str(state_name or ""),
    json_str(phase or ""),
    json_str(progress or ""),
    json_str(summary or ""),
    json_str(err_msg or ""),
    host_now(ctx)
  )
  local ok = pcall(ctx.write_state, RESULT_FILE, payload)
  return ok
end

return M
