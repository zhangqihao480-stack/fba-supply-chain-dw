# FBA Supply Chain Data Warehouse (FBA 供应链数仓与物流时效监控系统)

> 基于 **MySQL 8.0 + Python + Power BI + Streamlit** 搭建的跨境电商 FBA 头程供应链数仓，将原本分散的 Python 抓取脚本与手工 Excel 台账重构为 **4 层标准数仓（DIM / ODS / DWD / DWS / ADS）+ 自动化 DQ 质量门禁 + 一键编排管道**，实现物流商绩效评估、在途滞留主动预警与运营台账闭环管理。

---

## 1. 项目背景与业务痛点

重构前，团队日常依赖多份手工维护的 Excel 台账与零散脚本，存在四大痛点：
- **数据孤岛与口径混乱**：物流轨迹、装箱少发明细、头程费用分散在不同文件和表中，跨表核算易产生 1:N 关联膨胀或口径二次扣减。
- **状态误判隐患**：物流商原始状态码不统一，曾出现铁路到达码（`TA`）被误判为已送达（`DELIVERED`）的线上事故。
- **被动查表、缺乏预警**：在途货件是否到港滞留只能靠人工逐票翻看，无法基于历史时效动态预测 ETA。
- **缺乏质量监控与审计**：缺少自动化数据质检与作业耗时日志，账务漏录或日期倒挂难以及时发现。

---

## 2. 系统架构与数据流

```mermaid
flowchart LR
    subgraph Sources[外部数据源]
        A1[铭志物流商 API<br/>Bearer Token 增量拉取]
        A2[批次装箱 Excel<br/>货件序号*.xlsx]
        A3[运营人工台账<br/>防覆盖补录]
    end

    subgraph ODS[ODS 贴源层]
        B1[ods_logistics_track_raw<br/>MD5 哈希去重]
        B2[ods_shipment_batch_excel<br/>文件级事务幂等]
    end

    subgraph DWD[DWD 明细层]
        C1[dwd_logistics_track_event<br/>JSON_TABLE 展开 + 53条映射]
        C2[dwd_shipment_item_detail<br/>正则分数清洗 + 装箱明细]
        C3[dwd_shipment_manual_ext<br/>人工优先修正表]
    end

    subgraph DWS[DWS 汇总宽表层]
        D1[dws_shipment_current<br/>665票全生命周期宽表]
        D2[dws_batch_summary<br/>27批次履约进度宽表]
    end

    subgraph ADS[ADS 应用集市层]
        E1[ads_sla_baseline<br/>MAD去极值 + 时间衰减 P50/P75]
        E2[ads_carrier_cost_sla_monthly<br/>月度成本时效评分卡]
        E3[ads_shipment_anomaly_monitor<br/>在途滞留监控与 ETA 预测]
        E4[vw_ads_shipment_export_23col<br/>23列标准导出视图]
    end

    subgraph Gov[质量门禁与调度]
        F1[meta_dq_check_log<br/>7条 ERROR/WARN 巡检]
        F2[meta_etl_job_log<br/>步骤级耗时审计]
    end

    subgraph App[下游应用]
        G1[23列格式化 Excel<br/>滞留异常自动标红]
        G2[Power BI 商业看板<br/>成本/时效/健康度]
        G3[Streamlit 运营台<br/>预警/补录/一键重算]
    end

    A1 --> B1 --> C1 --> D1
    A2 --> B2 --> C2 --> D1 & D2
    A3 --> C3 --> D1
    D1 --> E1 & E2 & E3 & E4
    E1 --> E3
    D1 & D2 & C1 & C2 --> F1
    E4 --> G1
    E2 & E3 & D2 & F1 --> G2 & G3
    G3 -. 补录写回 .-> C3
```

---

## 3. 核心工程亮点

- **SQL-First 分层建模与 100% 幂等管道**
  - 遵循维度建模规范落地 **19 张物理表 + 1 个 23 列标准视图**，初始化 2,922 天日期维表、8 家物流商维表及 **53 条**“精确码 + 关键词防线”双级状态映射规则。
  - 全链路采用 `ON DUPLICATE KEY UPDATE`、MD5 报文哈希去重与文件级事务先删后插，任意步骤重复执行结果完全一致；无损迁移历史 5 张核心表，层间对账 **0 丢单**。
- **MySQL 8.0 原生解析与防膨胀设计**
  - 使用 `JSON_TABLE` 原生展开 ODS 嵌套轨迹数组，结合 `ROW_NUMBER()` 窗口函数提取最新轨迹与里程碑日期，通过 `COALESCE` 实现人工台账优先防 API 覆盖。
  - 采用 CTE 预聚合将 SKU 粒度降至货件粒度后再做 1:1 关联，彻底杜绝头程运费 1:N 关联膨胀。
- **动态 SLA 时效基线算法（Python + SQL 边界解耦）**
  - 纯标准库 Python 实现 **MAD 修正 Z-score 去极值 + 180 天半衰期指数时间衰减加权分位数（P50 / P75）**，按“仓库级 → 渠道级 → 国家级”三级自动降级生成 **305 条**动态基线，驱动在途滞留识别与防倒挂 ETA 预测。
- **7 条自动化 DQ 质量门禁与真实排坑**
  - 区分 `ERROR`（阻断级，非 0 退出码对接 DolphinScheduler）与 `WARN`（预警级），异常主键抽样存 JSON 供前端一键定位。
  - 上线即锁死 `TA` 误判红线（0 误判），并通过 `DQ06` 反向定位旧系统“实发箱数被二次扣减”的隐蔽口径 Bug，完成 **32 条**少发明细纠偏使 4 条阻断级门禁全部归零，同时精准暴露历史费用漏录与终态缺日期问题。

---

## 4. 项目目录结构

```text
fba-supply-chain-dw/
├── docs/                                    # 架构设计、数据字典与复盘文档
├── exports/                                 # 23列标准货件时效表导出目录（已加入 .gitignore）
├── pipelines/
│   ├── run_daily_etl.py                     # 每日 ELT 10步全链路编排（耗时审计 / 断点续跑 / DQ 门禁）
│   ├── adapters/
│   │   ├── base.py                          # 多物流商采集适配器抽象基类（MD5 去重 + 作业日志）
│   │   └── mingzhi_adapter.py               # 铭志增量轨迹采集器（Bearer Token + 直连代理）
│   ├── analytics/
│   │   └── calc_sla_baseline.py             # MAD 去极值 + 时间衰减加权 P50/P75 基线计算
│   ├── exporters/
│   │   └── export_excel_23col.py            # 23列标准货件时效表单向导出器（滞留异常标红）
│   └── importers/
│       └── batch_excel_importer.py          # 批次装箱 Excel 幂等导入器（原样落库 ODS）
├── scripts/
│   └── migrate_from_legacy.sql              # 旧库无损迁移脚本
├── sql/
│   ├── 00_ddl/                              # 19张物理表 DDL 与维表初始化
│   ├── 01_dwd/                              # ODS -> DWD 轨迹展开与分数清洗 SQL
│   ├── 02_dws/                              # DWD -> DWS 货件宽表与批次汇总 SQL
│   ├── 03_ads/                              # 月度评分卡 / 滞留监控 / 23列导出视图 SQL
│   ├── 04_dq/                               # 7条自动化 DQ 巡检规则 SQL
│   └── 05_reconcile/                        # 层间对账与各阶段验收 SQL
├── streamlit_app/
│   └── streamlit_app.py                     # Streamlit 运营操作台（滞留预警 / 人工补录 / DQ 监控）
├── tests/                                   # 单元测试预留目录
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

复制 `.env.example` 为 `.env` 并填入本地 MySQL 与物流商 API 配置（`.env` 已被 `.gitignore` 忽略）。

### 常用运行命令
```bash
# 1. 预览每日 ELT 10 步执行计划
python pipelines/run_daily_etl.py --dry-run

# 2. 执行每日全链路刷新（支持 --skip-api 仅跑库内重算，支持 --from-step 断点续跑）
python pipelines/run_daily_etl.py

# 3. 幂等导入新批次装箱 Excel（支持单文件或文件夹）
python pipelines/importers/batch_excel_importer.py "path/to/货件序号.xlsx"

# 4. 单向导出 23 列标准货件时效表（自动标红滞留异常件）
python pipelines/exporters/export_excel_23col.py

# 5. 启动 Streamlit 运营与质量监控台
streamlit run streamlit_app/streamlit_app.py
```

---

## 6. 运营操作台效果预览

> **数据脱敏说明**：以下截图均基于独立脱敏演示库（`scripts/generate_demo_db.py` 生成的 `fba_dw_demo` 模拟数据）渲染，不包含任何企业真实业务数据。

### 在途滞留预警（ADS 滞留监控与动态 ETA）
![在途滞留预警](docs/images/streamlit_anomaly.png)

### 人工台账补录（直写 DWD 扩展表，防 API 覆盖）
![人工台账补录](docs/images/streamlit_manual.png)

### 数仓健康与调度（7 条 DQ 门禁与作业审计日志）
![数仓健康与调度](docs/images/streamlit_dq.png)