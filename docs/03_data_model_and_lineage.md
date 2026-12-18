# 跨境电商供应链数仓——逻辑模型、命名规范与表级血缘

> **所属阶段**：`A0-3`（设计层收官交付物）
> **用途**：规范全仓命名、声明事实表类型、提供 `dbdiagram.io` 星型 ER 图源码及完整表级血缘，审定后即可正式进入 `A2` 物理建表。

---

## 1. 数仓统一命名规范

| 对象 | 规范格式 | 示例 | 硬性约束 |
|---|---|---|---|
| 数据库 | 业务缩写 + `_dw` | `fba_dw` | 全库统一 `utf8mb4` / `utf8mb4_unicode_ci` |
| 分层表前缀 | `{layer}_{entity}` | `dim_sku`、`ods_logistics_track_raw`、`dwd_logistics_track_event`、`dws_shipment_current`、`ads_carrier_cost_sla_monthly`、`meta_dq_check_log`、`sys_audit_log` | 全小写蛇形命名，严禁拼音与大小写混用 |
| 视图前缀 | `v_{layer}_{purpose}` | `v_ads_export_shipment_ledger` | 只读出口视图统一 `v_` 开头 |
| 索引命名 | `uk_{cols}` / `idx_{cols}` | `uk_order_sku`、`idx_aw_date` | 唯一键 `uk_`，普通索引 `idx_` |
| 字段类型 | 日期 `DATE` / 时间 `DATETIME` / 金额 `DECIMAL(12,2)` / 重量单价 `DECIMAL(10,2)` / 布尔 `TINYINT(1)` | `aw_date`、`total_cost`、`is_terminal` | **严禁用 `VARCHAR` 存日期** |

---

## 2. 事实表类型与星型模型声明

| 层级 | 表名 | 模型类型 | 粒度（主键/唯一键） | 更新策略（支持日内多更） |
|---|---|---|---|---|
| **DIM** | `dim_date` | 时间维表 | `date_id` | 一次性初始化（2023–2030） |
| **DIM** | `dim_store` | 业务维表 | `store_id` / `uk(store_code)` | 低频维护 |
| **DIM** | `dim_sku` | 一致性总线维表 | `sku_id` / `uk(store_id, msku)` | 增量 Upsert |
| **DIM** | `dim_carrier_channel` | 业务维表 | `uk(carrier_code, channel_name)` | 低频维护（初始 8 家） |
| **DIM** | `dim_carrier_event_mapping` | 规则映射维表 | `uk(carrier_code, match_type, raw_pattern)` | 规则配置（初始 28 码，TA 禁映送达） |
| **DWD** | `dwd_logistics_track_event` | **事务事实表** | `uk(order_num, carrier_code, track_code, event_time)` | `INSERT IGNORE` 幂等追加 |
| **DWD** | `dwd_shipment_item_detail` | **事务事实表** | `uk(order_num, sku)` | 按批次 Upsert |
| **DWD** | `dwd_shipment_manual_ext` | 人工修正真源表 | `order_num` | Streamlit 事务写 + 审计日志 |
| **DWS** | `dws_shipment_current` | **累积快照事实表** | `order_num` | 全量/增量 Upsert（人工状态优先） |
| **DWS** | `dws_batch_summary` | 周期/主题汇总表 | `source_file` | 重算 Upsert |
| **ADS** | `ads_logistics_sla_baseline` | 统计基线集市表 | `uk(calc_date, level, country, channel, wh, metric)` | 按 `biz_date` 先删后插 |
| **ADS** | `ads_carrier_cost_sla_monthly` | 月度评分卡集市表 | `(stat_month, country, carrier, channel)` | 全量重算 Upsert |
| **ADS** | `ads_shipment_anomaly_monitor` | **日快照监控集市表** | `(snapshot_date, order_num)` | 按 `biz_date` 先删后插 |

---

## 3. 星型 ER 模型代码（直接粘贴至 `dbdiagram.io` 出图）

**操作方法**：打开 [https://dbdiagram.io/d](https://dbdiagram.io/d)，清空左侧默认代码，把下面整段 DBML 粘贴进去即可自动生成带分层配色的 ER 图；导出为 PNG 存入 `docs/diagrams/02_er_star_schema.png`。

```dbml
// ==================== DIM 公共维度层 ====================
Table dim_date [headercolor: #2E7D32] {
  date_id date [pk]
  year_num smallint
  quarter_num tinyint
  month_num tinyint
  month_str char(7)
  is_peak_season tinyint
}

Table dim_store [headercolor: #2E7D32] {
  store_id int [pk, increment]
  store_code varchar(50) [unique]
  store_name varchar(50)
  country_code varchar(10)
  country_name varchar(32)
}

Table dim_sku [headercolor: #2E7D32] {
  sku_id int [pk, increment]
  store_id int [ref: > dim_store.store_id]
  msku varchar(80)
  asin varchar(20)
  owner varchar(50)
  status varchar(20)
  moq int
}

Table dim_carrier_channel [headercolor: #2E7D32] {
  id int [pk, increment]
  carrier_code varchar(32)
  carrier_name varchar(64)
  channel_name varchar(128)
  ingest_tier varchar(16)
  sla_target_days int
}

Table dim_carrier_event_mapping [headercolor: #2E7D32] {
  id int [pk, increment]
  carrier_code varchar(32)
  match_type varchar(16)
  raw_pattern varchar(100)
  std_stage varchar(24) [note: '6阶段, TA禁映DELIVERED']
  priority int
}

// ==================== DWD 清洗明细层 ====================
Table dwd_logistics_track_event [headercolor: #1565C0] {
  id bigint [pk, increment]
  order_num varchar(64)
  carrier_code varchar(32)
  track_code varchar(32)
  std_stage varchar(24)
  description text
  event_time datetime
}

Table dwd_shipment_item_detail [headercolor: #1565C0] {
  id bigint [pk, increment]
  order_num varchar(64)
  store_name varchar(128)
  sku varchar(128)
  declared_qty int
  pieces_per_box int
  planned_boxes decimal
  short_box decimal
  actual_boxes decimal
  short_qty int
  source_file varchar(255)
}

Table dwd_shipment_manual_ext [headercolor: #1565C0] {
  order_num varchar(64) [pk]
  warehouse_code varchar(16)
  country_name varchar(32)
  channel_name varchar(128)
  carrier_code varchar(32)
  manual_status varchar(32) [note: '支持上架<->在途双向回退']
  manual_del_date date
  amazon_eta date
  weight_kg decimal
  unit_price decimal
  only_freight decimal
  misc_fee decimal
  customs_fee decimal
  warehouse_fee decimal
  updated_by varchar(32)
}

// ==================== DWS 主题宽表层 ====================
Table dws_shipment_current [headercolor: #EF6C00] {
  order_num varchar(64) [pk]
  warehouse_code varchar(16)
  country_name varchar(32)
  channel_name varchar(128)
  carrier_code varchar(32)
  aw_date date [ref: > dim_date.date_id]
  dep_date date
  arr_date date
  del_date date
  latest_status varchar(32)
  is_terminal tinyint
  has_exception_event tinyint
  total_transit_days int
  weight_kg decimal
  total_cost decimal
  cost_per_kg decimal
  has_item_detail tinyint
  total_short_qty int
  batch_source_file varchar(255) [ref: > dws_batch_summary.source_file]
}

Table dws_batch_summary [headercolor: #EF6C00] {
  source_file varchar(255) [pk]
  shipment_count int
  shelved_count int
  total_planned_boxes decimal
  total_short_box decimal
  short_box_rate decimal
  total_cost decimal
  is_completed tinyint
}

// ==================== ADS 指标集市层 ====================
Table ads_logistics_sla_baseline [headercolor: #6A1B9A] {
  id bigint [pk, increment]
  calc_date date [ref: > dim_date.date_id]
  baseline_level varchar(16)
  country_name varchar(32)
  channel_name varchar(128)
  warehouse_code varchar(16)
  stage_metric varchar(16)
  p50_days decimal
  p75_days decimal
  sample_cnt int
}

Table ads_carrier_cost_sla_monthly [headercolor: #6A1B9A] {
  stat_month char(7) [pk]
  country_name varchar(32) [pk]
  carrier_name varchar(64) [pk]
  channel_name varchar(128) [pk]
  shipment_cnt int
  exception_cnt int
  p50_transit_days decimal
  weighted_cost_per_kg decimal
  total_short_box decimal
}

Table ads_shipment_anomaly_monitor [headercolor: #6A1B9A] {
  snapshot_date date [pk, ref: > dim_date.date_id]
  order_num varchar(64) [pk, ref: > dws_shipment_current.order_num]
  current_stage varchar(32)
  stalled_days int
  baseline_p50 decimal
  is_stalled_anomaly tinyint
  predicted_eta date
  eta_confidence varchar(16)
}

// 逻辑关联（非物理外键，避免写入锁冲突）
Ref: dwd_logistics_track_event.order_num > dws_shipment_current.order_num
Ref: dwd_shipment_item_detail.order_num > dws_shipment_current.order_num
Ref: dwd_shipment_manual_ext.order_num - dws_shipment_current.order_num
```

---

## 4. 表级数据血缘图（Data Lineage）

```mermaid
flowchart LR
    subgraph ODS
        O1[ods_logistics_track_raw]
        O2[ods_shipment_batch_excel]
    end

    subgraph DIM
        M1[dim_carrier_event_mapping]
        M2[dim_carrier_channel]
        M3[dim_date / dim_store / dim_sku]
    end

    subgraph DWD
        D1[dwd_logistics_track_event]
        D2[dwd_shipment_item_detail]
        D3[dwd_shipment_manual_ext]
    end

    subgraph DWS
        W1[dws_shipment_current]
        W2[dws_batch_summary]
    end

    subgraph ADS
        A1[ads_logistics_sla_baseline]
        A2[ads_carrier_cost_sla_monthly]
        A3[ads_shipment_anomaly_monitor]
        V1[v_ads_export_shipment_ledger]
    end

    subgraph META
        G1[meta_dq_check_log]
        G2[sys_audit_log]
    end

    O1 --> D1
    M1 -.-> D1
    O2 --> D2
    D1 & D2 & D3 --> W1
    M2 -.-> W1
    D2 & W1 --> W2
    W1 --> A1
    W1 & A1 --> A2 & A3
    W1 & D3 --> V1
    W1 & D1 & D2 & O1 -.-> G1
    D3 -.-> G2
```