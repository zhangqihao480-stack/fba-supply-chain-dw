# FBA Supply Chain Data Warehouse (FBA 供应链数仓与物流时效监控系统)

> 基于 **MySQL 8.0 + Python 3.11 + Streamlit** 搭建的跨境电商 FBA 头程供应链数仓，将原本分散的采集脚本与双向写回 Excel 台账重构为 **6 层标准数仓（DIM / ODS / DWD / DWS / ADS / META）+ 自动化 DQ 质量门禁 + 多渠道容错编排管道**，实现多物流商轨迹归一、在途滞留主动预警与运营台账闭环管理。

---

## 1. 项目背景与业务痛点

重构前，团队日常依赖多份手工维护的 Excel 台账与零散抓取脚本，存在四大痛点：
- **数据孤岛与口径混乱**：物流轨迹、装箱少发明细、头程费用分散在不同文件和表中，跨表核算易产生 1:N 关联膨胀或口径二次扣减。
- **状态误判与口径冲突**：多物流商原始状态码不统一，曾出现铁路到达码（`TA`）被误判为送达（`DELIVERED`）的线上事故；同时早期脚本把“物流送达”直接写成业务状态，与“上架前均属在途”的实际运营口径打架。
- **被动查表、缺乏预警**：在途货件是否到港滞留或送仓久未上架只能靠人工逐票翻看，无法基于历史时效动态预测 ETA。
- **缺乏质量监控与变更审计**：缺少自动化数据质检、作业耗时日志与人工修改留痕，账务漏录、日期倒挂或误改难以及时追溯。

---

## 2. 系统架构与数据流

```mermaid
flowchart LR
    subgraph Sources[多源数据接入]
        A1[铭志 / 乐众 API<br/>多渠道增量拉取与故障隔离]
        A2[批次装箱 Excel<br/>货件序号*.xlsx]
        A3[23列货件时效表<br/>非API物流商单向导入]
        A4[运营人工补录<br/>Streamlit 防锁死修正]
    end

    subgraph ODS[ODS 贴源原始层]
        B1[ods_logistics_track_raw<br/>MD5 报文哈希去重]
        B2[ods_shipment_batch_excel<br/>文件级先删后插幂等]
    end

    subgraph DWD[DWD 清洗明细层]
        C1[dwd_logistics_track_event<br/>JSON_TABLE 展开 + 75条映射]
        C2[dwd_shipment_item_detail<br/>正则分数清洗 + 装箱少发]
        C3[dwd_shipment_manual_ext<br/>人工与历史台账真源表]
    end

    subgraph DWS[DWS 主题汇总宽表层]
        D1[dws_shipment_current<br/>全生命周期三态宽表]
        D2[dws_batch_summary<br/>批次履约与少发宽表]
    end

    subgraph ADS[ADS 应用集市层]
        E1[ads_logistics_sla_baseline<br/>MAD去极值 + 半衰期 P50/P75]
        E2[ads_carrier_cost_sla_monthly<br/>月度成本时效评分卡]
        E3[ads_shipment_anomaly_monitor<br/>在途滞留与待上架监控]
        E4[vw_ads_shipment_export_23col<br/>23列标准单向导出视图]
    end

    subgraph META[META 治理与审计层]
        F1[meta_dq_check_log<br/>7条 ERROR/WARN 门禁]
        F2[meta_etl_job_log<br/>步骤级耗时审计]
        F3[sys_audit_log<br/>人工变更前后 JSON 留痕]
    end

    subgraph App[下游应用]
        G1[23列格式化 Excel<br/>滞留异常自动标红]
        G2[Streamlit 运营台<br/>预警 / 补录 / 重算 / 审计]
        G3[BI 商业看板扩展<br/>ADS 直连 Power BI / FineBI]
    end

    A1 --> B1 --> C1 --> D1
    A2 --> B2 --> C2 --> D1 & D2
    A3 & A4 --> C3 --> D1
    A4 -. 事务记录 .-> F3
    D1 --> E1 & E2 & E3 & E4
    E1 --> E3
    D1 & D2 & C1 & C2 --> F1
    E4 --> G1
    E2 & E3 & D2 & F1 & F2 & F3 --> G2
    E2 & E3 & D2 -. 只读直连 .-> G3
```

---

## 3. 核心工程亮点

- **SQL-First 六层建模与幂等管道**
  - 遵循维度建模规范落地 **19 张物理表 + 1 个 23 列标准视图**，初始化 2,922 天日期维表、8 家物流商维表及 **75 条**“精确码 + 通用中文关键词防线”双级状态映射规则。
  - 全链路采用 `ON DUPLICATE KEY UPDATE`、MD5 报文哈希去重与文件级事务先删后插，支持任意步骤幂等重跑；历史 5 张核心表一次性无损迁移（日常增量全链路严格经过 ODS 贴源层），层间对账 0 丢单。
- **多物流商统一采集与严格三态口径解耦**
  - 基于 `BaseCarrierAdapter` 抽象基类接入**铭志（Bearer Token）**与**乐众（表单直连 + POD 上传节点识别）**双 API 渠道，内置单渠道容错隔离、代理绕过、近 30 天已上架缺送达日自动补查；其余 6 家非 API 物流商通过 23 列台账导入器单向接入，并对 API 渠道启用防锁死策略。
  - 彻底解耦轨迹阶段与业务状态：DWD 保留 `DELIVERED` 阶段用于提取送达日与尾程耗时，DWS 业务状态严格收口为 **`在途` / `上架` / `索赔成功`**，并在 ADS 滞留监控新增 **`DELIVERED_WAIT_SHELF`（已送达待上架，14 天阈值）**，避免将待上架货件误报为头程延误。
- **MySQL 8.0 原生解析与防膨胀设计**
  - 使用 `JSON_TABLE` 原生展开 ODS 嵌套轨迹数组（兼容空码提醒节点与关键词回退），结合 `ROW_NUMBER()` 窗口函数提取最新轨迹与里程碑日期，通过 `COALESCE` 实现人工台账优先防 API 覆盖。
  - 采用 CTE 预聚合将 SKU 粒度降至货件粒度后再做 1:1 关联，杜绝头程运费 1:N 关联膨胀。
- **动态 SLA 时效基线算法（Python + SQL 边界解耦）**
  - 纯标准库 Python 实现 **MAD 修正 Z-score 去极值 + 180 天半衰期指数时间衰减加权分位数（P50 / P75）**，按“仓库级 → 渠道级 → 国家级”三级自动降级生成约 **305 条**动态基线，驱动在途滞留识别与防倒挂 ETA 预测。
- **数据治理闭环：DQ 质量门禁 + 全量操作审计**
  - 落地 7 条自动化 DQ 规则，区分 `ERROR`（阻断级，返回退出码 `2`，预留标准接口可直接接入 DolphinScheduler / Airflow / Cron）与 `WARN`（预警级），异常主键抽样存 JSON 供前端定位（空码节点自动截取描述前 24 字）。
  - 锁死 `TA` 误判红线（0 误判），通过 `DQ06` 反向定位旧系统“实发箱数被二次扣减”的口径 Bug 并纠偏 **32 条**少发明细；Streamlit 人工补录采用真实列校验并同事务将变更前后快照写入 `sys_audit_log`。

---

## 4. 项目目录结构

```text
fba-supply-chain-dw/
├── docs/                                    # 口径词典、星型 ER、表级血缘、DDL 与维表设计手册
├── exports/                                 # 23列标准货件时效表导出目录（已加入 .gitignore）
├── pipelines/
│   ├── run_daily_etl.py                     # 每日 ELT 11步全链路编排（单渠道容错 / 断点续跑 / DQ 门禁）
│   ├── adapters/
│   │   ├── base.py                          # 多物流商采集抽象基类（MD5 去重 / 终态缺日补查 / 作业日志）
│   │   ├── mingzhi_adapter.py               # 铭志增量轨迹采集器（Bearer Token + 401 重登）
│   │   └── lezhong_adapter.py               # 乐众增量轨迹采集器（表单直连 + POD 上传节点归一）
│   ├── analytics/
│   │   └── calc_sla_baseline.py             # MAD 去极值 + 半衰期时间衰减加权 P50/P75 基线计算
│   ├── exporters/
│   │   └── export_excel_23col.py            # 23列标准货件时效表单向导出器（滞留异常标红 + 原子替换）
│   └── importers/
│       ├── batch_excel_importer.py          # 批次装箱 Excel 幂等导入器（原样落库 ODS）
│       └── manual_excel_importer.py         # 23列货件时效表导入器（非API通道 + API防锁死策略）
├── scripts/
│   ├── init_dim_store.py                    # 按 .env 品牌前缀初始化店铺维表（脱敏隔离）
│   ├── run_sql.py                           # 通用多语句 SQL 执行器（复用 .env，免装 mysql CLI）
│   ├── migrate_from_legacy.sql              # 旧库 5 张核心表无损幂等迁移脚本
│   ├── verify_legacy_migration.sql          # 历史迁移行数与映射核验 SQL
│   ├── verify_b1_dws_reconcile.sql          # 新旧 DWS 字段级对账与批次汇总核验 SQL
│   └── generate_demo_db.py                  # 生成独立脱敏演示库 fba_dw_demo
├── sql/
│   ├── 00_ddl/                              # 19张物理表 DDL 与维表初始化（含 75 条映射规则）
│   ├── 01_dwd/                              # ODS -> DWD 轨迹展开与分数清洗 SQL
│   ├── 02_dws/                              # DWD -> DWS 货件宽表与批次汇总 SQL
│   ├── 03_ads/                              # 月度评分卡 / 滞留监控 / 23列导出视图 SQL
│   ├── 04_dq/                               # 7条自动化 DQ 巡检规则 SQL
│   └── 05_reconcile/                        # ADS/DQ 验收与新旧双轨对账 SQL
├── streamlit_app/
│   └── streamlit_app.py                     # Streamlit 运营台（滞留预警 / 人工补录 / DQ 与变更审计）
├── tests/                                   # 单元测试目录（后续迭代补齐 pytest 与 CI）
└── .env.example                             # 环境变量配置模板（无明文凭证）
```

---

## 5. 快速开始

### 环境准备
```bash
conda create -n fba_dw python=3.11 -y
conda activate fba_dw
pip install pymysql requests openpyxl pandas streamlit
```

复制 `.env.example` 为 `.env` 并填入本地 MySQL、店铺前缀及铭志/乐众 API 配置（`.env` 已被 `.gitignore` 忽略）。

### 常用运行命令
```bash
# 1. 预览每日 ELT 11 步执行计划
python pipelines/run_daily_etl.py --dry-run

# 2. 执行每日全链路刷新（支持 --skip-api 仅跑库内重算，支持 --from-step 断点续跑）
python pipelines/run_daily_etl.py

# 3. 幂等导入 23 列货件时效表（覆盖 6 家非 API 物流商，保护 API 渠道不被锁死）
python pipelines/importers/manual_excel_importer.py "path/to/货件时效表.xlsx"

# 4. 幂等导入新批次装箱 Excel（支持单文件或文件夹）
python pipelines/importers/batch_excel_importer.py "path/to/货件序号.xlsx"

# 5. 单向导出 23 列标准货件时效表（自动标红滞留异常件，日期格式 yyyy/m/d）
python pipelines/exporters/export_excel_23col.py

# 6. 启动 Streamlit 运营与质量监控台（切脱敏演示库可先设置 DB_NAME=fba_dw_demo）
streamlit run streamlit_app/streamlit_app.py

# 7. 通过 Python 执行多语句 SQL 对账脚本
python scripts/run_sql.py sql/05_reconcile/verify_dual_track_diff.sql
```

---

## 6. 运营操作台与看板说明

> **数据脱敏与看板说明**：ADS 集市层设计为 BI 引擎中立，可直接对接 Power BI / FineBI 等商业智能工具；本公开仓库默认交付 Streamlit 运营与质量监控台及 23 列格式化 Excel 导出。以下截图均基于独立脱敏演示库（`scripts/generate_demo_db.py` 生成的 `fba_dw_demo` 模拟数据）渲染，不包含任何企业真实业务数据。

### 在途滞留预警（ADS 滞留监控与动态 ETA）
![在途滞留预警](docs/images/streamlit_anomaly.png)

### 人工台账补录（直写 DWD 扩展表，防 API 覆盖 + 全量审计）
![人工台账补录](docs/images/streamlit_manual.png)

### 数仓健康与调度（7 条 DQ 门禁、作业日志与人工变更审计）
![数仓健康与调度](docs/images/streamlit_dq.png)