-- cross_world.lua
-- 官方跨大世界地图传送器（支持新芽山谷 100 / 弗利斯城邦 101 / 夏露露村 200），
-- 不依赖大地图 UI 或弹窗语言文本，国服 / 台服 / 日服通用。

local M = {}

local none = {}
local int_arg = {"System.Int32"}
local script_args = {"System.String", "System.String", "XLua.LuaTable"}

M.MAP_NAMES = {
    [100] = "新芽山谷",
    [101] = "弗利斯城邦",
    [200] = "夏露露村",
}

M.ROUTES = {
    egg_start = {100, 101},
    chest_start = {100, 101, 200},
    purple_chest_start = {100, 101, 200},
    gather_start = {100, 101, 200},
    explore_start = {100, 101, 200},
}

local TRANSFER_SCRIPT = [[
local target_map = %d
local village_waypoint = 2000001
local centers = {[100] = {11, -44}, [101] = {600, 600}}

local function safe_num(v, def)
    local n = tonumber(v)
    if not n or n ~= n then return def or 0 end
    return n
end

local function find_birth_point(city_id)
    -- 1. 优先从 MapMgr 挑已解锁且靠近中心的传送点（避免未解锁点被拒）
    local best_id, best_dist = 0, nil
    pcall(function()
        local mgr = AzurWorld.MapMgr
        if not mgr then return end
        local store = mgr.mapStore
        local center = centers[city_id]
        local lists = {}
        pcall(function() lists[#lists + 1] = mgr:GetAllTransferNode(city_id, true) end)
        pcall(function() lists[#lists + 1] = mgr:GetAllSubTransferNode(city_id, true) end)
        for _, list in ipairs(lists) do
            if list and type(list.Count) == "number" then
                for i = 0, list.Count - 1 do
                    local n = list[i]
                    if n and n.sceneId == city_id and n.isUnLock then
                        local bid = math.floor(safe_num(n.birthPosId, 0))
                        local unlocked = bid > 0 and (not store or store:IsTransPointUnlock(bid))
                        local is_village = (city_id == 200 and n.filterMarkId == village_waypoint and bid > 0)
                        if is_village then
                            best_id = bid
                            best_dist = -1
                            return
                        elseif unlocked then
                            local d = 0
                            if center then
                                local ok_p, pos = pcall(function() return n:GetNodePos() end)
                                if ok_p and pos then
                                    d = (pos.x - center[1])^2 + (pos.z - center[2])^2
                                end
                            end
                            if not best_dist or d < best_dist then
                                best_id, best_dist = bid, d
                            end
                        end
                    end
                end
            end
        end
    end)
    if best_id > 0 then return best_id, "unlock_node" end

    -- 2. 回退查官方城市默认出生点表 TDWorldBorthposTable
    local ok_t, tbl = pcall(function() return CS.Azur.Gameplay.Table.TDWorldBorthposTable end)
    if ok_t and tbl then
        local ok1, f1, p1 = pcall(function() return tbl.QueryCityBirthPos(city_id) end)
        if ok1 and f1 and safe_num(p1, 0) > 0 then return math.floor(safe_num(p1, 0)), "query1" end
        local ok2, f2, p2 = pcall(function() return tbl.QueryCityBirthPos(city_id, 0) end)
        if ok2 and f2 and safe_num(p2, 0) > 0 then return math.floor(safe_num(p2, 0)), "query2" end
        local table_id = 0
        pcall(function()
            local inst = tbl.GetInstance and tbl.GetInstance(false)
            local it = inst and inst.GetKeysEnumerator and inst:GetKeysEnumerator()
            if not it then return end
            while it:MoveNext() do
                local id = math.floor(safe_num(it.Current, 0))
                if id > 0 then
                    local row = tbl.GetData(id, false)
                    if row then
                        local cid = math.floor(safe_num(row.cityId, 0))
                        if cid == 0 then cid = math.floor(safe_num(row.sceneId, 0)) end
                        if cid == city_id then
                            local is_def = false
                            pcall(function() is_def = (safe_num(row.isDefault, 0) == 1) or (row.isDefault == true) end)
                            if is_def then table_id = id; break end
                            if table_id == 0 or id < table_id then table_id = id end
                        end
                    end
                end
            end
            pcall(function() it:Dispose() end)
        end)
        if table_id > 0 then return table_id, "birth_table" end
    end

    -- 3. 再回退查 TDWorldFilterMarkTable
    local mark_id = 0
    pcall(function()
        local ft = CS.Azur.Gameplay.Table.TDWorldFilterMarkTable
        local rows = ft and ft.GetListDataBySceneId and ft.GetListDataBySceneId(city_id)
        if rows and type(rows.Count) == "number" then
            for i = 0, rows.Count - 1 do
                local row = rows[i]
                if row then
                    local pid = math.floor(safe_num(row.param, 0))
                    if pid <= 0 then pid = math.floor(safe_num(row.borthPosId, 0)) end
                    if pid <= 0 then pid = math.floor(safe_num(row.pointId, 0)) end
                    if pid > 0 then mark_id = pid; break end
                end
            end
        end
    end)
    if mark_id > 0 then return mark_id, "filter_mark" end
    return 0, "none"
end

local proxy = nil
pcall(function() proxy = CS.Lens.Gameplay.Modules.Azur.AzurWorld.proxyCenter end)
if not proxy then return false, "proxyCenter 不可用" end

local point, src = find_birth_point(target_map)
if point <= 0 then return false, "未找到目标地图的可用传送点（" .. tostring(src) .. "）" end

local lt = nil
pcall(function()
    local ET = CS.Azur.Gameplay.World.Proxy.ETranslateLoadingType
    if ET then
        local ok_c, v = pcall(function() return ET.__CastFrom(0) end)
        if ok_c and v ~= nil then
            lt = v
        else
            local ok_e, ve = pcall(function() return CS.System.Enum.ToObject(typeof(ET), 0) end)
            lt = (ok_e and ve ~= nil) and ve or (ET.None or ET.Normal or ET.Default)
        end
    end
end)
if lt == nil then lt = 0 end

local ok8, err8 = pcall(function() proxy:RequestTransfer(target_map, point, lt, false, false, 0, 0, nil) end)
if ok8 then return true, "ok:" .. tostring(point) .. ":" .. tostring(src) end
local ok3, err3 = pcall(function() proxy:RequestTransfer(target_map, point, lt) end)
if ok3 then return true, "ok3:" .. tostring(point) .. ":" .. tostring(src) end
local ok2, err2 = pcall(function() proxy:RequestTransfer(target_map, point) end)
if ok2 then return true, "ok2:" .. tostring(point) .. ":" .. tostring(src) end
return false, tostring(err8) .. " | " .. tostring(err3) .. " | " .. tostring(err2)
]]

function M.next_map(action, current_map, visited)
    local route = M.ROUTES[action]
    if not route then return nil end
    visited = visited or {}
    -- 先从当前地图之后的顺位找，再回绕到列表开头，避免重复跑同一张图
    local start_idx = 1
    for i, id in ipairs(route) do
        if id == current_map then
            start_idx = i + 1
            break
        end
    end
    for offset = 0, #route - 1 do
        local idx = ((start_idx - 1 + offset) % #route) + 1
        local id = route[idx]
        if id ~= current_map and not visited[id] then
            return id
        end
    end
    return nil
end

function M.new()
    return {
        active = false,
        target_map = nil,
        sent = false,
        elapsed = 0,
        arrived_elapsed = 0,
        message = nil,
        job = nil,
    }
end

function M.cancel(st)
    if not st then return end
    st.active = false
    st.target_map = nil
    st.sent = false
    st.elapsed = 0
    st.arrived_elapsed = 0
    st.message = nil
    st.job = nil
end

function M.start(st, target_map, job)
    st.active = true
    st.target_map = target_map
    st.sent = false
    st.elapsed = 0
    st.arrived_elapsed = 0
    st.job = job
    st.message = ("跨图轮采 · 准备前往 %s"):format(M.MAP_NAMES[target_map] or tostring(target_map))
end

local function submit_transfer(scene, target_map)
    local g = scene and scene.g
    if not g then return false, "场景句柄不可用" end
    if not scene.query_env then
        local manager = g.find("Lens.Gameplay.Managers", "LuaShitManager")
        local player = manager and g.invoke(manager, "get_PlayerManager", none)
        scene.query_env = player and g.get(player, "luaEnv")
    end
    if not scene.query_env then return false, "Lua 环境不可用" end
    local source = TRANSFER_SCRIPT:format(target_map)
    local ok, values = pcall(g.invoke, scene.query_env, "DoString", script_args, source, "@KogyokuWorld/cross-world", nil)
    if not ok or not values then return false, tostring(values) end
    local accepted = g.invoke(values, "GetValue", int_arg, 0) == true
    local detail = g.invoke(values, "GetValue", int_arg, 1)
    return accepted, tostring(detail or "")
end

-- 返回值：
--   "pending"  = 正在跨图传送或等待落地稳定
--   "arrived"  = 已到达目标地图并稳定，可立即续跑 st.job
--   "failed"   = 传送失败或超时（st.message 含原因）
function M.update(st, ctx, scene, dt)
    if not st or not st.active then return nil end
    local name = M.MAP_NAMES[st.target_map] or ("地图 " .. tostring(st.target_map))
    if not st.sent then
        if not scene or not scene.map_id then
            st.message = ("跨图轮采 · 等待当前地图就绪再前往 %s"):format(name)
            return "pending"
        end
        if scene.map_id == st.target_map then
            st.sent = true
            st.arrived_elapsed = 0
            st.message = ("跨图轮采 · 已到达 %s，等待场景稳定"):format(name)
            return "pending"
        end
        local ok, detail = submit_transfer(scene, st.target_map)
        if not ok then
            st.message = ("跨图轮采 · 前往 %s 失败：%s"):format(name, detail)
            ctx.log(st.message)
            st.active = false
            return "failed"
        end
        st.sent = true
        st.elapsed = 0
        st.arrived_elapsed = 0
        ctx.log(("跨图轮采 · 已发起官方跨图传送 → %s（%s）"):format(name, detail))
        st.message = ("跨图轮采 · 正在前往 %s"):format(name)
        return "pending"
    end

    st.elapsed = st.elapsed + dt
    if scene and scene.map_id == st.target_map and ctx.world_ready() then
        st.arrived_elapsed = st.arrived_elapsed + dt
        if st.arrived_elapsed >= 1.5 then
            st.message = ("跨图轮采 · 已到达 %s，继续执行"):format(name)
            st.active = false
            return "arrived"
        end
        st.message = ("跨图轮采 · 已到达 %s，等待实体加载"):format(name)
        return "pending"
    end

    if st.elapsed >= 35 then
        st.message = ("跨图轮采 · 前往 %s 超时，已停止"):format(name)
        ctx.log(st.message)
        st.active = false
        return "failed"
    end
    st.message = ("跨图轮采 · 等待切图至 %s（%.0fs）"):format(name, st.elapsed)
    return "pending"
end

return M
