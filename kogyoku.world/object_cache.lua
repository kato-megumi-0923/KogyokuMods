local M = {}
local accounts = {}
local gather_cooldown_accounts = {}
local none, str = {}, {"System.String"}
local str2 = {"System.String", "System.String"}
local str3 = {"System.String", "System.String", "System.String"}
local GATHER_FLUSH_INTERVAL = 4

local function read_wall_unix(g)
    if g and g.find and g.invoke then
        local ok_dto, dto_type = pcall(g.find, "System", "DateTimeOffset")
        if ok_dto and dto_type then
            local ok_u, utc = pcall(g.invoke, dto_type, "get_UtcNow", none)
            if ok_u and utc then
                local ok_s, secs = pcall(g.invoke, utc, "ToUnixTimeSeconds", none)
                if ok_s and type(secs) == "number" and secs > 1700000000 then
                    return math.floor(secs)
                end
            end
        end
        local ok_dt, dt_type = pcall(g.find, "System", "DateTime")
        if ok_dt and dt_type then
            local ok_u, utc = pcall(g.invoke, dt_type, "get_UtcNow", none)
            if ok_u and utc then
                local ok_t, ticks = pcall(g.invoke, utc, "get_Ticks", none)
                if ok_t and type(ticks) == "number" and ticks > 621355968000000000 then
                    return math.floor((ticks - 621355968000000000) / 10000000)
                end
            end
        end
    end
    local os_tbl = rawget(_G, "os")
    if type(os_tbl) == "table" and type(os_tbl.time) == "function" then
        local ok_o, t = pcall(os_tbl.time)
        if ok_o and type(t) == "number" and t > 0 then
            return math.floor(t)
        end
    end
    return 0
end

local function read_realtime(g, scene)
    if not (g and g.find and g.invoke) then return nil end
    local tc = scene and scene.time_class
    if not tc then
        local ok_f, found = pcall(g.find, "UnityEngine", "Time")
        if ok_f and found then
            tc = found
            if scene then scene.time_class = tc end
        end
    end
    if not tc then return nil end
    local ok_t, rt = pcall(g.invoke, tc, "get_realtimeSinceStartupAsDouble", none)
    if ok_t and type(rt) == "number" then return rt end
    return nil
end

function M.unix_now(scene)
    local g = scene and scene.g
    local rt = read_realtime(g, scene)
    if scene and rt and scene._wall_base_unix and scene._wall_base_rt
        and (rt - scene._wall_base_rt) >= 0 and (rt - scene._wall_base_rt) < 60 then
        return math.floor(scene._wall_base_unix + (rt - scene._wall_base_rt))
    end
    local wall = read_wall_unix(g)
    if scene and wall > 0 and rt then
        scene._wall_base_unix = wall
        scene._wall_base_rt = rt
    end
    return wall
end

-- 游戏每日 04:00 (UTC+8) = 每日 20:00 (UTC)，等价于 (ts + 14400) % 86400 == 0
function M.next_daily_reset(now_unix)
    if type(now_unix) ~= "number" or now_unix <= 0 then return 0 end
    local shifted = math.floor(now_unix) + 14400
    local next_day = (math.floor(shifted / 86400) + 1) * 86400
    return next_day - 14400
end

local function current_account_id(scene)
    if not scene or not scene.g then return nil end
    local g = scene.g
    local ok, account = pcall(function()
        local manager = g.invoke(scene.world, "get_playerMgr", none)
        local player = manager and g.invoke(manager, "get_myPlayerData", none)
        return player and g.invoke(player, "get_displayPlayerId", none)
    end)
    if ok and type(account) == "number" and account > 0 then
        return math.floor(account)
    end
    return nil
end

local function read(cache, scene, account)
    local g = scene.g
    local app = assert(g.find("UnityEngine", "Application"))
    local path = assert(g.find("System.IO", "Path"))
    local file = assert(g.find("System.IO", "File"))
    local version = g.invoke(app, "get_version", none)
    local root = g.invoke(app, "get_persistentDataPath", none)
    if type(root) ~= "string" or root == "" or type(version) ~= "string" or version == "" then return end
    local directory = g.invoke(path, "Combine", str2, root, "AzurLua.WorldCollectibles")
    local filename = ("%d-%d.txt"):format(account, scene.map_id)
    local full_path = g.invoke(path, "Combine", str2, directory, filename)
    cache.storage = {g = g, file = file, path = path, full_path = full_path, directory = directory, version = version}
    if g.invoke(file, "Exists", str, full_path) then
        local data = g.invoke(file, "ReadAllText", str, full_path)
        local header, records = data:match("^([^\n]+)\n(.*)$")
        if header == version then
            for row in records:gmatch("[^\n]+") do
                local id = row:match("^(%-?%d+) 2$")
                if id then cache.states[tonumber(id)] = 2 end
            end
        end
    end
end

function M.open(scene)
    local g = scene.g
    local manager = g.invoke(scene.world, "get_playerMgr", none)
    local player = manager and g.invoke(manager, "get_myPlayerData", none)
    local account = player and g.invoke(player, "get_displayPlayerId", none)
    if type(account) ~= "number" or account <= 0 then return end
    local maps = accounts[account] or {}
    accounts[account] = maps
    local cache = maps[scene.map_id]
    if not cache then
        cache = {states = {}}
        maps[scene.map_id] = cache
        pcall(read, cache, scene, account)
    end
    return cache
end

local function write(storage, states)
    local g, file = storage.g, storage.file
    g.invoke(assert(g.find("System.IO", "Directory")), "CreateDirectory", str, storage.directory)
    local temp_name = g.invoke(storage.path, "GetRandomFileName", none)
    local temp = g.invoke(storage.path, "Combine", str2, storage.directory, temp_name)
    local rows = {}
    for id, state in pairs(states) do rows[#rows + 1] = ("%d %d\n"):format(id, state) end
    table.sort(rows)
    local ok = pcall(function()
        g.invoke(file, "WriteAllText", str2, temp, storage.version .. "\n" .. table.concat(rows))
        if g.invoke(file, "Exists", str, storage.full_path) then
            g.invoke(file, "Replace", str3, temp, storage.full_path, nil)
        else
            g.invoke(file, "Move", str2, temp, storage.full_path)
        end
    end)
    if not ok then pcall(g.invoke, file, "Delete", str, temp) end
    return ok
end

function M.remember(cache, states)
    for id, state in pairs(states) do
        local completed = state == 2 and state or nil
        if cache.states[id] ~= completed then
            cache.states[id] = completed
            cache.dirty = true
        end
    end
    if cache.dirty and cache.storage then
        if cache.retry_scans and cache.retry_scans > 0 then
            cache.retry_scans = cache.retry_scans - 1
            return
        end
        local ok, saved = pcall(write, cache.storage, cache.states)
        if ok and saved then
            cache.dirty, cache.retry_scans = nil, nil
        else
            cache.retry_scans = 20
        end
    end
end

local function read_gather_cooldown(cache, scene, account, now_unix)
    local g = scene.g
    local app = assert(g.find("UnityEngine", "Application"))
    local path = assert(g.find("System.IO", "Path"))
    local file = assert(g.find("System.IO", "File"))
    local version = g.invoke(app, "get_version", none)
    local root = g.invoke(app, "get_persistentDataPath", none)
    if type(root) ~= "string" or root == "" or type(version) ~= "string" or version == "" then return end
    local directory = g.invoke(path, "Combine", str2, root, "AzurLua.WorldCollectibles")
    local filename = ("gather-cooldown-%d-%d.txt"):format(account, scene.map_id)
    local full_path = g.invoke(path, "Combine", str2, directory, filename)
    cache.storage = {g = g, file = file, path = path, full_path = full_path, directory = directory, version = version}
    if g.invoke(file, "Exists", str, full_path) then
        local data = g.invoke(file, "ReadAllText", str, full_path)
        local header, records = data:match("^([^\n]+)\n(.*)$")
        if header == version then
            local pruned = false
            for row in records:gmatch("[^\n]+") do
                local id_s, exp_s = row:match("^(%-?%d+) (%d+)$")
                local id, exp = tonumber(id_s), tonumber(exp_s)
                if id and exp then
                    if now_unix <= 0 or exp > now_unix then
                        cache.entries[id] = exp
                    else
                        pruned = true
                    end
                end
            end
            if pruned then cache.dirty = true end
        end
    end
end

local function write_gather_cooldown(storage, entries, now_unix)
    local g, file = storage.g, storage.file
    g.invoke(assert(g.find("System.IO", "Directory")), "CreateDirectory", str, storage.directory)
    local temp_name = g.invoke(storage.path, "GetRandomFileName", none)
    local temp = g.invoke(storage.path, "Combine", str2, storage.directory, temp_name)
    local ids = {}
    for id, exp in pairs(entries) do
        if type(id) == "number" and type(exp) == "number" and (now_unix <= 0 or exp > now_unix) then
            ids[#ids + 1] = id
        elseif type(id) == "number" then
            entries[id] = nil
        end
    end
    table.sort(ids)
    local rows = {}
    for i = 1, #ids do
        local id = ids[i]
        rows[i] = ("%d %d\n"):format(id, math.floor(entries[id]))
    end
    local ok = pcall(function()
        g.invoke(file, "WriteAllText", str2, temp, storage.version .. "\n" .. table.concat(rows))
        if g.invoke(file, "Exists", str, storage.full_path) then
            g.invoke(file, "Replace", str3, temp, storage.full_path, nil)
        else
            g.invoke(file, "Move", str2, temp, storage.full_path)
        end
    end)
    if not ok then pcall(g.invoke, file, "Delete", str, temp) end
    return ok
end

function M.open_gather_cooldown(scene)
    local map_id = scene and scene.map_id
    if type(map_id) ~= "number" or map_id <= 0 then return nil end
    local account = current_account_id(scene)
    if not account then return nil end
    local now_unix = M.unix_now(scene)
    local maps = gather_cooldown_accounts[account] or {}
    gather_cooldown_accounts[account] = maps
    local cache = maps[map_id]
    if not cache or cache.g ~= scene.g then
        cache = {entries = {}, account = account, map_id = map_id, g = scene.g, next_flush = 0}
        maps[map_id] = cache
        pcall(read_gather_cooldown, cache, scene, account, now_unix)
    end
    return cache
end

function M.is_gather_cooled(cache, id, now_unix)
    if not cache or type(id) ~= "number" then return false end
    local exp = cache.entries[id]
    if type(exp) ~= "number" then return false end
    if now_unix and now_unix > 0 and exp <= now_unix then
        cache.entries[id] = nil
        cache.dirty = true
        return false
    end
    return true, exp
end

function M.flush_gather_cooldown(cache, now_unix)
    if not cache or not cache.dirty or not cache.storage then return false end
    local now = type(now_unix) == "number" and now_unix or 0
    local ok, saved = pcall(write_gather_cooldown, cache.storage, cache.entries, now)
    if ok and saved then
        cache.dirty = nil
        if now > 0 then cache.next_flush = now + GATHER_FLUSH_INTERVAL end
        return true
    end
    return false
end

function M.remember_gather_cooldown(cache, id, expire_unix, now_unix, flush_now)
    if not cache or type(id) ~= "number" or type(expire_unix) ~= "number" then return false end
    local now = type(now_unix) == "number" and now_unix or 0
    local exp = math.floor(expire_unix)
    if now > 0 and exp <= now then return false end
    local prev = cache.entries[id]
    if type(prev) == "number" and prev > now and prev >= exp then
        if flush_now and cache.dirty then M.flush_gather_cooldown(cache, now) end
        return true
    end
    cache.entries[id] = exp
    cache.dirty = true
    if flush_now or (now > 0 and now >= (cache.next_flush or 0)) then
        M.flush_gather_cooldown(cache, now)
    end
    return true
end

function M.forget_gather_cooldown(cache, id)
    if not cache or type(id) ~= "number" or cache.entries[id] == nil then return false end
    cache.entries[id] = nil
    cache.dirty = true
    return true
end

function M.clear_gather_cooldown(scene)
    local cleared_entries, removed_files = 0, 0
    local account = current_account_id(scene)
    if account and gather_cooldown_accounts[account] then
        for _, cache in pairs(gather_cooldown_accounts[account]) do
            if type(cache.entries) == "table" then
                for _ in pairs(cache.entries) do cleared_entries = cleared_entries + 1 end
                cache.entries = {}
            end
            cache.dirty = nil
        end
    end
    if account and scene and scene.g then
        local g = scene.g
        pcall(function()
            local app = g.find("UnityEngine", "Application")
            local path = g.find("System.IO", "Path")
            local file = g.find("System.IO", "File")
            local dir = g.find("System.IO", "Directory")
            local root = app and g.invoke(app, "get_persistentDataPath", none)
            if type(root) ~= "string" or root == "" or not (path and file and dir) then return end
            local directory = g.invoke(path, "Combine", str2, root, "AzurLua.WorldCollectibles")
            if g.invoke(dir, "Exists", str, directory) ~= true then return end
            local pattern = ("gather-cooldown-%d-*.txt"):format(account)
            local files = g.invoke(dir, "GetFiles", str2, directory, pattern)
            if not files then return end
            local count = g.invoke(files, "get_Length", none) or 0
            for i = 0, count - 1 do
                local fp = g.invoke(files, "GetValue", {"System.Int32"}, i)
                if type(fp) == "string" and fp ~= "" then
                    local ok_d = pcall(g.invoke, file, "Delete", str, fp)
                    if ok_d then removed_files = removed_files + 1 end
                end
            end
        end)
    end
    return cleared_entries, removed_files
end

return M
