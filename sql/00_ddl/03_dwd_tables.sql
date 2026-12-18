-- A2-03: DWD 清洗明细层（3张表）
USE fba_dw;

-- 1. 轨迹明细表（展开JSON + 清洗None前缀 + 映射6阶段标准态）
CREATE TABLE IF NOT EXISTS dwd_logistics_track_event (
    id              BIGINT       AUTO_INCREMENT PRIMARY KEY,
    order_num       VARCHAR(64)  NOT NULL,
    carrier_code    VARCHAR(32)  NOT NULL,
    order_id        INT          NULL,
    warehouse_code  VARCHAR(16)  NULL,
    product_name    VARCHAR(128) NULL,
    country_code    VARCHAR(16)  NULL,
    tracking_num    VARCHAR(64)  NULL,
    track_code      VARCHAR(32)  NOT NULL COMMENT '原始状态码',
    track_name      VARCHAR(64)  NULL COMMENT '原始状态名',
    std_stage       VARCHAR(24)  NOT NULL COMMENT '归一化6阶段或UNMAPPED',
    location        VARCHAR(128) NULL,
    description     TEXT         NULL COMMENT '清洗后轨迹描述',
    event_time      DATETIME     NOT NULL COMMENT '事件时间',
    sync_batch      VARCHAR(32)  NOT NULL,
    created_at      DATETIME     NOT NULL DEFAULT CURRENT_TIMESTAMP,
    UNIQUE KEY uk_order_carrier_code_time (order_num, carrier_code, track_code, event_time),
    KEY idx_order_stage (order_num, std_stage),
    KEY idx_event_time (event_time)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci COMMENT='DWD-物流轨迹明细';

-- 2. 货件SKU装箱与少发明细表（原缺失DDL补齐）
CREATE TABLE IF NOT EXISTS dwd_shipment_item_detail (
    id              BIGINT        AUTO_INCREMENT PRIMARY KEY,
    order_num       VARCHAR(64)   NOT NULL,
    store_name      VARCHAR(128)  NULL,
    sku             VARCHAR(128)  NOT NULL,
    declared_qty    INT           NOT NULL DEFAULT 0 COMMENT '申报量',
    shipped_qty     INT           NULL COMMENT '已发货量（旧库无此列可空）',
    pieces_per_box  INT           NOT NULL DEFAULT 0 COMMENT '单箱数量',
    planned_boxes   DECIMAL(10,2) NOT NULL DEFAULT 0 COMMENT '计划箱数',
    short_box       DECIMAL(10,2) NOT NULL DEFAULT 0 COMMENT '少发箱数',
    actual_boxes    DECIMAL(10,2) NOT NULL DEFAULT 0 COMMENT '实际箱数=GREATEST(计划-少发,0)',
    short_qty       INT           NOT NULL DEFAULT 0 COMMENT '少发件数=ROUND(少发箱数*单箱数)',
    source_file     VARCHAR(255)  NULL COMMENT '来源批次文件',
    updated_at      DATETIME      NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    UNIQUE KEY uk_order_sku (order_num, sku),
    KEY idx_source_file (source_file)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci COMMENT='DWD-货件SKU装箱与少发明细';

-- 3. 人工扩展与历史台账表（Streamlit唯一写入口；支持23列导出、7家历史物流商、状态双向回退）
CREATE TABLE IF NOT EXISTS dwd_shipment_manual_ext (
    order_num         VARCHAR(64)   PRIMARY KEY COMMENT '货件编号',
    warehouse_code    VARCHAR(16)   NULL COMMENT 'B列-FBA仓库',
    country_name      VARCHAR(32)   NULL COMMENT 'C列-国家',
    channel_name      VARCHAR(128)  NULL COMMENT 'D列-渠道',
    carrier_code      VARCHAR(32)   NULL COMMENT '物流商编码',
    carrier_name      VARCHAR(64)   NULL COMMENT 'E列-物流商中文名',
    manual_aw_date    DATE          NULL COMMENT 'F列-人工/历史出货时间',
    manual_dep_date   DATE          NULL COMMENT 'G列-人工/历史实际开船',
    manual_arr_date   DATE          NULL COMMENT 'H列-人工/历史实际到港',
    manual_del_date   DATE          NULL COMMENT 'I列-人工修正送达时间（高于自动）',
    manual_status     VARCHAR(32)   NULL COMMENT 'J列-人工状态(在途/上架/索赔成功)，非空即优先',
    manual_dynamic    TEXT          NULL COMMENT 'K列-非API货件最新动态',
    amazon_eta        DATE          NULL COMMENT 'L列-后台送达日期',
    weight_kg         DECIMAL(10,2) NULL COMMENT 'M列-实际计费重量/kg',
    unit_price        DECIMAL(10,2) NULL COMMENT 'N列-计费价格',
    only_freight      DECIMAL(12,2) NULL COMMENT 'O列-仅运费',
    misc_fee          DECIMAL(12,2) NULL COMMENT 'P列-杂费',
    customs_fee       DECIMAL(12,2) NULL COMMENT 'Q列-报关费',
    warehouse_fee     DECIMAL(12,2) NULL COMMENT 'S列-送仓费',
    legacy_total_cost DECIMAL(12,2) NULL COMMENT '旧库历史总费用兜底（缺拆项时保留原值）',
    remark            VARCHAR(255)  NULL COMMENT 'T列-备注',
    price_check       VARCHAR(64)   NULL COMMENT 'U列-单价辅助核对',
    order_9810        VARCHAR(64)   NULL COMMENT 'V列-9810订单号',
    updated_by        VARCHAR(32)   NOT NULL DEFAULT 'system' COMMENT '最后修改人',
    updated_at        DATETIME      NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci COMMENT='DWD-货件人工修正与台账扩展表';
