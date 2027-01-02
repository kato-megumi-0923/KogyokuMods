# KogyokuMods

《蓝色星原：旅谣》小玉工具箱（KogyokuBox）外置模组源码与打包仓库。

> 本仓库为个人自用模组集合，非官方发布物，与游戏官方及小玉工具箱团队无关。使用前请自行评估风险。

## 模组一览

| 模组 ID | 名称 | 当前版本 | 说明 |
|---|---|---|---|
| `kogyoku.capture` | 奇波刷怪星结 | 0.2.28 | 多选巡回（特殊奇波 / 珍稀首领 / 幻兽 / 补图鉴 / 指定奇波）、单/双图一键刷怪（原生刷新时间与持久化点位冷却表、防多余切图与免白传）、刷首领自动切最高世界等级、工作奇波专抓、纯闪光自定义用卡与缺卡就地停手提醒、常驻残血锁与 Alt+右键快捷击杀。 |
| `kogyoku.world` | 大世界探索采集 | 1.1.4 | 收蛋（含产蛋窝）、开箱（紫箱/全箱）、按物资精准采集（多选组合 / 跨图轮采）、大世界探索、进战安全脱战与可选极速清怪、精选标记与 Alt+左键传送。 |
| `kogyoku.damage` | 倍攻 | 0.1.1 | 按倍率重放本机玩家造成的伤害，仅放大自己打出的伤害（依赖宿主 `damage_apply` / `damage_status` 接口）。 |
| `kogyoku.skillfarm` | 奇波技能挂机 | 0.1.0 | 只刷奇波图鉴主动技能任务：读取图鉴与小屋闲置奇波，编排 3 槽排班，支持日常委托与日渡尘影两套方案。 |

## 重要说明

- **`kogyoku.skillfarm`（奇波技能挂机）尚未经过测试**，功能与稳定性均无保证，使用所产生的一切后果（包括但不限于账号风险、任务失败、游戏异常等）**概不负责**。如担心风险，请不要安装或启用该模组。
- 其余模组亦为个人自用工具，按现状提供，不提供任何明示或暗示的担保，使用风险自负。
- 所有模组默认 `enabled=false`，需在小玉工具箱中手动启用；停用模组或离开大世界时会自动停止并清理运行状态（残血锁、在途星结等）。

## 安装

将 `dist/` 下对应的 ZIP 包拖入小玉工具箱 **插件 → 导入模组…**（支持多选 `.zip` 或直接导入合集包一键安装 / 升级）：

- `dist/kogyoku.world-suite-<capture版本>-<world版本>.zip`：`kogyoku.capture` + `kogyoku.world` 合集包，一次原子安装 / 升级两套协同模组。
- `dist/kogyoku.damage-<版本>.zip`：倍攻。
- `dist/kogyoku.skillfarm-<版本>.zip`：奇波技能挂机（**未测试**）。

## 目录结构

```
KogyokuMods/
├─ build_bundle.ps1        # 打包 capture + world 合集 ZIP
├─ dist/                   # 可直接导入的 ZIP 产物
├─ kogyoku.capture/        # 奇波刷怪星结（源码 + 离线测试 + build.ps1）
├─ kogyoku.world/          # 大世界探索采集
├─ kogyoku.damage/         # 倍攻
└─ kogyoku.skillfarm/      # 奇波技能挂机（未测试）
```

每个模组目录包含：

- `mod.ini`：模组元信息（id / 名称 / 版本 / 入口 / 描述）
- `config.ui.json`：小玉工具箱配置界面定义
- `main.lua` 及若干功能模块 Lua 文件
- `test*.lua`：离线行为测试（不参与打包）
- `build.ps1`：语法校验、`config.ui.json` 校验、生成 `build_meta.lua` 并打包到 `dist/`
- `build_meta.lua`：构建脚本自动生成的内部版本号（`版本+sha8`），请勿手动编辑

## 构建与测试

需要本机存在小玉工具箱的 `luac`（`小玉工具箱\runtime\azurlua\build\luac.exe`）用于 Lua 语法校验。

```powershell
# 单独构建某个模组
cd kogyoku.capture ; .\build.ps1

# 一键构建 capture + world 合集包（会自动清理散装单包）
.\build_bundle.ps1
```

离线行为测试可用 Lua 5.4 解释器运行对应模组目录下的全部 `test*.lua`。

## 免责声明

本仓库内容仅供学习交流与个人自用，请勿用于商业用途或任何违反游戏用户协议的行为。使用任何模组均可能导致账号受到限制或封禁，由此产生的一切风险与后果由使用者自行承担。
