-- runner_lock.lua
-- 跨模组共享运行互斥锁（package.loaded["__kogyoku_runner_lock"]），
-- 用于与 kogyoku.capture / kogyoku.gather 等外置模组互斥，避免同时抢占角色移动与传送。

local M = {}

local none = {}
local int_arg = {"System.Int32"}
local script_args = {"System.String", "System.String", "XLua.LuaTable"}

M.OWNER = "kogyoku.world"

function M.display_name(owner)
    owner = tostring(owner or "")
    if owner == "kogyoku.capture" then return "奇波刷怪星结" end
    if owner == "kogyoku.teleport" then return "追踪传送" end
    if owner == "kogyoku.gather" then return "大世界采集助手" end
    if owner == "kogyoku.world" then return "大世界探索采集" end
    if owner == "" then return "其他模组" end
    return owner
end

local function run_lua(scene, g, source, name)
    local gg = g or (scene and scene.g)
    if not gg then return nil end
    local env = scene and scene.lock_env
    if not env then
        local ok_m, manager = pcall(gg.find, "Lens.Gameplay.Managers", "LuaShitManager")
        local ok_p, player_mgr = ok_m and manager and pcall(gg.invoke, manager, "get_PlayerManager", none)
        local ok_e, lenv = ok_p and player_mgr and pcall(gg.get, player_mgr, "luaEnv")
        if ok_e and lenv then
            env = lenv
            if scene then scene.lock_env = env end
        end
    end
    if not env then return nil end
    local ok_d, values = pcall(gg.invoke, env, "DoString", script_args, source, name, nil)
    if not ok_d or not values then return nil end
    local ok_v, val = pcall(gg.invoke, values, "GetValue", int_arg, 0)
    return ok_v and val or nil
end

function M.owner(scene, g)
    local val = run_lua(scene, g, [[
        local lk = package.loaded["__kogyoku_runner_lock"]
        return lk and tostring(lk.owner or "") or ""
    ]], "@KogyokuWorld/lock-owner")
    return type(val) == "string" and val or ""
end

function M.acquire(scene, g, owner)
    owner = owner or M.OWNER
    local source = string.format([[
        local lk = package.loaded["__kogyoku_runner_lock"]
        if type(lk) ~= "table" then
            lk = { owner = nil, stop_fn = nil }
            package.loaded["__kogyoku_runner_lock"] = lk
        end
        local owner = %q
        if lk.owner and lk.owner ~= owner then
            return "busy:" .. tostring(lk.owner)
        end
        lk.owner = owner
        lk.cancel_owner = nil
        lk.stop_fn = function() lk.cancel_owner = owner end
        return "ok"
    ]], owner)
    local val = run_lua(scene, g, source, "@KogyokuWorld/lock-acquire")
    if val == "ok" then return true, "" end
    if type(val) == "string" then
        local busy = val:match("^busy:(.+)$")
        if busy then return false, busy end
    end
    -- Lua 环境尚未就绪时不阻塞本地运行，等待后续周期再核对
    if val == nil then return true, "" end
    return false, tostring(val)
end

function M.release(scene, g, owner)
    owner = owner or M.OWNER
    local source = string.format([[
        local lk = package.loaded["__kogyoku_runner_lock"]
        local owner = %q
        if type(lk) == "table" and lk.owner == owner then
            lk.owner = nil
            lk.stop_fn = nil
            lk.cancel_owner = nil
        end
        return "ok"
    ]], owner)
    pcall(run_lua, scene, g, source, "@KogyokuWorld/lock-release")
end

return M
