-- A2-01: DIM 公共维度层（5张表）
USE fba_dw;

-- 1. 日期维表（2023-2030，覆盖最早出货日 2023-09-05）
CREATE TABLE IF NOT EXISTS dim_date (
    date_id         DATE        PRIMARY KEY COMMENT '日期主键',
    year_num        SMALLINT    NOT NULL COMMENT '年',
    quarter_num     TINYINT     NOT NULL COMMENT '季度 1-4',
    month_num       TINYINT     NOT NULL COMMENT '月 1-12',
    month_str       CHAR(7)     NOT NULL COMMENT '年月 YYYY-MM',
    week_of_year    TINYINT     NOT NULL COMMENT '年内第几周',
    day_of_week     TINYINT     NOT NULL COMMENT '星期几 1=周一..7=周日',
    is_weekend      TINYINT(1)  NOT NULL DEFAULT 0 COMMENT '是否周末',
    is_peak_season  TINYINT(1)  NOT NULL DEFAULT 0 COMMENT '是否跨境旺季(10-12月)'
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci COMMENT='DIM-日期维表';

-- 2. 店铺维表（替代代码中硬编码的 4 个店铺字典）
CREATE TABLE IF NOT EXISTS dim_store (
    store_id        INT          AUTO_INCREMENT PRIMARY KEY,
    store_code      VARCHAR(50)  NOT NULL COMMENT '店铺编码',
    store_name      VARCHAR(50)  NOT NULL COMMENT '店铺展示名',
    country_code    VARCHAR(10)  NOT NULL COMMENT '国家简码 US/CA/MX/BR',
    country_name    VARCHAR(32)  NOT NULL COMMENT '国家中文名',
    marketplace_id  VARCHAR(20)  NULL COMMENT '亚马逊站点ID',
    is_active       TINYINT(1)   NOT NULL DEFAULT 1,
    created_at      DATETIME     NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at      DATETIME     NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    UNIQUE KEY uk_store_code (store_code)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci COMMENT='DIM-店铺维表';

-- 3. SKU 总线维表（二期接 Listing/库存/广告全靠它关联）
CREATE TABLE IF NOT EXISTS dim_sku (
    sku_id          INT          AUTO_INCREMENT PRIMARY KEY,
    store_id        INT          NOT NULL COMMENT '逻辑关联 dim_store.store_id',
    msku            VARCHAR(80)  NOT NULL COMMENT '业务主键 MSKU',
    asin            VARCHAR(20)  NULL,
    product_name    VARCHAR(200) NULL COMMENT '品名',
    owner           VARCHAR(50)  NULL COMMENT '负责人',
    status          VARCHAR(20)  NULL COMMENT '在售/停售（从最新Listing获取）',
    position        VARCHAR(30)  NULL COMMENT '定位',
    so_type         VARCHAR(20)  NULL COMMENT '标准件/大件',
    moq             INT          NULL COMMENT '最小起订量',
    is_active       TINYINT(1)   NOT NULL DEFAULT 1,
    created_at      DATETIME     NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at      DATETIME     NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    UNIQUE KEY uk_store_msku (store_id, msku),
    KEY idx_msku (msku)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci COMMENT='DIM-SKU总线维表';

-- 4. 物流商与渠道维表
CREATE TABLE IF NOT EXISTS dim_carrier_channel (
    id              INT          AUTO_INCREMENT PRIMARY KEY,
    carrier_code    VARCHAR(32)  NOT NULL COMMENT '物流商编码，如 mingzhi / tiantuo',
    carrier_name    VARCHAR(64)  NOT NULL COMMENT '物流商中文名，如 铭志 / 天拓',
    channel_name    VARCHAR(128) NOT NULL DEFAULT '' COMMENT '渠道名，空串表示物流商级默认',
    ingest_tier     VARCHAR(16)  NOT NULL DEFAULT 'legacy' COMMENT 'api / excel / legacy',
    sla_target_days INT          NULL COMMENT '目标签收时效(天)，空则以历史P75为基准',
    is_active       TINYINT(1)   NOT NULL DEFAULT 1,
    UNIQUE KEY uk_carrier_channel (carrier_code, channel_name)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci COMMENT='DIM-物流商与渠道维表';

-- 5. 多物流商轨迹状态映射表（6阶段标准枚举，TA严禁映射DELIVERED）
CREATE TABLE IF NOT EXISTS dim_carrier_event_mapping (
    id              INT          AUTO_INCREMENT PRIMARY KEY,
    carrier_code    VARCHAR(32)  NOT NULL COMMENT '物流商编码，* 表示通用兜底',
    match_type      VARCHAR(16)  NOT NULL COMMENT 'exact_code / keyword',
    raw_pattern     VARCHAR(100) NOT NULL COMMENT '原始track_code或关键词',
    std_stage       VARCHAR(24)  NOT NULL COMMENT 'SHIPPED/DEPARTED/ARRIVED/DELIVERED/IN_TRANSIT_SUB/EXCEPTION',
    is_milestone    TINYINT(1)   NOT NULL DEFAULT 0 COMMENT '是否四大里程碑节点',
    priority        INT          NOT NULL DEFAULT 100 COMMENT '越小越优先',
    remark          VARCHAR(100) NULL COMMENT '业务说明',
    is_active       TINYINT(1)   NOT NULL DEFAULT 1,
    UNIQUE KEY uk_carrier_match_pattern (carrier_code, match_type, raw_pattern)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci COMMENT='DIM-物流轨迹状态归一化映射';
