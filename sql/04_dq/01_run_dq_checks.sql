-- ============================================================================
-- B3-01: 7条自动化数据质量(DQ)巡检规则 -> meta_dq_check_log
-- 特性：覆盖规范/红线/时序/状态/财务/装箱/层间对账，异常主键抽样存JSON，当日幂等
-- ============================================================================

USE fba_dw;

-- 统一排序规则，避免 DBeaver 会话变量与表字段排序规则冲突
SET @v_sync_batch = CONVERT(DATE_FORMAT(CURDATE(), '%Y%m%d_dq') USING utf8mb4) COLLATE utf8mb4_unicode_ci;

START TRANSACTION;

DELETE FROM fba_dw.meta_dq_check_log
WHERE sync_batch = @v_sync_batch;

-- ----------------------------------------------------------------------------
-- DQ01 (ERROR): 规范性 - 轨迹明细是否存在未映射状态码 (UNMAPPED)
-- ----------------------------------------------------------------------------
INSERT INTO fba_dw.meta_dq_check_log (
    sync_batch, biz_date, rule_code, rule_name, severity, failed_count, sample_keys
)
WITH bad AS (
    SELECT DISTINCT CONCAT(order_num, ':', COALESCE(NULLIF(track_code, ''), LEFT(COALESCE(description, 'EMPTY'), 24))) AS bad_key
    FROM fba_dw.dwd_logistics_track_event
    WHERE std_stage = 'UNMAPPED'
)
SELECT
    @v_sync_batch,
    CURDATE(),
    'DQ01_UNMAPPED_STAGE',
    'DWD轨迹明细存在未映射状态码(UNMAPPED)',
    'ERROR',
    (SELECT COUNT(*) FROM bad),
    COALESCE((SELECT JSON_ARRAYAGG(bad_key) FROM (SELECT bad_key FROM bad ORDER BY bad_key LIMIT 10) t), JSON_ARRAY());

-- ----------------------------------------------------------------------------
-- DQ02 (ERROR): 业务红线 - TA(铁路已到达)严禁被映射为 DELIVERED
-- ----------------------------------------------------------------------------
INSERT INTO fba_dw.meta_dq_check_log (
    sync_batch, biz_date, rule_code, rule_name, severity, failed_count, sample_keys
)
WITH bad AS (
    SELECT DISTINCT order_num AS bad_key
    FROM fba_dw.dwd_logistics_track_event
    WHERE UPPER(track_code) = 'TA'
      AND std_stage = 'DELIVERED'
)
SELECT
    @v_sync_batch,
    CURDATE(),
    'DQ02_TA_MISCLASSIFIED',
    '红线防线：TA(铁路已到达)被误判为DELIVERED',
    'ERROR',
    (SELECT COUNT(*) FROM bad),
    COALESCE((SELECT JSON_ARRAYAGG(bad_key) FROM (SELECT bad_key FROM bad ORDER BY bad_key LIMIT 10) t), JSON_ARRAY());

-- ----------------------------------------------------------------------------
-- DQ03 (WARN): 时序一致性 - 货件里程碑日期倒挂检查
-- ----------------------------------------------------------------------------
INSERT INTO fba_dw.meta_dq_check_log (
    sync_batch, biz_date, rule_code, rule_name, severity, failed_count, sample_keys
)
WITH bad AS (
    SELECT order_num AS bad_key
    FROM fba_dw.dws_shipment_current
    WHERE dep_date < aw_date
       OR arr_date < dep_date
       OR del_date < arr_date
       OR del_date < aw_date
)
SELECT
    @v_sync_batch,
    CURDATE(),
    'DQ03_DATE_ORDER_INVALID',
    'DWS货件里程碑日期存在倒挂(出货/开船/到港/送达)',
    'WARN',
    (SELECT COUNT(*) FROM bad),
    COALESCE((SELECT JSON_ARRAYAGG(bad_key) FROM (SELECT bad_key FROM bad ORDER BY bad_key LIMIT 10) t), JSON_ARRAY());

-- ----------------------------------------------------------------------------
-- DQ04 (WARN): 状态一致性 - 已上架/已送达货件缺失出货日或送达日
-- ----------------------------------------------------------------------------
INSERT INTO fba_dw.meta_dq_check_log (
    sync_batch, biz_date, rule_code, rule_name, severity, failed_count, sample_keys
)
WITH bad AS (
    SELECT order_num AS bad_key
    FROM fba_dw.dws_shipment_current
    WHERE latest_status = '上架'
      AND (aw_date IS NULL OR del_date IS NULL)
)
SELECT
    @v_sync_batch,
    CURDATE(),
    'DQ04_TERMINAL_MISSING_DEL',
    '终态货件(上架)缺失出货日或送达日',
    'WARN',
    (SELECT COUNT(*) FROM bad),
    COALESCE((SELECT JSON_ARRAYAGG(bad_key) FROM (SELECT bad_key FROM bad ORDER BY bad_key LIMIT 10) t), JSON_ARRAY());

-- ----------------------------------------------------------------------------
-- DQ05 (WARN): 财务准确性 - 负费用/负重量/异常公斤单价(<2 或 >150)/漏算总费
-- ----------------------------------------------------------------------------
INSERT INTO fba_dw.meta_dq_check_log (
    sync_batch, biz_date, rule_code, rule_name, severity, failed_count, sample_keys
)
WITH bad AS (
    SELECT order_num AS bad_key
    FROM fba_dw.dws_shipment_current
    WHERE weight_kg < 0
       OR total_cost < 0
       OR (cost_per_kg IS NOT NULL AND (cost_per_kg < 2 OR cost_per_kg > 150))
       OR (weight_kg > 0 AND unit_price > 0 AND total_cost IS NULL)
)
SELECT
    @v_sync_batch,
    CURDATE(),
    'DQ05_COST_OUTLIER',
    '头程费用异常(负值/公斤单价不在2~150元/缺总费)',
    'WARN',
    (SELECT COUNT(*) FROM bad),
    COALESCE((SELECT JSON_ARRAYAGG(bad_key) FROM (SELECT bad_key FROM bad ORDER BY bad_key LIMIT 10) t), JSON_ARRAY());

-- ----------------------------------------------------------------------------
-- DQ06 (ERROR): 装箱明细准确性 - 少发箱数大于计划箱数或申报量<=0
-- ----------------------------------------------------------------------------
INSERT INTO fba_dw.meta_dq_check_log (
    sync_batch, biz_date, rule_code, rule_name, severity, failed_count, sample_keys
)
WITH bad AS (
    SELECT CONCAT(order_num, '|', sku) AS bad_key
    FROM fba_dw.dwd_shipment_item_detail
    WHERE short_box > planned_boxes
       OR planned_boxes < 0
       OR short_box < 0
       OR declared_qty <= 0
)
SELECT
    @v_sync_batch,
    CURDATE(),
    'DQ06_ITEM_SHORT_BOX_INVALID',
    '装箱明细异常(少发超计划箱数/负箱数/申报量<=0)',
    'ERROR',
    (SELECT COUNT(*) FROM bad),
    COALESCE((SELECT JSON_ARRAYAGG(bad_key) FROM (SELECT bad_key FROM bad ORDER BY bad_key LIMIT 10) t), JSON_ARRAY());

-- ----------------------------------------------------------------------------
-- DQ07 (ERROR): 层间对账 - 人工台账漏进DWS 或 批次表在途+终态不平
-- ----------------------------------------------------------------------------
INSERT INTO fba_dw.meta_dq_check_log (
    sync_batch, biz_date, rule_code, rule_name, severity, failed_count, sample_keys
)
WITH bad AS (
    SELECT CONCAT('MISSING_DWS:', m.order_num) AS bad_key
    FROM fba_dw.dwd_shipment_manual_ext m
    LEFT JOIN fba_dw.dws_shipment_current s
      ON s.order_num = m.order_num
    WHERE s.order_num IS NULL
    UNION ALL
    SELECT CONCAT('BATCH_IMBALANCE:', b.source_file) AS bad_key
    FROM fba_dw.dws_batch_summary b
    WHERE b.shelved_count + b.in_transit_count <> b.shipment_count
)
SELECT
    @v_sync_batch,
    CURDATE(),
    'DQ07_DWS_RECONCILE_GAP',
    '层间对账缺口(台账漏进DWS或批次在途+终态不平)',
    'ERROR',
    (SELECT COUNT(*) FROM bad),
    COALESCE((SELECT JSON_ARRAYAGG(bad_key) FROM (SELECT bad_key FROM bad ORDER BY bad_key LIMIT 10) t), JSON_ARRAY());

COMMIT;