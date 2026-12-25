# A3 维表初始化设计说明与验收手册

> 对应文件：`sql/00_ddl/07_init_dim_date.sql`、`sql/00_ddl/08_init_dim_carrier_and_mapping.sql`、`scripts/init_dim_store.py`

## 1. 四张维表的初始化逻辑

### 1.1 `dim_date`（MySQL 8.0 递归 CTE）
- 使用 `WITH RECURSIVE` 从 `2023-01-01` 递增到 `2030-12-31`，一次生成 **2,922** 行日历数据。
- **必配参数**：MySQL 8.0 默认 `cte_max_recursion_depth = 1000`，必须先调高当前会话上限至 `5000`。
- **星期口径**：`WEEKDAY(dt) + 1` 严格对应 `1=周一..7=周日`，`>= 5` 为周末；`10/11/12` 月标为旺季 `is_peak_season = 1`。
- **幂等性**：使用 `INSERT IGNORE`，重复执行不报错、不翻倍。

### 1.2 `dim_carrier_channel`（8 家物流商分级）
- `mingzhi`（铭志）与 `lezhong`（乐众）的 `ingest_tier = 'api'`，进入日常自动化调度 DAG 并行采集。
- 其余 6 家非 API 物流商（天拓、扬程、明日之星、飞梦、环越、AGL）标为 `legacy`，通过 23 列台账导入器单向接入。

### 1.3 `dim_carrier_event_mapping`（6 阶段归一化与优先级）
- 收录铭志 28 个精确码 + 乐众 13 个精确码 + 通用中文关键词防线（`carrier_code = '*'`），合计 **75 条规则**（与 `08_init_dim_carrier_and_mapping.sql` 保持一致）。
- **优先级梯度**：`10` 四大里程碑 → `20` 真异常（晚开/晚到/改约/换船/查验）→ `30` 正常中转 → `40` TA 关键词防线 → `50~70` 通用关键词。
- **`TA` 防线**：`TA`（精确码，优先级 30）与 `铁路已到达`（关键词，优先级 40）强制归入 `IN_TRANSIT_SUB`，严禁映射为 `DELIVERED`。

### 1.4 `dim_store`（环境变量脱敏隔离）
- 店铺名含公司品牌，不能写死进 Git 里的 `.sql` 文件。
- 通过 `scripts/init_dim_store.py` 读取本地 `.env` 的 `STORE_BRAND_PREFIX`：公开仓库 `.env.example` 默认为 `DemoBrand`，本机 `.env` 填真实品牌名。

## 2. 执行前人工复核（1 条 SQL 核对 28 码真实含义）

在 DBeaver 中跑下面这条 SQL，对照 `08_init_dim_carrier_and_mapping.sql` 核实低频码（`CBR/SOCS/COV/DIC/DIN`）的真实中文含义，若有偏差直接微调那几行的 `std_stage` 即可：

```sql
SELECT track_code, GROUP_CONCAT(DISTINCT track_name SEPARATOR ' / ') AS names, COUNT(*) AS cnt
FROM fba_tracking.dwd_fba_tracking_detail
GROUP BY track_code
ORDER BY cnt DESC;
```

## 3. 执行步骤与验收 SQL

1. 在本地 `.env` 末尾新增一行：`STORE_BRAND_PREFIX=你的真实品牌名`（`.env.example` 同步加上 `STORE_BRAND_PREFIX=DemoBrand`）。
2. DBeaver 依次执行 `07_init_dim_date.sql` 与 `08_init_dim_carrier_and_mapping.sql`。
3. 终端激活 `fba_dw` 环境执行：`python scripts/init_dim_store.py`。
4. 执行验收 SQL：

```sql
SELECT 'dim_date' AS tbl, COUNT(*) AS cnt FROM fba_dw.dim_date
UNION ALL
SELECT 'dim_store', COUNT(*) FROM fba_dw.dim_store
UNION ALL
SELECT 'dim_carrier_channel', COUNT(*) FROM fba_dw.dim_carrier_channel
UNION ALL
SELECT 'dim_carrier_event_mapping', COUNT(*) FROM fba_dw.dim_carrier_event_mapping;

-- TA 红线专项验收（必须返回 IN_TRANSIT_SUB，is_milestone = 0）
SELECT carrier_code, match_type, raw_pattern, std_stage, is_milestone, priority
FROM fba_dw.dim_carrier_event_mapping
WHERE raw_pattern IN ('TA', '铁路已到达');
```

**预期结果**：`dim_date = 2922`，`dim_store = 4`，`dim_carrier_channel = 8`（2 家 `api` + 6 家 `legacy`），`dim_carrier_event_mapping = 75`；且 `TA` 与 `铁路已到达` 均指向 `IN_TRANSIT_SUB`。
