-- ============================================================================
-- B2-03 / ADS 层：在途货件滞留异常监控与动态 ETA 预测 (当日幂等，保留历史快照)
-- 新增阶段：DELIVERED_WAIT_SHELF（已送达但尚未上架，滞留阈值 14 天）
-- ============================================================================
USE fba_dw;

START TRANSACTION;

DELETE FROM fba_dw.ads_shipment_anomaly_monitor
WHERE snapshot_date = CURDATE();

INSERT INTO fba_dw.ads_shipment_anomaly_monitor (
    snapshot_date,
    order_num,
    country_name,
    carrier_name,
    channel_name,
    warehouse_code,
    current_stage,
    stage_start_date,
    stalled_days,
    baseline_p50,
    is_stalled_anomaly,
    predicted_eta,
    eta_confidence
)
WITH in_transit AS (
    SELECT
        order_num,
        country_name,
        carrier_name,
        COALESCE(channel_name, '')   AS channel_name,
        COALESCE(warehouse_code, '') AS warehouse_code,
        aw_date,
        dep_date,
        arr_date,
        del_date,
        CASE
            WHEN del_date IS NOT NULL THEN 'DELIVERED_WAIT_SHELF'
            WHEN arr_date IS NOT NULL THEN 'ARRIVED_WAIT_DEL'
            WHEN dep_date IS NOT NULL THEN 'SAILING'
            WHEN aw_date  IS NOT NULL THEN 'WAIT_DEP'
            ELSE 'PENDING_SHIP'
        END AS current_stage,
        CASE
            WHEN del_date IS NOT NULL THEN del_date
            WHEN arr_date IS NOT NULL THEN arr_date
            WHEN dep_date IS NOT NULL THEN dep_date
            WHEN aw_date  IS NOT NULL THEN aw_date
            ELSE NULL
        END AS stage_start_date
    FROM fba_dw.dws_shipment_current
    WHERE is_terminal = 0
),
latest_bl AS (
    SELECT *
    FROM fba_dw.ads_logistics_sla_baseline
    WHERE calc_date = (SELECT MAX(calc_date) FROM fba_dw.ads_logistics_sla_baseline)
),
matched_bl AS (
    SELECT
        t.order_num,
        b.stage_metric,
        b.p50_days,
        b.p75_days,
        b.baseline_level,
        ROW_NUMBER() OVER (
            PARTITION BY t.order_num, b.stage_metric
            ORDER BY
                CASE b.baseline_level
                    WHEN 'warehouse' THEN 1
                    WHEN 'channel'   THEN 2
                    WHEN 'country'   THEN 3
                    ELSE 4
                END
        ) AS rn
    FROM in_transit t
    INNER JOIN latest_bl b
        ON b.country_name = t.country_name
       AND (
           (b.baseline_level = 'warehouse' AND b.channel_name = t.channel_name AND b.warehouse_code = t.warehouse_code)
           OR (b.baseline_level = 'channel' AND b.channel_name = t.channel_name AND b.warehouse_code = '')
           OR (b.baseline_level = 'country' AND b.channel_name = '' AND b.warehouse_code = '')
       )
),
best_bl AS (
    SELECT
        order_num,
        MAX(CASE WHEN stage_metric = 'ship_dep' THEN p50_days END)       AS ship_dep_p50,
        MAX(CASE WHEN stage_metric = 'ship_dep' THEN p75_days END)       AS ship_dep_p75,
        MAX(CASE WHEN stage_metric = 'ship_dep' THEN baseline_level END) AS ship_dep_lvl,
        MAX(CASE WHEN stage_metric = 'dep_arr'  THEN p50_days END)       AS dep_arr_p50,
        MAX(CASE WHEN stage_metric = 'dep_arr'  THEN p75_days END)       AS dep_arr_p75,
        MAX(CASE WHEN stage_metric = 'dep_arr'  THEN baseline_level END) AS dep_arr_lvl,
        MAX(CASE WHEN stage_metric = 'arr_del'  THEN p50_days END)       AS arr_del_p50,
        MAX(CASE WHEN stage_metric = 'arr_del'  THEN p75_days END)       AS arr_del_p75,
        MAX(CASE WHEN stage_metric = 'arr_del'  THEN baseline_level END) AS arr_del_lvl
    FROM matched_bl
    WHERE rn = 1
    GROUP BY order_num
),
evaluated AS (
    SELECT
        t.*,
        CASE
            WHEN t.stage_start_date IS NOT NULL
                THEN GREATEST(DATEDIFF(CURDATE(), t.stage_start_date), 0)
            ELSE NULL
        END AS stalled_days,
        CASE t.current_stage
            WHEN 'ARRIVED_WAIT_DEL' THEN b.arr_del_p50
            WHEN 'SAILING'          THEN b.dep_arr_p50
            WHEN 'WAIT_DEP'         THEN b.ship_dep_p50
            ELSE NULL
        END AS cur_p50,
        CASE t.current_stage
            WHEN 'ARRIVED_WAIT_DEL' THEN b.arr_del_p75
            WHEN 'SAILING'          THEN b.dep_arr_p75
            WHEN 'WAIT_DEP'         THEN b.ship_dep_p75
            ELSE NULL
        END AS cur_p75,
        CASE t.current_stage
            WHEN 'ARRIVED_WAIT_DEL' THEN b.arr_del_lvl
            WHEN 'SAILING'          THEN b.dep_arr_lvl
            WHEN 'WAIT_DEP'         THEN b.ship_dep_lvl
            ELSE NULL
        END AS cur_lvl,
        b.ship_dep_p50,
        b.dep_arr_p50,
        b.arr_del_p50
    FROM in_transit t
    LEFT JOIN best_bl b ON t.order_num = b.order_num
)
SELECT
    CURDATE() AS snapshot_date,
    order_num,
    country_name,
    carrier_name,
    NULLIF(channel_name, '')   AS channel_name,
    NULLIF(warehouse_code, '') AS warehouse_code,
    current_stage,
    stage_start_date,
    stalled_days,
    cur_p50 AS baseline_p50,
    CASE
        WHEN current_stage = 'DELIVERED_WAIT_SHELF'
            THEN CASE WHEN stalled_days IS NOT NULL AND stalled_days > 14 THEN 1 ELSE 0 END
        WHEN stalled_days IS NOT NULL
             AND cur_p50 IS NOT NULL
             AND stalled_days > GREATEST(COALESCE(cur_p75, cur_p50 * 1.3), cur_p50 + 2)
            THEN 1
        ELSE 0
    END AS is_stalled_anomaly,
    CASE
        WHEN current_stage = 'DELIVERED_WAIT_SHELF' THEN del_date
        WHEN current_stage = 'ARRIVED_WAIT_DEL' AND arr_del_p50 IS NOT NULL
            THEN DATE_ADD(CURDATE(), INTERVAL CAST(GREATEST(ROUND(arr_del_p50) - stalled_days, 2) AS SIGNED) DAY)
        WHEN current_stage = 'SAILING' AND dep_arr_p50 IS NOT NULL AND arr_del_p50 IS NOT NULL
            THEN DATE_ADD(CURDATE(), INTERVAL CAST(GREATEST(ROUND(dep_arr_p50) - stalled_days, 2) + ROUND(arr_del_p50) AS SIGNED) DAY)
        WHEN current_stage = 'WAIT_DEP' AND ship_dep_p50 IS NOT NULL AND dep_arr_p50 IS NOT NULL AND arr_del_p50 IS NOT NULL
            THEN DATE_ADD(CURDATE(), INTERVAL CAST(GREATEST(ROUND(ship_dep_p50) - stalled_days, 2) + ROUND(dep_arr_p50) + ROUND(arr_del_p50) AS SIGNED) DAY)
        ELSE NULL
    END AS predicted_eta,
    CASE
        WHEN current_stage = 'DELIVERED_WAIT_SHELF' THEN 'high'
        WHEN cur_lvl = 'warehouse' THEN 'high'
        WHEN cur_lvl = 'channel'   THEN 'medium'
        ELSE 'low'
    END AS eta_confidence
FROM evaluated;

COMMIT;