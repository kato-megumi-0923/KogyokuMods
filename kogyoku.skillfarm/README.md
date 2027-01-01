# 奇波技能挂机 (`kogyoku.skillfarm`)

> **⚠️ 注意：本模组尚未经过测试，功能与稳定性均无保证，出现问题概不负责。使用产生的一切后果由使用者自行承担；如担心风险请勿安装或启用。**

只刷奇波图鉴主动技能任务的外置模组：读取图鉴中未完成的主动技能任务（< 50 次）与小屋闲置奇波，编排 3 槽位工作流，自动释放奇波技能直到完成 50 次任务。

移植自 Cabbird 的 `KiboSkillAuto`（奇波技能图鉴自动机），只保留刷技能核心，**不包含**自动捕捉、自动进化、手孵提示、图鉴缺口/获取途径、星结卡选择等附加功能。

## 功能

- **日常委托（银光闪闪 Lv1）**：按「换宠 - 进本 - 放 3 技能 - 退本」循环；会临时替换大世界队伍奇波
- **日渡尘影（塑流圜影Ⅰ，高速重开）**：独立编队、不改大世界队伍，按「进本 - 激活战斗 - 放 3 技能 - 重开」循环；需主线解锁
- 读取图鉴 `L_CatalogStore.data.petCatalog` 中条件 `13081` 的主动技能任务，按图鉴编号排序排班
- 读取 `L_PetStore:getPetList()` 小屋库存，默认排除打工/派遣中的奇波
- 自动切人并确认奇波技能进入冷却，支持连续无增长熔断
- 动作按钮：开始 / 停止 / 刷新排班
- 与 `kogyoku.capture`、`kogyoku.world`、`kogyoku.gather`、`kogyoku.teleport` 共用 `__kogyoku_runner_lock` 运行锁，互不抢角色

## 安装与使用

1. 在小玉工具箱「设置 → 插件 → 本地安装」导入 `dist/kogyoku.skillfarm-<版本>.zip`
2. 进入大世界后按需启用模组
3. 在模组配置页选择刷取方案，点击「开始刷奇波技能」
4. 可随时点击「停止」；停用模组或退出游戏也会自动停止并释放运行锁

## 配置

| 配置项 | 默认 | 说明 |
|---|---|---|
| 刷取方案 `farm_mode` | `daily` | `daily` 日常委托 / `abyss` 日渡尘影 |
| 排除打工/派遣 `exclude_working` | `true` | 只使用闲置奇波排队 |
| 允许同种奇波 `allow_duplicate_species` | `true` | 保留原插件配置项 |
| 目标副本关键词 `dungeon_keyword` | `银光闪闪` | 日常委托检索用 |
| 进本模式 `enter_mode` | `auto` | auto / multi / campaign / entrust，异常时手动指定 |
| 手动 dungeonId `dungeon_id_override` | `0` | 0 为自动检索 |
| 换宠间隔 `swap_delay` | `0.35` | 秒 |
| 进本等待 `enter_wait` | `0.80` | 秒 |
| 放技能停顿 `cast_delay` | `0.15` | 秒 |
| 退本等待 `exit_wait` | `1.00` | 秒 |
| 熔断轮数 `stall_limit` | `3` | 连续无增长自动停止 |

## 安全约定

- 默认关闭（`enabled=false`），只在用户点击「开始」后运行
- 仅使用游戏自身的配置表、编队接口、进本/退本请求与 `firePetSkill` 接口，不修改伤害/属性/存档
- 启动前获取共享运行锁，被其他模组占用时拒绝启动；停止、停用模组或异常时自动释放
- 停止后不保留任何 Hook、光环或血量锁

## 打包

```powershell
.\build.ps1
```

会校验 Lua 语法、`config.ui.json`、内嵌 `game_bridge.lua` 脚本与 `test.lua` 行为测试，输出 `../dist/kogyoku.skillfarm-<版本>.zip`。
