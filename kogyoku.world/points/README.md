# kogyoku.world 采集点位全量数据

用于离线分析 / 重写采集路线。数据由游戏静态地图表提取，并用运行时导出校验。

## 文件

| 文件 | 地图 | 点位总数 | 正常点位（`placeholder=false`） | 占位点位（`init_status=1`） |
| --- | --- | ---: | ---: | ---: |
| `points-100.json` | 新芽山谷（100） | 5198 | 5122 | 76 |
| `points-101.json` | 弗利斯城邦（101） | 4192 | 4160 | 32 |
| `points-200.json` | 夏露露村（200） | 85 | 84 | 1 |
| `points-all.csv` | 三图合并（UTF-8 BOM，可直接用 Excel 打开） | 9475 | — | — |

## 数据来源与校验

- **坐标与表字段**：`D:\WindowsDev\蓝色星原数据\AzurPromiliaData\CN\tables\worldmap_{100,101,200}.json`，按 `kogyoku.world/targets.lua` 的 `gathering` 定义（`spawnerId` 集合）筛选，共 152 种采集物类型。
- **名称 / 类别 / 交互类型**：
  - 类别与 `interact` 取自 `targets.lua` 的 `gathering` 定义；
  - 名称取自运行时 `kogyoku.world` 导出的 `spawners.json`（152 个 spawner 全部有中文名，无兜底名称）。
- **运行时校验（仅弗利斯城邦 101）**：
  - 运行时 `state/kogyoku.world/points-101.json` 通过游戏 `GetObjectsIdByType(EWorldObjectType=12)` 导出 4163 个资源对象，坐标与静态表逐点比对 0 差异（3 位小数内完全一致）。
  - 其中 4161 个属于上表采集物集合（`in_runtime=true`）；另外 2 个对象的 spawnerId（40362、11609）不在 `targets.gather_spawners()` 映射内，且 `active=false`、无名称，未计入本表。
  - 静态表比运行时多 31 个点（全部 `init_status=1`、`in_runtime=false`）；表内 `init_status=1` 的 32 个点有 1 个（id 1900060）在运行时集合内但 `active=false`。因此 `placeholder=true` 的点大概率不会被正常采集，重写路线时建议过滤。
  - 新芽山谷（100）与夏露露村（200）暂未做运行时导出校验；游戏切到对应地图时 `kogyoku.world` 会自动导出实时点位到 `live/runtime/state/kogyoku.world/points-<map>.json`。

## 字段说明

```json
{
  "id": 400404,              // 对象实例 ID
  "spawner": 10570,          // spawnerId（对应采集物类型）
  "name": "坚岩",            // 物资中文名
  "category": "gather_mining", // gather_items / gather_trees / gather_mining / gather_attack / gather_shrubs
  "interact": 67,            // 交互类型：63 普通采集，67 砍伐/矿镐，84/85 特殊采集，320 矿镐，8002 元素采集物
  "x": -51.750,              // 游戏世界坐标（米）
  "y": 235.277,              // 高度
  "z": 529.380,
  "area": 101001,            // worldAreaIds 第一个区域 ID（无区域为 null）
  "world_area": "101001",    // 表原始 worldAreaIds 字符串
  "scale": 1.2,              // 静态表缩放（0 表示使用默认缩放，不代表无效）
  "init_status": 0,          // 静态表 initStatus
  "initial_complete_state": 0,
  "appear_cond": "",         // 表 appearCond（空为无条件）
  "placeholder": false,      // init_status != 0 的占位/未激活点标记
  "in_runtime": true         // 仅 points-101.json：是否出现在运行时 GetObjectsIdByType(12) 导出中
}
```

## 备注

- 实时状态（已采冷却 `cooled`、`unreachable`、`state/complete`、`has_unit` 等）只在运行时导出的 `live/runtime/state/kogyoku.world/points-<map>.json` 中，本目录文件是静态点位清单。
- `points-<map>.json` 按 `id` 升序排列，每条记录单行；文件均为 UTF-8 无 BOM 的紧凑 JSON。
