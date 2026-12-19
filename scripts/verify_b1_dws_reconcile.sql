-- ============================================================================
-- B1-03: 新旧 DWS 字段级对账与批次汇总核验
-- ============================================================================

-- 1. 总行数与覆盖率速览
SELECT
    COUNT(*)                         AS total_shipments,
    SUM(is_terminal)                 AS terminal_cnt,
    SUM(1 - is_terminal)             AS in_transit_cnt,
    SUM(has_exception_event)         AS exception_shipments,
    SUM(has_item_detail)             AS has_detail_cnt,
    SUM(CASE WHEN weight_kg > 0 AND total_cost > 0 THEN 1 ELSE 0 END) AS valid_cost_cnt
FROM fba_dw.dws_shipment_current;

-- 2. 状态分布对比（旧库 vs 新库）
SELECT 'old_fba_tracking' AS src_db, latest_status, COUNT(*) AS cnt
FROM fba_tracking.dws_fba_shipment_current
GROUP BY latest_status
UNION ALL
SELECT 'new_fba_dw' AS src_db, latest_status, COUNT(*) AS cnt
FROM fba_dw.dws_shipment_current
GROUP BY latest_status
ORDER BY src_db, cnt DESC;

-- 3. 逐票字段级差异核对（目标：0 行，若出现差异行说明发现旧库脏数据或逻辑需微调）
SELECT
    o.order_num,
    o.latest_status AS old_status,
    n.latest_status AS new_status,
    o.aw_date       AS old_aw,   n.aw_date  AS new_aw,
    o.dep_date      AS old_dep,  n.dep_date AS new_dep,
    o.arr_date      AS old_arr,  n.arr_date AS new_arr,
    o.del_date      AS old_del,  n.del_date AS new_del,
    o.total_cost    AS old_cost, n.total_cost AS new_cost
FROM fba_tracking.dws_fba_shipment_current o
JOIN fba_dw.dws_shipment_current n
  ON n.order_num = TRIM(o.order_num) COLLATE utf8mb4_unicode_ci
WHERE COALESCE(NULLIF(TRIM(o.latest_status), '') COLLATE utf8mb4_unicode_ci, '') <> COALESCE(n.latest_status, '')
   OR COALESCE(
        CASE WHEN TRIM(o.aw_date) REGEXP '^[0-9]{4}[-/.][0-9]{1,2}[-/.][0-9]{1,2}'
             THEN STR_TO_DATE(SUBSTRING_INDEX(REPLACE(REPLACE(TRIM(o.aw_date), '/', '-'), '.', '-'), ' ', 1), '%Y-%c-%e')
        END, '1900-01-01'
      ) <> COALESCE(n.aw_date, '1900-01-01')
   OR COALESCE(
        CASE WHEN TRIM(o.dep_date) REGEXP '^[0-9]{4}[-/.][0-9]{1,2}[-/.][0-9]{1,2}'
             THEN STR_TO_DATE(SUBSTRING_INDEX(REPLACE(REPLACE(TRIM(o.dep_date), '/', '-'), '.', '-'), ' ', 1), '%Y-%c-%e')
        END, '1900-01-01'
      ) <> COALESCE(n.dep_date, '1900-01-01')
   OR COALESCE(
        CASE WHEN TRIM(o.arr_date) REGEXP '^[0-9]{4}[-/.][0-9]{1,2}[-/.][0-9]{1,2}'
             THEN STR_TO_DATE(SUBSTRING_INDEX(REPLACE(REPLACE(TRIM(o.arr_date), '/', '-'), '.', '-'), ' ', 1), '%Y-%c-%e')
        END, '1900-01-01'
      ) <> COALESCE(n.arr_date, '1900-01-01')
   OR COALESCE(
        CASE WHEN TRIM(o.del_date) REGEXP '^[0-9]{4}[-/.][0-9]{1,2}[-/.][0-9]{1,2}'
             THEN STR_TO_DATE(SUBSTRING_INDEX(REPLACE(REPLACE(TRIM(o.del_date), '/', '-'), '.', '-'), ' ', 1), '%Y-%c-%e')
        END, '1900-01-01'
      ) <> COALESCE(n.del_date, '1900-01-01')
   OR COALESCE(o.total_cost, -1) <> COALESCE(n.total_cost, -1)
LIMIT 30;

-- 4. 批次汇总表校验（检查少发批次与防膨胀完整性）
SELECT
    COUNT(*)                                                                AS batch_cnt,
    SUM(shipment_count)                                                     AS sum_shipments,
    SUM(CASE WHEN shelved_count + in_transit_count <> shipment_count THEN 1 ELSE 0 END) AS balance_err_cnt,
    SUM(total_short_box)                                                    AS total_short_boxes,
    SUM(total_short_qty)                                                    AS total_short_qty
FROM fba_dw.dws_batch_summary;

-- 抽看少发最多的前 10 个批次
SELECT source_file, shipment_count, shelved_count, total_planned_boxes, total_short_box, short_box_rate, total_cost, is_completed
FROM fba_dw.dws_batch_summary
ORDER BY total_short_box DESC, shipment_count DESC
LIMIT 10;