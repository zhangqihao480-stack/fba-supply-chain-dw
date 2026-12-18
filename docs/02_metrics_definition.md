# 跨境电商供应链数仓——规范指标体系（OneData 口径词典）

> **所属阶段**：`A0-2`（设计层核心交付物）
> **适用范围**：`fba_dw` 数仓 `DWS / ADS` 层 SQL 开发、FineBI 6.0 看板建模、业务口径统一
> **更新机制**：支持日更定时 + 日内多次刷新（T+0 微批），所有派生指标均按统一限定词计算，杜绝口径打架。

---

## 1. 业务限定与口径词典（Modifiers）

所有原子指标与派生指标的分子/分母过滤条件，必须严格引用以下 6 条统一限定：

| 限定编码 | 限定名称 | 精确业务口径（对应 SQL 逻辑） |
|---|---|---|
| `MOD_TERMINAL` | 终态货件 | `latest_status IN ('上架', '索赔成功', '已送达')`；人工状态（含 `在途`）优先级高于自动轨迹，允许 `上架 ↔ 在途` 双向回退 |
| `MOD_IN_TRANSIT` | 在途货件 | 非终态货件（`is_terminal = 0`） |
| `MOD_VALID_COST` | 有效计费货件 | `weight_kg > 0 AND total_cost > 0`（剔除历史 318 票未录费用的货件，防止拉低均价） |
| `MOD_HAS_DETAIL` | 有批次明细货件 | `has_item_detail = 1`（当前覆盖 220/663 票，批次与少发类比率指标必须显式限定此分母） |
| `MOD_TRUE_EXC` | 轨迹真异常货件 | DWD 轨迹中出现过 `std_stage = 'EXCEPTION'`（仅含查验、晚开、晚到、换船、改约；`TA` 铁路到达归入正常中转 `IN_TRANSIT_SUB`，严禁误判） |
| `MOD_STALLED` | 超标滞留货件 | 在途货件当前阶段停留天数 `stalled_days > baseline_p50 * 1.5` 且 `stalled_days > 5` |

---

## 2. 一期原子指标（Atomic Metrics）

原子指标是不可再拆的基础事实度量，全部沉淀在 `DWD` / `DWS` 层：

| 指标编码 | 中文名称 | 单位 | 来源表 | 计算口径 |
|---|---|---|---|---|
| `ship_cnt` | 货件票数 | 票 | `dws_shipment_current` | `COUNT(DISTINCT order_num)` |
| `ship_to_dep_days` | 出货至开船耗时 | 天 | `dws_shipment_current` | `DATEDIFF(dep_date, aw_date)`（剔除 `<= 0` 或 `> 90` 的脏值） |
| `dep_to_arr_days` | 开船至到港耗时 | 天 | `dws_shipment_current` | `DATEDIFF(arr_date, dep_date)`（剔除 `<= 0` 或 `> 90` 的脏值） |
| `arr_to_del_days` | 到港至送达耗时 | 天 | `dws_shipment_current` | `DATEDIFF(del_date, arr_date)`（剔除 `<= 0` 或 `> 90` 的脏值） |
| `total_transit_days` | 全程签收耗时 | 天 | `dws_shipment_current` | `DATEDIFF(del_date, aw_date)`（仅终态且双日期非空） |
| `billable_weight` | 计费总重量 | kg | `dws_shipment_current` | `SUM(weight_kg)` |
| `headhaul_cost` | 头程总费用 | 元 | `dws_shipment_current` | 有拆项时 `COALESCE(only_freight, weight_kg * unit_price, 0) + COALESCE(misc_fee, 0) + COALESCE(customs_fee, 0) + COALESCE(warehouse_fee, 0)`；无拆项历史件回退 `legacy_total_cost` |
| `planned_boxes` | 计划发货箱数 | 箱 | `dwd_shipment_item_detail` | `SUM(planned_boxes)`（支持原表分数 `a/b` 清洗） |
| `short_boxes` | 少发箱数 | 箱 | `dwd_shipment_item_detail` | `SUM(short_box)` |
| `short_qty` | 少发件数 | 件 | `dwd_shipment_item_detail` | `SUM(ROUND(short_box * pieces_per_box))` |

---

## 3. 一期派生与复合指标（直供 FineBI 三大看板）

按 FineBI 看板归组，全部沉淀至 `ADS` 层表供只读账号 `finebi_ro` 直连：

| 归属看板 | 指标编码 | 中文名称 | 统计维度 | 计算公式与数分设计要点 |
|---|---|---|---|---|
| **看板① 履约监控** | `in_transit_cnt` | 当前在途票数 | 国家 / 仓库 / 渠道 | `ship_cnt` + `MOD_IN_TRANSIT` |
| **看板① 履约监控** | `stalled_cnt` / `stalled_rate` | 超标滞留票数 / 滞留率 | 国家 / 物流商 / 渠道 | `COUNT(MOD_STALLED)`；比率 = `stalled_cnt / NULLIF(in_transit_cnt, 0)` |
| **看板① 履约监控** | `predicted_eta` | 预测送达日 | 单票货件 | 按 **仓库 → 渠道 → 国家** 三级降级匹配基线 `P50` 推算；到港段样本 `>= 5` 置信度 `medium`，开船段 `>= 3` 置信度 `high`，其余 `low` |
| **看板② 时效与成本** | `sla_p50` / `sla_p75` | 渠道 P50 / P75 时效基线 | 国家 / 渠道 / 仓库 | 历史样本经 **MAD 去极值** + **指数时间衰减（$\exp(-0.4 \times \text{月数})$）** 算加权分位数，落表 `ads_logistics_sla_baseline` |
| **看板② 时效与成本** | `on_time_rate` | 渠道准点率 | 月 / 物流商 / 渠道 | `COUNT(total_transit_days <= sla_target_days) / NULLIF(COUNT(终态有签收日), 0)`；`sla_target_days` 未人工设定时默认取该渠道历史 `P75` |
| **看板② 时效与成本** | `exception_event_rate` | 轨迹异常率（查验/延误） | 月 / 物流商 / 渠道 | `COUNT(MOD_TRUE_EXC) / NULLIF(ship_cnt, 0)`（可进一步下钻查验率、船司换船率） |
| **看板② 时效与成本** | `weighted_cost_per_kg` | 加权公斤单价 | 月 / 国家 / 物流商 / 渠道 | `SUM(headhaul_cost) / NULLIF(SUM(billable_weight), 0)`（限定 `MOD_VALID_COST`；严禁用 `AVG(cost_per_kg)` 避免小票权重失真） |
| **看板③ 批次与少发** | `item_coverage_rate` | 批次明细覆盖率 | 整体 / 国家 / 年份 | `COUNT(MOD_HAS_DETAIL) / NULLIF(ship_cnt, 0)`（显式披露覆盖口径，防止误读） |
| **看板③ 批次与少发** | `short_box_rate` | 批次少发箱数率 | 批次 / 物流商 / 仓库 | `SUM(short_boxes) / NULLIF(SUM(planned_boxes), 0)`（限定 `MOD_HAS_DETAIL`） |
| **看板③ 批次与少发** | `batch_complete_rate` | 批次上架完结率 | 批次 (`source_file`) | `COUNT(MOD_TERMINAL) / NULLIF(ship_cnt, 0)`（单批次达到 100% 记 `is_completed = 1`） |

---

## 4. 二期扩展指标预留（不占一期工期）

未来接入领星 82 列 `Listing` 日快照后，直接复用 `dim_date + dim_store + dim_sku` 挂载，零改动扩展以下 3 个核心联动指标：

* **`weighted_daily_avg`（修复版加权日均销量）**：严格按 `7d / 14d / 30d` 配置权重加权，彻底修掉旧代码 `avg_14d > 0` 直接短路绕过权重的 Bug。
* **`stock_dos`（库存可售天数）与动态补货量**：`(sellable + transfer + in_transit - short_qty) / weighted_daily_avg`，将一期落表的**真实渠道 P75 时效**直接喂入补货周期替代写死的 `lead_time_days = 35`。
* **`sku_tacos`（广告费占比）**：利用 Listing 自带 `7/14/30日广告费 / 销售额`，与 `stock_dos` 交叉定位“快断货却仍在高烧广告费”的异常 SKU。