# KogyokuMods · 开发约定与构建校验

## 1. 语言与版本控制
- 所有回复、注释、commit message 均使用**简体中文**。
- 未经用户明确要求，只做本地 `git commit`，**不要执行 `git push`**。

## 2. 文件大小规范与可维护性约定
- **单文件与单函数体积规范**：
  - **单文件行数**：理想 **≤ 500 行**，常规上限 **800 行**；超过 **1,000 行** 为拆分预警线，严禁继续向超长文件堆砌新功能；非纯数据或内嵌脚本文本的文件原则上不得突破 **1,500 行**，新增状态机、协议层或独立功能域时优先建新文件。
  - **单函数体积**：单函数建议 **≤ 80 行**、嵌套深度 **≤ 3~4 层**，优先使用早返回（early return）与小辅助函数拆平控制流。
- **Lua 可维护性与安全红线**：
  - **Lua 200 个顶层 `local` 硬上限防护**：任何单个 `.lua` 文件的顶层 `local` 变量/函数数量必须远低于 200（保持在 **< 120**）；成组配置常量与无状态纯函数优先收拢进 `local CFG = { ... }` / `local U = { ... }`，避免触发编译期 `too many local variables` 导致游戏内加载失败。
  - **禁止隐式全局变量**：所有变量与函数必须显式 `local` 或挂载到明确模块表；拆分或大改后建议用 `luac -l` 扫描，杜绝意外 `GETTABUP`/`SETTABUP _ENV` 泄漏。
  - **单向模块化与沙盒边界**：多文件模组采用“主入口维护共享状态 → 子模块通过 `M.init(deps)` 显式注入依赖”的单向结构，严禁循环 `require`；运行在 `AzurLua` 沙盒内时勿假定标准 `debug`/`package` 全局库必然存在，加载路径优先走 `pcall(require, name)`。
  - **宿主接口与测试真实性**：调用任何 `ctx.*` 宿主 API 前必须确认 `AzurLua` 宿主已真实实现，严禁仅靠单测 mock 假接口掩盖实机失效。
- **重构拆分铁律**：
  - 只做**纯搬运**，严禁在拆分提交中夹带业务逻辑改写；
  - 拆分后必须保证现有单测一字不改直接跑通；
  - 严格执行 **一文件一会话一提交**，严禁“先堆进巨型文件以后再拆”。

## 3. 模组打包与测试红线
- **显式白名单同步**：`kogyoku.capture/build.ps1` 与 `kogyoku.world/build.ps1` 若使用显式 `$srcFiles` 白名单，新增任何运行时 `.lua` 文件都必须同步追加进 `$srcFiles`，避免打包 ZIP 与内部 `build_meta.lua` 哈希漏文件。
- **单测静态源码断言注意事项**：
  - `kogyoku.capture/test_diff_switch.lua` 会直接读取 `kibo_actions.lua` 原文，用正则 `local <name> = [=[...]=]` 抽取 `transit_helper_lua`、`diff_info_lua`、`diff_req_lua`、`diff_poll_lua`、`pick_transit_lua`、`transfer_map_lua` 这 6 个顶层模板变量校验，**严禁将这 6 个变量收进表或改动其声明形式**。
- **验收步骤**：
  - 修改 `kogyoku.capture` 或 `kogyoku.world` 后，先用 `D:\WindowsDev\tools\lua54\lua.exe` 跑通对应目录全部 `test*.lua`；
  - 再运行根目录 `.\build_bundle.ps1` 完成 `luac -p` 语法校验、内嵌脚本校验与合集包构建；
  - 如需同步到本机运行态，拷贝全部运行时文件（含新增模块与 `build_meta.lua`）至 `%LOCALAPPDATA%\KogyokuBox\plugins\pets\live\runtime\mods\<mod_id>\`。
