-- test_popup_safety.lua / 离线单测：验证 kogyoku.capture game_bridge 弹窗防误关保护与全局重连协同读取。

package.path = "D:/WindowsDev/KogyokuMods/kogyoku.capture/?.lua;" .. package.path

local bridge_src = require("game_bridge")
local bridge_ver = tonumber(type(bridge_src) == "string" and bridge_src:match("M%._ver%s*=%s*(%d+)")) or 0
assert(bridge_ver >= 50, "game_bridge _ver should be >= 50, got " .. tostring(bridge_ver))

-- 构造最小 xLua 宿主桩环境，加载内嵌 game_bridge 脚本
_G.typeof = function(t) return t end
local BTN_TYPE = {}
local TMP_TYPE = {}
_G.CS = {
  TMPro = { TMP_Text = TMP_TYPE, TextMeshProUGUI = TMP_TYPE },
  UnityEngine = { UI = { Button = BTN_TYPE } },
  Azur = { Gameplay = { UI = { UIManager = {} } } },
}
package.loaded["__kogyoku_capture"] = nil
package.loaded["__kogyoku_reconnect"] = nil
local loader, err = load(bridge_src, "game_bridge_embedded")
assert(loader, "failed to compile game_bridge embedded script: " .. tostring(err))
assert(loader() == "ok", "game_bridge embedded script should return ok")
local M = package.loaded["__kogyoku_capture"]
assert(type(M) == "table" and type(M.dismiss_popups) == "function", "bridge module should load")
assert(type(M.global_reconnect_status) == "function", "global_reconnect_status should exist")
assert(M.probe_disconnect_popup == nil and M.click_reconnect_confirm == nil,
  "reconnect logic must live in global kogyoku.reconnect, not in kogyoku.capture")

local function make_page(texts)
  local arr = { Length = #texts }
  for i, t in ipairs(texts) do
    arr[i - 1] = { text = t }
  end
  return {
    gameObject = {
      GetComponentsInChildren = function() return arr end,
    },
  }
end

local function setup_ui(pages_map, layer_top)
  local closed_calls = {}
  _G.L_UI = {
    checkPageOpen = function(_, name) return pages_map[name] ~= nil end,
    checkPageShown = function(_, name) return pages_map[name] ~= nil end,
    getPage = function(_, name) return pages_map[name] end,
    currentPage = function(_, layer) return layer_top and layer_top[layer] or nil end,
    close = function(_, name)
      closed_calls[#closed_calls + 1] = name
      pages_map[name] = nil
    end,
  }
  return closed_calls
end

-- 1. 复现本次线上事故：简中与台服繁中可重试断线重连弹窗绝不能被 L_UI:close，且必须上报 DISCONNECT_RETRY
do
  local closed = setup_ui({
    pageNetCommonTip = make_page({ "重新连接", "STARLIGHT", "取消", "FUTURE", "确认", "当前连接失效，是否重试？" }),
    pageReward = make_page({ "获得奖励" }),
  }, { tip = "pageNetCommonTip" })
  local res = M.dismiss_popups(true)
  assert(#closed == 0, "disconnect popup must NEVER be closed")
  assert(type(res) == "string" and res:match("^DISCONNECT_RETRY|pageNetCommonTip|"),
    "retryable disconnect popup must return DISCONNECT_RETRY, got: " .. tostring(res))

  local closed_tw = setup_ui({
    pageNetCommonTip = make_page({ "重新連接", "STARLIGHT", "取消", "FUTURE", "確認", "目前連接失效，是否重試？" }),
  }, { tip = "pageNetCommonTip" })
  local res_tw = M.dismiss_popups(true)
  assert(#closed_tw == 0, "TW disconnect popup must NEVER be closed")
  assert(type(res_tw) == "string" and res_tw:match("^DISCONNECT_RETRY|pageNetCommonTip|"),
    "TW retryable disconnect popup must return DISCONNECT_RETRY, got: " .. tostring(res_tw))
end

-- 2. 顶号 / 维护 / 封禁 / 登录过期（含繁中）必须判为 DISCONNECT_FATAL，绝不关闭
do
  local fatal_cases = {
    { "提示", "取消", "确认", "您的账号已在其他设备登录，当前连接已断开" },
    { "维护公告", "确认", "服务器维护中，请稍后再试" },
    { "提示", "确认", "登录已过期，请重新登录" },
    { "提示", "取消", "確認", "您的帳號已在其他設備登入，目前連接已斷開" },
    { "維護公告", "確認", "伺服器維護中，請稍後再試" },
    { "Notice", "Confirm", "Account banned, connection lost" },
    { "お知らせ", "確認", "他の端末でログインされたため切断されました" },
  }
  for idx, texts in ipairs(fatal_cases) do
    local closed = setup_ui({
      pageNetCommonTip = make_page(texts),
    }, { tip = "pageNetCommonTip" })
    local res = M.dismiss_popups(true)
    assert(res:match("^DISCONNECT_FATAL|"), "fatal case #" .. idx .. " must be DISCONNECT_FATAL, got: " .. tostring(res))
    assert(#closed == 0, "fatal case #" .. idx .. " must NEVER be closed")
  end
end

-- 3. 超长正文（>160 字节）尾部才出现断线词：不能被截断漏判
do
  local long_prefix = string.rep("这是一段很长很长的前置提示文案用来测试截断边界", 6)
  local closed = setup_ui({
    pageCommonTip = make_page({ "系统提示", long_prefix .. "当前连接失效，请重试" }),
  }, { tip = "pageCommonTip" })
  local res = M.dismiss_popups(true)
  assert(#closed == 0 and res:match("^DISCONNECT_RETRY|"), "long disconnect popup must not bypass via truncation")
end

-- 4. 双按钮确认框（如元素微粒上限已满）与未知 pageNetCommonTip：保留不关
do
  local closed1 = setup_ui({
    pageCommonTip = make_page({ "上限已满", "STARLIGHT", "取消", "FUTURE", "确认", "部分元素微粒存储上限已满，是否继续？" }),
  }, { tip = "pageCommonTip" })
  assert(M.dismiss_popups(true) == "" and #closed1 == 0, "dual-button confirm dialog must be kept open")

  local closed2 = setup_ui({
    pageNetCommonTip = make_page({ "提示", "未知的服务器状态码 99999" }),
  }, { tip = "pageNetCommonTip" })
  assert(M.dismiss_popups(true) == "" and #closed2 == 0, "unknown pageNetCommonTip must not be closed")
end

-- 5. 已知无害单按钮 pageNetCommonTip 与常规奖励/获宠全屏弹窗仍然正常关闭
do
  local closed1 = setup_ui({
    pageNetCommonTip = make_page({ "提示", "STARLIGHT", "无匹配种子" }),
  }, { tip = "pageNetCommonTip" })
  local res1 = M.dismiss_popups(true)
  assert(#closed1 == 1 and closed1[1] == "pageNetCommonTip" and res1:find("无匹配种子", 1, true),
    "harmless whitelist pageNetCommonTip should close")

  local closed2 = setup_ui({
    pageReward = make_page({ "材料返还" }),
    pageGetPet = make_page({ "获得新奇波" }),
  }, {})
  local res2 = M.dismiss_popups(true)
  assert(#closed2 == 2 and res2:find("pageReward", 1, true) and res2:find("pageGetPet", 1, true),
    "reward popups should still auto-close")
end

-- 6. 全局重连状态协同读取
do
  package.loaded["__kogyoku_reconnect"] = nil
  assert(M.global_reconnect_status() == "off", "should return off when global reconnect not loaded")

  package.loaded["__kogyoku_reconnect"] = {
    enabled = true,
    active = true,
    in_scope = true,
    phase = "reconnecting",
    attempt = 2,
    max_attempts = 4,
    success_count = 1,
  }
  assert(M.global_reconnect_status() == "reconnecting|1|1|2|4|1",
    "unexpected global_reconnect_status: " .. tostring(M.global_reconnect_status()))
end

print("ALL test_popup_safety PASS")
