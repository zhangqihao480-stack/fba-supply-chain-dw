# 跨境电商供应链数仓——A2 物理建表 DDL 设计逻辑与复习手册

> **所属阶段**：`A2`（物理建模与建库阶段）
> **目标数据库**：MySQL 8.0（独立隔离库 `fba_dw`，共 19 张物理表）
> **用途**：拆解 6 份 DDL 脚本的建表思路、底层规范及对旧系统痛点的修复逻辑，供日常维护与面试复习使用。

---

## 一、写这 19 张表通用的 4 条底层逻辑

看每一份 `.sql` 文件前，先记住这 4 个反复出现的写法，它们全部对应真实生产与面试高频考点：

1. **用 `PRIMARY KEY` / `UNIQUE KEY` 锁死“粒度”与“幂等”**
   * 建数仓表第一件事是明确**“一行数据代表什么”（粒度）**。例如货件宽表 1 行 = 1 票货，主键是 `order_num`；轨迹明细表 1 行 = 1 条轨迹事件，唯一键是 `(order_num, carrier_code, track_code, event_time)`。
   * **修复旧痛点**：旧代码靠 Python 逐行 `SELECT 1` 判重，效率低且易漏。把唯一键建在数据库层，后续 SQL 直接用 `INSERT IGNORE` 或 `ON DUPLICATE KEY UPDATE`，一天刷新多次也不会产生重复脏数据。

2. **普通 `KEY` 只建在高频 `WHERE` 或 `JOIN` 列上**
   * 索引不是越多越好（索引会拖慢写入），而是精准服务下游查询。例如：`dws_shipment_current` 常按状态和物流商筛选在途铭志件，建 `idx_status_carrier`；FineBI 常按出货日期、国家渠道切片，建 `idx_aw_date` 与 `idx_country_channel`。

3. **字段类型严格对齐业务语义**
   * **日期/时间**：一律用真 `DATE` / `DATETIME`，彻底废弃旧库 `VARCHAR(20)` 混存 `/` 与 `-` 字符串的做法，确保排序和 `DATEDIFF` 准确。
   * **金额/重量/箱数**：一律用 `DECIMAL`（定点数），不用 `FLOAT`（避免浮点数精度尾数误差）。
   * **多变上游结构**：ODS 层用 `JSON` 承接原始物流报文与二期 82 列 Listing，防止上游增删列导致入库脚本崩溃。

4. **统一排序规则 + 拒绝物理外键（`FOREIGN KEY`）**
   * **统一排序规则**：全库强制 `utf8mb4` / `utf8mb4_unicode_ci`，根除旧库 `shipment_items`（`0900_ai_ci`）与主表排序规则打架、代码被迫到处硬写 `COLLATE` 的历史债。
   * **不建物理外键（数仓铁律）**：ER 图里的连线是逻辑关联，物理表不加 `FOREIGN KEY`。原因是物理外键会拖慢批量写入、引发补数锁表，且上游出现新货件尚未写入维表时会直接报错卡死整条管道。

---

## 二、逐份拆解 6 个 DDL 文件的设计意图

### 1. `01_dim_tables.sql`（DIM 公共维度层 · 5 张表）
维度表解决的是**“按什么角度切数据”**以及**“把代码里写死的字典搬进数据库”**。

| 表名 | 设计意图与解决的问题 |
|---|---|
| `dim_date` | 存 2023–2030 每日日历属性（年/季/月/周/周末/跨境旺季）。FineBI 关联后可直接拖出“旺季 vs 淡季时效对比”，无需手写日期函数。 |
| `dim_store` | 收口旧代码 `main.py` 中硬编码的 4 个店铺字典，统一站点与国家映射。 |
| `dim_sku` | **跨业务域总线插座**。以 `(store_id, msku)` 为唯一键；一期承接旧产品档案，二期接入 Listing 日快照、库存和广告数据时直接挂载，老表结构零改动。 |
| `dim_carrier_channel` | 统一管理 8 家物流商与渠道。`ingest_tier` 区分 `api`（铭志）与 `legacy`（7 家历史物流商）；`sla_target_days` 为空时按口径回退渠道历史 P75。 |
| `dim_carrier_event_mapping` | **核心面试亮点**。将写死在 Python 的状态字典升级为配置维表：`match_type` 支持精确码（`exact_code`）和中文关键词（`keyword`）；`std_stage` 统一映射为 6 阶段（4 里程碑 + `IN_TRANSIT_SUB` 正常中转 + `EXCEPTION` 真异常）；`priority` 控制匹配优先级（先具体物流商，后 `*` 兜底）；严禁将 `TA`（铁路到达）映射为 `DELIVERED`。 |

### 2. `02_ods_tables.sql`（ODS 贴源原始层 · 3 张表）
ODS 的铁律是**“原汁原味、尽量不做清洗、保留现场”**。清洗规则写错时，直接从 ODS 重跑 DWD SQL 即可恢复，无需重调接口或重找 Excel。

| 表名 | 设计意图与解决的问题 |
|---|---|
| `ods_logistics_track_raw` | `raw_payload (JSON)` 存原始报文；`payload_hash (CHAR(32))` 存 MD5。一天刷新多次时，MD5 未变直接跳过写入，既省空间又保留完整变更史。 |
| `ods_shipment_batch_excel` | 数量、箱数故意全用 `VARCHAR(32)`（如 `boxes_raw`、`short_box_raw`），原样吞下 Excel 里的分数（如 `1/2`）、空格或脏字符，防止一行脏数据干崩整个文件导入；用 `(source_file, sheet_name, row_no)` 保证重导幂等。 |
| `ods_listing_snapshot_excel` | 二期预留表。以 `(snapshot_date, store_name, msku)` 为唯一键 + `raw_row_json` 承接 82 列 Listing，实现按日覆写快照。 |

### 3. `03_dwd_tables.sql`（DWD 清洗明细层 · 3 张表）
DWD 的核心是**“清洗规范化，且机器采集与人工修改彻底分家”**。

| 表名 | 设计意图与解决的问题 |
|---|---|
| `dwd_logistics_track_event` | 从 ODS JSON 展开为“1 行 = 1 条轨迹事件”，清洗描述开头的 `"None"` 脏字符，关联映射表得出 `std_stage`（未命中标 `UNMAPPED` 交 DQ 报警）。 |
| `dwd_shipment_item_detail` | 补齐旧库缺失的正式 DDL；将分数箱数洗成 `DECIMAL(10,2)`，算出 `planned_boxes`、`short_box`、`actual_boxes` 与 `short_qty`（少发件数），补全原代码漏读的 `shipped_qty`。 |
| `dwd_shipment_manual_ext` | **解决数据覆盖打架的灵魂表**。彻底替代旧系统晦涩的 `excel_synced` 脏标记：自动轨迹只写轨迹表，人工在 Streamlit 改状态、填费用、改送达日只写本表。补齐实测 23 列台账全部财务/备注字段，并保留 `manual_aw/dep/arr_date` 与 `legacy_total_cost` 兜底 7 家历史物流商的 421 票数据，确保迁移零丢数。 |

### 4. `04_dws_tables.sql`（DWS 主题宽表层 · 2 张表）
DWS 的职责是**“合表 + 预计算”**，将拆开的 DWD 拼成业务最顺手的大宽表。

| 表名 | 设计意图与解决的问题 |
|---|---|
| `dws_shipment_current` | 典型的**累积快照事实表**（1 票货 1 行）。合并自动轨迹、人工修正（人工状态优先、支持 `上架 <-> 在途` 双向回退）与装箱少发汇总；预计算 4 段耗时、总费用、公斤单价，以及 `is_terminal`、`has_exception_event`、`has_item_detail` 三个布尔标记。 |
| `dws_batch_summary` | 按 `source_file`（批次文件）汇总每批货的上架进度、少发箱数率、总运费与完结状态，直供看板三。 |

### 5. `05_ads_tables.sql`（ADS 应用集市层 · 3 张表）
ADS 是面向 FineBI 的“成品菜”，保证看板拖图表时秒出结果、口径一致。

| 表名 | 设计意图与解决的问题 |
|---|---|
| `ads_logistics_sla_baseline` | 将原 `predictor.py` 中“现算现丢”的三级基线（仓库/渠道/国家，MAD 去极值 + 指数衰减 P50/P75）持久化落表，支持按 `calc_date` 历史回溯。 |
| `ads_carrier_cost_sla_monthly` | 按 `月 + 国家 + 物流商 + 渠道` 预聚合准点率、真异常率、有效计费票数与**加权公斤单价**（`SUM(总费用)/SUM(总重量)`），用于月度考核与谈判。 |
| `ads_shipment_anomaly_monitor` | 按 `snapshot_date` 诊断所有在途货件的停留天数、匹配基线 P50、是否超标滞留、预测 ETA 与置信度；日内多更时按当天先删后插。 |

### 6. `06_meta_tables.sql`（META 治理与审计层 · 3 张表）
“个人脚本”与“企业级数仓”的分水岭。

| 表名 | 设计意图与解决的问题 |
|---|---|
| `meta_etl_job_log` | 精细记录每个调度步骤的耗时、影响行数与报错堆栈，替代旧库粗糙的 `dws_sync_log`。 |
| `meta_dq_check_log` | 记录每次自动化数据质量校验结果，并将异常货件号抽样存成 JSON（`sample_keys`），供 Streamlit 标红告警。 |
| `sys_audit_log` | 5 人团队暂不设登录门槛，但任何人在 Streamlit 修改状态或费用时，都会将 `before_json`、`after_json` 与操作人记入本表，完整留痕。 |

---

## 三、建表前 Review 清单与验收 SQL

### 1. 执行前人工确认 3 件事
1. **轨迹去重键**：`dwd_logistics_track_event` 唯一键为 `(order_num, carrier_code, track_code, event_time)`，确认铭志轨迹不会出现“同票、同秒、同码、不同描述”的极端情况。
2. **箱数小数精度**：`dwd_shipment_item_detail` 中箱数采用 `DECIMAL(10,2)` 以承接分数（如 `1/2` -> `0.50`），确认符合财务对账口径。
3. **23 列台账完整度**：核对 `dwd_shipment_manual_ext` 是否覆盖日常 `货件时效表.xlsx` A–W 全部字段。

### 2. DBeaver 建表后验收 SQL
按 `00_init_db.sql` -> `06_meta_tables.sql` 顺序执行后，运行以下查询：

```sql
SELECT table_name, table_collation, table_comment
FROM information_schema.tables
WHERE table_schema = 'fba_dw'
ORDER BY table_name;
```

**验收通过标准**：一共返回 **19 张表**，且所有表的 `table_collation` 均为 `utf8mb4_unicode_ci`。