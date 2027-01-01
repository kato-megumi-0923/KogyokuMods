# KogyokuMods · 开发约定与构建校验

## 1. 语言与版本控制
- 所有回复、注释、commit message 均使用**简体中文**。
- 未经用户明确要求，只做本地 `git commit`，**不要执行 `git push`**。

## 2. 单文件体积与拆分硬规矩
- 单文件尽量控制在 **500~800 行以内**，新增大模块、状态机、独立功能域时**优先建新文件**，严禁把新功能持续堆进现有巨型文件。
- **Lua 200 个顶层 `local` 硬上限防护**：任何单个 `.lua` 文件的顶层 `local` 变量/函数数量必须远低于 200（建议保持在 **< 120**），避免触发 Lua 编译期 `too many local variables` 导致游戏内加载失败。
- **重构拆分铁律**：
  - 只做**纯搬运**，严禁在拆分提交中夹带业务逻辑改写；
  - 拆分后必须保证现有单测一字不改直接跑通；
  - 严格执行 **一文件一会话一提交**。

## 3. 模组打包与测试红线
- **显式白名单同步**：`kogyoku.capture/build.ps1` 与 `kogyoku.world/build.ps1` 若使用显式 `$srcFiles` 白名单，新增任何运行时 `.lua` 文件都必须同步追加进 `$srcFiles`，避免打包 ZIP 与内部 `build_meta.lua` 哈希漏文件。
- **单测静态源码断言注意事项**：
  - `kogyoku.capture/test_diff_switch.lua` 会直接读取 `kibo_actions.lua` 原文，用正则 `local <name> = [=[...]=]` 抽取 `transit_helper_lua`、`diff_info_lua`、`diff_req_lua`、`diff_poll_lua`、`pick_transit_lua`、`transfer_map_lua` 这 6 个顶层模板变量校验，**严禁将这 6 个变量收进表或改动其声明形式**。
- **验收步骤**：
  - 修改 `kogyoku.capture` 或 `kogyoku.world` 后，先用 `D:\WindowsDev\tools\lua54\lua.exe` 跑通对应目录全部 `test*.lua`；
  - 再运行根目录 `.\build_bundle.ps1` 完成 `luac -p` 语法校验、内嵌脚本校验与合集包构建；
  - 如需同步到本机运行态，拷贝全部运行时文件（含新增模块与 `build_meta.lua`）至 `%LOCALAPPDATA%\KogyokuBox\plugins\pets\live\runtime\mods\<mod_id>\`。
