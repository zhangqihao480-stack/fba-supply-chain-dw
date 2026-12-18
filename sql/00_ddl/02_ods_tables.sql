-- A2-02: ODS 贴源原始层（3张表）
USE fba_dw;

-- 1. 物流轨迹原始 JSON 快照（只增不改，MD5判重）
CREATE TABLE IF NOT EXISTS ods_logistics_track_raw (
    id              BIGINT       AUTO_INCREMENT PRIMARY KEY,
    carrier_code    VARCHAR(32)  NOT NULL COMMENT '物流商编码',
    ingest_source   VARCHAR(16)  NOT NULL COMMENT 'api / excel / mock / legacy_mig',
    order_num       VARCHAR(64)  NOT NULL COMMENT '货件编号',
    payload_hash    CHAR(32)     NOT NULL COMMENT 'raw_payload的MD5，内容未变跳过写入',
    raw_payload     JSON         NOT NULL COMMENT '原始报文全文',
    sync_batch      VARCHAR(32)  NOT NULL COMMENT '批次号 YYYYMMDD_HHMMSS',
    biz_date        DATE         NOT NULL COMMENT '业务日期',
    ingested_at     DATETIME     NOT NULL DEFAULT CURRENT_TIMESTAMP,
    KEY idx_order_carrier (order_num, carrier_code),
    KEY idx_sync_batch (sync_batch),
    KEY idx_biz_date (biz_date)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci COMMENT='ODS-多物流商轨迹原始快照';

-- 2. 批次发货表 Excel 原始落盘（保留原文含分数，重导幂等）
CREATE TABLE IF NOT EXISTS ods_shipment_batch_excel (
    id                 BIGINT       AUTO_INCREMENT PRIMARY KEY,
    source_file        VARCHAR(255) NOT NULL COMMENT '源文件名 货件序号*.xlsx',
    sheet_name         VARCHAR(64)  NOT NULL DEFAULT '发货数量',
    row_no             INT          NOT NULL COMMENT 'Excel物理行号',
    order_num_raw      VARCHAR(64)  NULL COMMENT '货件单号原文',
    store_raw          VARCHAR(128) NULL COMMENT '店铺原文',
    sku_raw            VARCHAR(128) NULL COMMENT 'MSKU原文',
    declared_qty_raw   VARCHAR(32)  NULL COMMENT '申报量原文',
    shipped_qty_raw    VARCHAR(32)  NULL COMMENT '已发货原文',
    warehouse_code_raw VARCHAR(32)  NULL COMMENT '物流中心编码原文',
    pieces_per_box_raw VARCHAR(32)  NULL COMMENT '单箱数量原文',
    boxes_raw          VARCHAR(32)  NULL COMMENT '箱数原文（含分数如1/2）',
    short_box_raw      VARCHAR(32)  NULL COMMENT '少发箱数原文',
    sync_batch         VARCHAR(32)  NOT NULL,
    ingested_at        DATETIME     NOT NULL DEFAULT CURRENT_TIMESTAMP,
    UNIQUE KEY uk_file_sheet_row (source_file, sheet_name, row_no),
    KEY idx_sync_batch (sync_batch)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci COMMENT='ODS-批次发货Excel原文';

-- 3. 领星 Listing 日快照预留表（二期接入82列，JSON承载避免表结构频繁变更）
CREATE TABLE IF NOT EXISTS ods_listing_snapshot_excel (
    id              BIGINT       AUTO_INCREMENT PRIMARY KEY,
    snapshot_date   DATE         NOT NULL COMMENT '快照日期',
    store_name      VARCHAR(50)  NOT NULL COMMENT '店铺',
    msku            VARCHAR(80)  NOT NULL COMMENT 'MSKU',
    raw_row_json    JSON         NOT NULL COMMENT '完整82列行数据',
    source_file     VARCHAR(255) NULL,
    ingested_at     DATETIME     NOT NULL DEFAULT CURRENT_TIMESTAMP,
    UNIQUE KEY uk_snap_store_msku (snapshot_date, store_name, msku)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci COMMENT='ODS-Listing日快照(二期预留)';
