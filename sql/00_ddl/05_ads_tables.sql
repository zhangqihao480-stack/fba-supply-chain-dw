-- A2-05: ADS 指标集市层（3张物理表，直供 FineBI 6.0）
USE fba_dw;

-- 1. 三级时效SLA基线落表（MAD去极值 + 指数衰减 P50/P75）
CREATE TABLE IF NOT EXISTS ads_logistics_sla_baseline (
    id              BIGINT       AUTO_INCREMENT PRIMARY KEY,
    calc_date       DATE         NOT NULL COMMENT '计算业务日期',
    baseline_level  VARCHAR(16)  NOT NULL COMMENT 'warehouse / channel / country',
    country_name    VARCHAR(32)  NOT NULL,
    channel_name    VARCHAR(128) NOT NULL DEFAULT '',
    warehouse_code  VARCHAR(16)  NOT NULL DEFAULT '',
    stage_metric    VARCHAR(16)  NOT NULL COMMENT 'dep_arr / arr_del',
    p50_days        DECIMAL(6,2) NULL,
    p75_days        DECIMAL(6,2) NULL,
    mean_days       DECIMAL(6,2) NULL,
    min_days        INT          NULL,
    max_days        INT          NULL,
    sample_cnt      INT          NOT NULL DEFAULT 0,
    created_at      DATETIME     NOT NULL DEFAULT CURRENT_TIMESTAMP,
    UNIQUE KEY uk_baseline (calc_date, baseline_level, country_name, channel_name, warehouse_code, stage_metric)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci COMMENT='ADS-物流渠道三级时效基线';

-- 2. 月度物流商与渠道成本时效评分卡（对齐 A0-2 指标体系）
CREATE TABLE IF NOT EXISTS ads_carrier_cost_sla_monthly (
    stat_month           CHAR(7)       NOT NULL COMMENT '出货月份 YYYY-MM',
    country_name         VARCHAR(32)   NOT NULL,
    carrier_name         VARCHAR(64)   NOT NULL,
    channel_name         VARCHAR(128)  NOT NULL DEFAULT '',
    shipment_cnt         INT           NOT NULL DEFAULT 0,
    completed_cnt        INT           NOT NULL DEFAULT 0,
    on_time_cnt          INT           NOT NULL DEFAULT 0 COMMENT '达标准点票数',
    on_time_rate         DECIMAL(6,4)  NULL COMMENT '渠道准点率',
    exception_cnt        INT           NOT NULL DEFAULT 0 COMMENT '出现真异常事件的票数',
    exception_rate       DECIMAL(6,4)  NULL COMMENT '轨迹真异常率',
    avg_transit_days     DECIMAL(6,2)  NULL,
    p50_transit_days     DECIMAL(6,2)  NULL,
    p75_transit_days     DECIMAL(6,2)  NULL,
    valid_cost_cnt       INT           NOT NULL DEFAULT 0 COMMENT '有效计费票数(weight>0且cost>0)',
    total_weight_kg      DECIMAL(12,2) NOT NULL DEFAULT 0 COMMENT '有效计费总重量',
    total_cost           DECIMAL(12,2) NOT NULL DEFAULT 0 COMMENT '有效计费总费用',
    weighted_cost_per_kg DECIMAL(10,2) NULL COMMENT '加权公斤单价=总费用/总重量',
    total_short_box      DECIMAL(10,2) NOT NULL DEFAULT 0,
    updated_at           DATETIME      NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    PRIMARY KEY (stat_month, country_name, carrier_name, channel_name)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci COMMENT='ADS-月度渠道成本与时效集市';

-- 3. 在途货件异常滞留与ETA监控表
CREATE TABLE IF NOT EXISTS ads_shipment_anomaly_monitor (
    snapshot_date       DATE         NOT NULL,
    order_num           VARCHAR(64)  NOT NULL,
    country_name        VARCHAR(32)  NULL,
    carrier_name        VARCHAR(64)  NULL,
    channel_name        VARCHAR(128) NULL,
    warehouse_code      VARCHAR(16)  NULL,
    current_stage       VARCHAR(32)  NULL COMMENT '当前所处阶段',
    stage_start_date    DATE         NULL COMMENT '进入当前阶段日期',
    stalled_days        INT          NULL COMMENT '当前阶段已停留天数',
    baseline_p50        DECIMAL(6,2) NULL COMMENT '匹配到的基线P50',
    is_stalled_anomaly  TINYINT(1)   NOT NULL DEFAULT 0 COMMENT '是否超标滞留',
    predicted_eta       DATE         NULL COMMENT '模型预测到达/送达日',
    eta_confidence      VARCHAR(16)  NULL COMMENT 'high / medium / low',
    updated_at          DATETIME     NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    PRIMARY KEY (snapshot_date, order_num)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci COMMENT='ADS-在途滞留异常监控';
