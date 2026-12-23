-- ============================================================================
-- 双轨并行期新旧库逐票对账脚本 (fba_dw vs fba_tracking)
-- 用途：验证 manual_excel_importer + 每日 ELT 执行后，新旧库 0 差异
-- ============================================================================

WITH legacy_norm AS (
    SELECT
        TRIM(order_num) AS order_num,
        TRIM(latest_status) AS legacy_status,
        STR_TO_DATE(REPLACE(NULLIF(TRIM(aw_date), ''),  '-', '/'), '%Y/%c/%e') AS legacy_aw_date,
        STR_TO_DATE(REPLACE(NULLIF(TRIM(dep_date), ''), '-', '/'), '%Y/%c/%e') AS legacy_dep_date,
        STR_TO_DATE(REPLACE(NULLIF(TRIM(arr_date), ''), '-', '/'), '%Y/%c/%e') AS legacy_arr_date,
        STR_TO_DATE(REPLACE(NULLIF(TRIM(del_date), ''), '-', '/'), '%Y/%c/%e') AS legacy_del_date,
        ROUND(COALESCE(total_cost, 0), 2) AS legacy_total_cost
    FROM fba_tracking.dws_fba_shipment_current
),
new_norm AS (
    SELECT
        order_num,
        latest_status AS new_status,
        aw_date AS new_aw_date,
        dep_date AS new_dep_date,
        arr_date AS new_arr_date,
        del_date AS new_del_date,
        ROUND(COALESCE(total_cost, 0), 2) AS new_total_cost
    FROM fba_dw.dws_shipment_current
),
joined AS (
    SELECT
        l.order_num,
        'BOTH' AS exist_flag,
        l.legacy_status, n.new_status,
        l.legacy_aw_date, n.new_aw_date,
        l.legacy_dep_date, n.new_dep_date,
        l.legacy_arr_date, n.new_arr_date,
        l.legacy_del_date, n.new_del_date,
        l.legacy_total_cost, n.new_total_cost
    FROM legacy_norm l
    INNER JOIN new_norm n ON l.order_num = n.order_num
    UNION ALL
    SELECT
        l.order_num,
        'ONLY_LEGACY' AS exist_flag,
        l.legacy_status, NULL,
        l.legacy_aw_date, NULL,
        l.legacy_dep_date, NULL,
        l.legacy_arr_date, NULL,
        l.legacy_del_date, NULL,
        l.legacy_total_cost, NULL
    FROM legacy_norm l
    LEFT JOIN new_norm n ON l.order_num = n.order_num
    WHERE n.order_num IS NULL
    UNION ALL
    SELECT
        n.order_num,
        'ONLY_NEW' AS exist_flag,
        NULL, n.new_status,
        NULL, n.new_aw_date,
        NULL, n.new_dep_date,
        NULL, n.new_arr_date,
        NULL, n.new_del_date,
        NULL, n.new_total_cost
    FROM new_norm n
    LEFT JOIN legacy_norm l ON n.order_num = l.order_num
    WHERE l.order_num IS NULL
)
-- 1. 汇总统计（理想结果：diff_cnt = 0）
SELECT
    COUNT(*) AS total_checked,
    SUM(CASE WHEN exist_flag = 'ONLY_LEGACY' THEN 1 ELSE 0 END) AS only_legacy_cnt,
    SUM(CASE WHEN exist_flag = 'ONLY_NEW'    THEN 1 ELSE 0 END) AS only_new_cnt,
    SUM(
        CASE WHEN exist_flag <> 'BOTH'
               OR NOT (legacy_status <=> new_status)
               OR NOT (legacy_aw_date <=> new_aw_date)
               OR NOT (legacy_dep_date <=> new_dep_date)
               OR NOT (legacy_arr_date <=> new_arr_date)
               OR NOT (legacy_del_date <=> new_del_date)
               OR ABS(COALESCE(legacy_total_cost, 0) - COALESCE(new_total_cost, 0)) > 0.05
             THEN 1 ELSE 0 END
    ) AS diff_cnt
FROM joined;

-- 2. 差异明细（仅展示存在偏差的货件）
WITH legacy_norm AS (
    SELECT
        TRIM(order_num) AS order_num,
        TRIM(latest_status) AS legacy_status,
        STR_TO_DATE(REPLACE(NULLIF(TRIM(aw_date), ''),  '-', '/'), '%Y/%c/%e') AS legacy_aw_date,
        STR_TO_DATE(REPLACE(NULLIF(TRIM(dep_date), ''), '-', '/'), '%Y/%c/%e') AS legacy_dep_date,
        STR_TO_DATE(REPLACE(NULLIF(TRIM(arr_date), ''), '-', '/'), '%Y/%c/%e') AS legacy_arr_date,
        STR_TO_DATE(REPLACE(NULLIF(TRIM(del_date), ''), '-', '/'), '%Y/%c/%e') AS legacy_del_date,
        ROUND(COALESCE(total_cost, 0), 2) AS legacy_total_cost
    FROM fba_tracking.dws_fba_shipment_current
)
SELECT
    l.order_num,
    l.legacy_status, n.latest_status AS new_status,
    l.legacy_aw_date, n.aw_date AS new_aw_date,
    l.legacy_dep_date, n.dep_date AS new_dep_date,
    l.legacy_arr_date, n.arr_date AS new_arr_date,
    l.legacy_del_date, n.del_date AS new_del_date,
    l.legacy_total_cost, ROUND(COALESCE(n.total_cost, 0), 2) AS new_total_cost
FROM legacy_norm l
LEFT JOIN fba_dw.dws_shipment_current n ON l.order_num = n.order_num
WHERE n.order_num IS NULL
   OR NOT (l.legacy_status <=> n.latest_status)
   OR NOT (l.legacy_aw_date <=> n.aw_date)
   OR NOT (l.legacy_dep_date <=> n.dep_date)
   OR NOT (l.legacy_arr_date <=> n.arr_date)
   OR NOT (l.legacy_del_date <=> n.del_date)
   OR ABS(l.legacy_total_cost - ROUND(COALESCE(n.total_cost, 0), 2)) > 0.05
ORDER BY l.order_num;