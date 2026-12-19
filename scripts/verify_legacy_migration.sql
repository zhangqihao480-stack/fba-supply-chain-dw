-- ============================================================================
-- A4-02: 历史迁移对账与质量核验脚本
-- ============================================================================

-- 1. 五张表新旧行数总对账
SELECT '1_ODS原始轨迹' AS check_item,
       (SELECT COUNT(*) FROM fba_tracking.ods_fba_raw)               AS old_cnt,
       (SELECT COUNT(*) FROM fba_dw.ods_logistics_track_raw)         AS new_cnt
UNION ALL
SELECT '2_DWD轨迹明细',
       (SELECT COUNT(*) FROM fba_tracking.dwd_fba_tracking_detail),
       (SELECT COUNT(*) FROM fba_dw.dwd_logistics_track_event)
UNION ALL
SELECT '3_DWD装箱明细',
       (SELECT COUNT(*) FROM fba_tracking.shipment_items),
       (SELECT COUNT(*) FROM fba_dw.dwd_shipment_item_detail)
UNION ALL
SELECT '4_DWD人工台账',
       (SELECT COUNT(*) FROM fba_tracking.dws_fba_shipment_current),
       (SELECT COUNT(*) FROM fba_dw.dwd_shipment_manual_ext)
UNION ALL
SELECT '5_META同步日志',
       (SELECT COUNT(*) FROM fba_tracking.dws_sync_log),
       (SELECT COUNT(*) FROM fba_dw.meta_etl_job_log WHERE step_name = 'legacy_dws_sync')
UNION ALL
SELECT '6_DIM_SKU种子(仅供参考)',
       (SELECT COUNT(DISTINCT store, sku) FROM fba_tracking.shipment_items),
       (SELECT COUNT(*) FROM fba_dw.dim_sku);

-- 2. 检查是否有未映射状态码 (目标: 0 行)
SELECT track_code, track_name, COUNT(*) AS cnt
FROM fba_dw.dwd_logistics_track_event
WHERE std_stage = 'UNMAPPED'
GROUP BY track_code, track_name;

-- 3. 检查 6 阶段分布 + TA 是否绝无误判为 DELIVERED
SELECT std_stage, COUNT(*) AS event_cnt, COUNT(DISTINCT order_num) AS shipment_cnt
FROM fba_dw.dwd_logistics_track_event
GROUP BY std_stage
ORDER BY event_cnt DESC;

-- 4. 检查是否有未匹配到 dim_carrier_channel 的物流商名 (目标: 0 行)
SELECT carrier_name, COUNT(*) AS cnt
FROM fba_dw.dwd_shipment_manual_ext
WHERE carrier_name IS NOT NULL AND carrier_code IS NULL
GROUP BY carrier_name;

-- 5. 检查是否出现非空却解析失败的脏日期字符串 (目标: 0 行)
SELECT order_num, aw_date, dep_date, arr_date, del_date, amazon_eta
FROM fba_tracking.dws_fba_shipment_current
WHERE (NULLIF(TRIM(aw_date), '') IS NOT NULL    AND TRIM(aw_date)    NOT REGEXP '^[0-9]{4}[-/.][0-9]{1,2}[-/.][0-9]{1,2}')
   OR (NULLIF(TRIM(dep_date), '') IS NOT NULL   AND TRIM(dep_date)   NOT REGEXP '^[0-9]{4}[-/.][0-9]{1,2}[-/.][0-9]{1,2}')
   OR (NULLIF(TRIM(arr_date), '') IS NOT NULL   AND TRIM(arr_date)   NOT REGEXP '^[0-9]{4}[-/.][0-9]{1,2}[-/.][0-9]{1,2}')
   OR (NULLIF(TRIM(del_date), '') IS NOT NULL   AND TRIM(del_date)   NOT REGEXP '^[0-9]{4}[-/.][0-9]{1,2}[-/.][0-9]{1,2}')
   OR (NULLIF(TRIM(amazon_eta), '') IS NOT NULL AND TRIM(amazon_eta) NOT REGEXP '^[0-9]{4}[-/.][0-9]{1,2}[-/.][0-9]{1,2}')
LIMIT 20;

-- 6. 检查铭志在途件是否已放行（manual_status 应为 NULL，不被锁死）
SELECT carrier_code, manual_status, COUNT(*) AS cnt
FROM fba_dw.dwd_shipment_manual_ext
GROUP BY carrier_code, manual_status
ORDER BY carrier_code, cnt DESC;

SELECT store_name, COUNT(DISTINCT sku) AS sku_cnt
FROM fba_dw.dwd_shipment_item_detail
WHERE store_name IS NULL
   OR store_name NOT IN (SELECT store_name FROM fba_dw.dim_store)
GROUP BY store_name;