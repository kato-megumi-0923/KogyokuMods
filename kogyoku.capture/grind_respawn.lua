-- grind_respawn.lua
-- 大世界刷怪点位刷新冷却表（按账号 UID + 地图 + 点位持久化）。
-- 结合服务端 ObjectServerData.nextRefreshTime 与本地击杀记录，避免停止再开/切图后对冷却中的远端未同步点位反复白传送，
-- 并提供单图/双图精确的「首批刷新倒计时」。

local M = {}

M.FILE_NAME = "grind-respawn.tsv"
M.DEFAULT_KILL_CD = 605
M.EMPTY_CONFIRM_CD = 180
M.MAX_NORMAL_CD = 1800
M.FLUSH_INTERVAL = 2

local SOURCE_RANK = {
  empty = 1,
  kill = 2,
  srv = 3,
}

local function uid_key(uid)
  local n = tonumber(uid)
  if n and n > 0 then
    return tostring(math.floor(n))
  end
  return "0"
end

function M.new()
  return {
    entries = {}, -- [uid_key][map_id][point_id] = { due = number, source = string }
    loaded = false,
    dirty = false,
    last_flush_at = 0,
  }
end

local function ensure_map(store, ukey, map_id)
  local by_uid = store.entries[ukey]
  if not by_uid then
    by_uid = {}
    store.entries[ukey] = by_uid
  end
  local by_map = by_uid[map_id]
  if not by_map then
    by_map = {}
    by_uid[map_id] = by_map
  end
  return by_map
end

function M.prune(store, now)
  if not store or not store.entries then return 0 end
  now = tonumber(now) or 0
  if now <= 0 then return 0 end
  local removed = 0
  for ukey, by_uid in pairs(store.entries) do
    local has_map = false
    for map_id, by_map in pairs(by_uid) do
      local has_pt = false
      for pid, rec in pairs(by_map) do
        if not rec or (tonumber(rec.due) or 0) <= now then
          by_map[pid] = nil
          removed = removed + 1
        else
          has_pt = true
        end
      end
      if has_pt then
        has_map = true
      else
        by_uid[map_id] = nil
      end
    end
    if not has_map then
      store.entries[ukey] = nil
    end
  end
  if removed > 0 then
    store.dirty = true
  end
  return removed
end

function M.deserialize(store, raw, now)
  if not store or type(raw) ~= "string" or raw == "" then return 0 end
  now = tonumber(now) or 0
  local count = 0
  for line in raw:gmatch("[^\r\n]+") do
    local u_s, m_s, p_s, due_s, src = line:match("^([0-9]+)\t([0-9]+)\t([0-9]+)\t([0-9]+)\t?([a-z]*)$")
    if u_s and m_s and p_s and due_s then
      local map_id = tonumber(m_s)
      local pid = tonumber(p_s)
      local due = tonumber(due_s)
      src = (src and SOURCE_RANK[src]) and src or "kill"
      if map_id and pid and due and (now <= 0 or due > now) then
        local by_map = ensure_map(store, u_s, map_id)
        local old = by_map[pid]
        if not old or (SOURCE_RANK[src] or 0) > (SOURCE_RANK[old.source] or 0)
          or ((SOURCE_RANK[src] or 0) == (SOURCE_RANK[old.source] or 0) and due > (old.due or 0)) then
          by_map[pid] = { due = math.floor(due), source = src }
          count = count + 1
        end
      end
    end
  end
  return count
end

function M.serialize(store, now)
  if not store or not store.entries then return "" end
  now = tonumber(now) or 0
  local rows = {}
  for ukey, by_uid in pairs(store.entries) do
    for map_id, by_map in pairs(by_uid) do
      for pid, rec in pairs(by_map) do
        local due = rec and tonumber(rec.due) or 0
        if due > now then
          rows[#rows + 1] = {
            ukey = ukey,
            map_id = map_id,
            pid = pid,
            due = math.floor(due),
            source = rec.source or "kill",
          }
        end
      end
    end
  end
  table.sort(rows, function(a, b)
    if a.ukey ~= b.ukey then return a.ukey < b.ukey end
    if a.map_id ~= b.map_id then return a.map_id < b.map_id end
    return a.pid < b.pid
  end)
  local lines = {}
  for i = 1, #rows do
    local r = rows[i]
    lines[i] = string.format("%s\t%d\t%d\t%d\t%s", r.ukey, r.map_id, r.pid, r.due, r.source)
  end
  if #lines == 0 then return "" end
  return table.concat(lines, "\n") .. "\n"
end

function M.load(store, read_fn, now)
  if not store or store.loaded or type(read_fn) ~= "function" then return 0 end
  local ok, raw = pcall(read_fn, M.FILE_NAME)
  store.loaded = true
  if not ok or type(raw) ~= "string" or raw == "" then return 0 end
  return M.deserialize(store, raw, now)
end

function M.flush(store, write_fn, now, force)
  if not store or type(write_fn) ~= "function" then return false end
  now = tonumber(now) or 0
  M.prune(store, now)
  if not store.dirty then return false end
  if not force and now > 0 and (now - (store.last_flush_at or 0)) < M.FLUSH_INTERVAL then
    return false
  end
  local payload = M.serialize(store, now)
  local ok = pcall(write_fn, M.FILE_NAME, payload)
  if ok then
    store.dirty = false
    store.last_flush_at = now
  end
  return ok == true
end

function M.record(store, uid, map_id, point_id, due, source, now)
  if not store then return false end
  map_id = tonumber(map_id)
  point_id = tonumber(point_id)
  due = tonumber(due)
  now = tonumber(now) or 0
  if not map_id or map_id <= 0 or not point_id or point_id <= 0 or not due then return false end
  due = math.floor(due)
  if now > 0 and due <= now then return false end
  if now > 0 and due > now + M.MAX_NORMAL_CD then return false end
  source = SOURCE_RANK[source] and source or "kill"
  local ukey = uid_key(uid)
  local by_map = ensure_map(store, ukey, map_id)
  local old = by_map[point_id]
  if old and now > 0 and (old.due or 0) <= now then
    old = nil
    by_map[point_id] = nil
  end
  if old then
    local old_rank = SOURCE_RANK[old.source] or 0
    local new_rank = SOURCE_RANK[source] or 0
    -- 低优先级来源（如实飞空点 180s）不得覆盖尚未过期的击杀/服务端精确冷却。
    if new_rank < old_rank then return false end
    if new_rank == old_rank and source ~= "srv" and due <= (old.due or 0) then
      return false
    end
    if old.due == due and old.source == source then return false end
  end
  by_map[point_id] = { due = due, source = source }
  store.dirty = true
  return true
end

function M.clear(store, uid, map_id, point_id)
  if not store then return false end
  map_id = tonumber(map_id)
  point_id = tonumber(point_id)
  if not map_id or not point_id then return false end
  local by_uid = store.entries[uid_key(uid)]
  local by_map = by_uid and by_uid[map_id]
  if not by_map or not by_map[point_id] then return false end
  by_map[point_id] = nil
  store.dirty = true
  return true
end

function M.get_due(store, uid, map_id, point_id, now)
  if not store then return nil, nil end
  map_id = tonumber(map_id)
  point_id = tonumber(point_id)
  now = tonumber(now) or 0
  if not map_id or not point_id then return nil, nil end
  local by_uid = store.entries[uid_key(uid)]
  local by_map = by_uid and by_uid[map_id]
  local rec = by_map and by_map[point_id]
  if not rec then return nil, nil end
  if now > 0 and (rec.due or 0) <= now then
    by_map[point_id] = nil
    store.dirty = true
    return nil, nil
  end
  return rec.due, rec.source
end

function M.evaluate_ids(store, uid, map_id, id_list, now)
  local total = type(id_list) == "table" and #id_list or 0
  if total == 0 then
    return { total = 0, cooled = 0, all_cooled = false, min_due = nil }
  end
  local cooled = 0
  local min_due = nil
  for i = 1, total do
    local due = M.get_due(store, uid, map_id, id_list[i], now)
    if due then
      cooled = cooled + 1
      if not min_due or due < min_due then
        min_due = due
      end
    end
  end
  return {
    total = total,
    cooled = cooled,
    all_cooled = cooled == total,
    min_due = min_due,
  }
end

return M
