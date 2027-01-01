-- 每轮独立保存，迟到的回包仍能写回原来的轮次。
local M = {}
local runs, order = {}, {}
local serial = 0
local active

local function json(value)
  if type(value) == "string" then
    return '"' .. value:gsub('[%z\1-\31\\"]', function(c)
      if c == '\\' or c == '"' then return '\\' .. c end
      return string.format("\\u%04x", c:byte())
    end) .. '"'
  end
  if type(value) == "number" then return tostring(value) end
  if type(value) ~= "table" then return "null" end
  local parts = {}
  if #value > 0 or next(value) == nil then
    for i, item in ipairs(value) do parts[i] = json(item) end
    return "[" .. table.concat(parts, ",") .. "]"
  end
  for key, item in pairs(value) do parts[#parts + 1] = json(key) .. ":" .. json(item) end
  return "{" .. table.concat(parts, ",") .. "}"
end

function M.start(clock, mode, jobs, score, job_thresholds)
  serial = serial + 1
  local id = string.format("%010d-%06d-%06d", tonumber(clock) or 0, serial, math.random(0, 999999))
  local job_list = {}
  if type(jobs) == "table" then
    for _, v in ipairs(jobs) do
      local n = tonumber(v)
      if n and n > 0 then job_list[#job_list + 1] = math.floor(n) end
    end
  else
    local n = tonumber(jobs)
    if n and n > 0 then job_list[1] = math.floor(n) end
  end
  local jt_map = nil
  if type(job_thresholds) == "table" and next(job_thresholds) ~= nil then
    jt_map = {}
    for k, v in pairs(job_thresholds) do
      local kn, vn = tonumber(k), tonumber(v)
      if kn and kn > 0 and vn and vn > 0 then
        jt_map[tostring(math.floor(kn))] = math.floor(vn)
      end
    end
    if next(jt_map) == nil then jt_map = nil end
  end
  local first_job = job_list[1] or 0
  active = {data = {schema = 1, id = id, mode = mode, job = first_job, jobs = job_list,
    threshold = score, job_thresholds = jt_map,
    state = "running", killed = 0, rows = {}, events = {}}, by_entity = {}, dirty = true}
  runs[id] = active
  order[#order + 1] = id
  return id
end

function M.add_killed(delta)
  if not active or active.data.state ~= "running" then return end
  local inc = math.floor(tonumber(delta) or 1)
  if inc <= 0 then return end
  active.data.killed = (tonumber(active.data.killed) or 0) + inc
  active.dirty = true
end

function M.set_killed(count)
  if not active or active.data.state ~= "running" then return end
  local n = math.floor(tonumber(count) or 0)
  if n <= (tonumber(active.data.killed) or 0) then return end
  active.data.killed = n
  active.dirty = true
end

function M.progress(point, points, pass, passes)
  if not active or active.data.state ~= "running" then return end
  local data = active.data
  if data.point == point and data.points == points and data.pass == pass and data.passes == passes then return end
  data.point, data.points, data.pass, data.passes = point, points, pass, passes
  active.dirty = true
end

function M.finish(state, reason)
  if not active or active.data.state ~= "running" then return end
  active.data.state, active.data.reason = state, reason
  active.dirty = true
end

function M.event(id, kind, eid, name, card, score, detail, cards_spec, pet_guid)
  local result = active
  if id then result = runs[id] end
  if not result then return end
  local data = result.data
  if kind == "event" then
    local card_num = (card and card ~= "") and tonumber(card) or nil
    data.events[#data.events + 1] = {name = name, card = card_num, detail = detail}
  elseif eid ~= "" then
    local row = result.by_entity[eid]
    if not row then
      row = {}
      data.rows[#data.rows + 1] = row
      result.by_entity[eid] = row
    end
    if name and name ~= "" then row.name = name end
    if card and card ~= "" then row.card = tonumber(card) end
    if score and score ~= "" then row.score = tonumber(score) end
    if pet_guid and pet_guid ~= "" then row.guid = tostring(pet_guid) end
    if cards_spec and cards_spec ~= "" then
      local total = 0
      for _, cnt_s in tostring(cards_spec):gmatch("(%d+):(%d+)") do
        total = total + (tonumber(cnt_s) or 0)
      end
      if total > 0 then
        row.cards_used = total
        row.cards_detail = tostring(cards_spec)
      end
    end
    if kind ~= "meta" then
      row.state = kind == "caught" and (data.mode == "work" and "pending" or "caught") or kind
      row.detail = detail ~= "" and detail or nil
    end
  end
  result.dirty = true
end

function M.flush(ctx)
  if type(ctx.write_state) ~= "function" then return end
  for _, id in ipairs(order) do
    local result = runs[id]
    if result.dirty then
      result.dirty = not pcall(ctx.write_state, "result-" .. id .. ".json", json(result.data))
    end
  end
  -- 保留少量内存轮次用于接收迟到回包；磁盘结果仍可读取。
  while #order > 4 and not runs[order[1]].dirty do
    runs[table.remove(order, 1)] = nil
  end
end

local alert_serial = 0

-- 写出持久弹窗提醒事件，供小玉客户端展示不会自动关闭的置顶卡片（需手动关闭）。
function M.emit_shiny_card_alert(ctx, info)
  if not ctx or type(ctx.write_state) ~= "function" then return false end
  info = type(info) == "table" and info or {}
  alert_serial = alert_serial + 1
  local clock_val = math.floor(tonumber(info.clock) or 0)
  local alert_id = string.format("shiny-%010d-%04d-%06d", clock_val, alert_serial, math.random(0, 999999))
  local pet_name = tostring(info.pet_name or "奇波")
  if pet_name == "" then pet_name = "奇波" end
  local cards_label = tostring(info.cards_label or "")
  local msg = tostring(info.message or "")
  if msg == "" then
    if cards_label ~= "" then
      msg = string.format("已发现【%s】纯闪光奇波，设定的指定星结卡（%s）暂无可用库存，已就地停手保留目标，请自行决定是否星结。",
        pet_name, cards_label)
    else
      msg = string.format("已发现【%s】纯闪光奇波，暂无所设定的指定星结卡，已就地停手保留目标，请自行决定是否星结。", pet_name)
    end
  end
  local payload = {
    schema = 1,
    id = alert_id,
    kind = "custom_shiny_no_card",
    pet_id = math.floor(tonumber(info.pet_id) or 0),
    pet_name = pet_name,
    cards_label = cards_label,
    mode = tostring(info.mode or ""),
    map_name = tostring(info.map_name or ""),
    title = tostring(info.title or "发现指定闪光奇波 · 暂无设定星结卡"),
    message = msg,
  }
  return pcall(ctx.write_state, "shiny-card-alert.json", json(payload)) == true
end

return M
