-- ============================================================================
-- B2-03: DWS + SLA基线 -> 在途货件异常滞留与ETA监控表 (ads_shipment_anomaly_monitor)
-- 特性：三级基线自动回退(warehouse > channel > country)、防过去日期ETA、当日幂等刷新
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
WITH latest_bl AS (
    SELECT *
    FROM fba_dw.ads_logistics_sla_baseline
    WHERE calc_date = (SELECT MAX(calc_date) FROM fba_dw.ads_logistics_sla_baseline)
),
in_transit AS (
    SELECT
        order_num,
        country_name,
        carrier_name,
        COALESCE(channel_name, '')   AS channel_name,
        COALESCE(warehouse_code, '') AS warehouse_code,
        CASE
            WHEN arr_date IS NOT NULL THEN 'ARRIVED_WAIT_DEL'
            WHEN dep_date IS NOT NULL THEN 'SAILING'
            WHEN aw_date  IS NOT NULL THEN 'WAIT_DEP'
            ELSE 'PENDING_SHIP'
        END AS current_stage,
        CASE
            WHEN arr_date IS NOT NULL THEN arr_date
            WHEN dep_date IS NOT NULL THEN dep_date
            WHEN aw_date  IS NOT NULL THEN aw_date
            ELSE NULL
        END AS stage_start_date,
        CASE
            WHEN arr_date IS NOT NULL THEN GREATEST(DATEDIFF(CURDATE(), arr_date), 0)
            WHEN dep_date IS NOT NULL THEN GREATEST(DATEDIFF(CURDATE(), dep_date), 0)
            WHEN aw_date  IS NOT NULL THEN GREATEST(DATEDIFF(CURDATE(), aw_date), 0)
            ELSE NULL
        END AS stalled_days
    FROM fba_dw.dws_shipment_current
    WHERE is_terminal = 0
),
-- 一次关联 + ROW_NUMBER 完成三级基线优先级降级 (warehouse=1 > channel=2 > country=3)
matched_bl AS (
    SELECT
        t.order_num,
        b.stage_metric,
        b.baseline_level,
        b.p50_days,
        b.p75_days,
        ROW_NUMBER() OVER (
            PARTITION BY t.order_num, b.stage_metric
            ORDER BY CASE b.baseline_level
                WHEN 'warehouse' THEN 1
                WHEN 'channel'   THEN 2
                ELSE 3
            END ASC
        ) AS rn
    FROM in_transit t
    JOIN latest_bl b
      ON b.country_name = t.country_name
     AND (
           (b.baseline_level = 'warehouse' AND b.channel_name = t.channel_name AND b.warehouse_code = t.warehouse_code)
        OR (b.baseline_level = 'channel'   AND b.channel_name = t.channel_name AND b.warehouse_code = '')
        OR (b.baseline_level = 'country'   AND b.channel_name = ''             AND b.warehouse_code = '')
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
        t.order_num,
        t.country_name,
        t.carrier_name,
        NULLIF(t.channel_name, '')   AS channel_name,
        NULLIF(t.warehouse_code, '') AS warehouse_code,
        t.current_stage,
        t.stage_start_date,
        t.stalled_days,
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
        CASE
            WHEN t.current_stage = 'ARRIVED_WAIT_DEL' AND b.arr_del_p50 IS NOT NULL
            THEN DATE_ADD(CURDATE(), INTERVAL GREATEST(ROUND(b.arr_del_p50) - t.stalled_days, 2) DAY)
            WHEN t.current_stage = 'SAILING' AND b.dep_arr_p50 IS NOT NULL AND b.arr_del_p50 IS NOT NULL
            THEN DATE_ADD(CURDATE(), INTERVAL (GREATEST(ROUND(b.dep_arr_p50) - t.stalled_days, 2) + ROUND(b.arr_del_p50)) DAY)
            WHEN t.current_stage = 'WAIT_DEP' AND b.ship_dep_p50 IS NOT NULL AND b.dep_arr_p50 IS NOT NULL AND b.arr_del_p50 IS NOT NULL
            THEN DATE_ADD(CURDATE(), INTERVAL (GREATEST(ROUND(b.ship_dep_p50) - t.stalled_days, 2) + ROUND(b.dep_arr_p50) + ROUND(b.arr_del_p50)) DAY)
            ELSE NULL
        END AS predicted_eta
    FROM in_transit t
    LEFT JOIN best_bl b
      ON b.order_num = t.order_num
)
SELECT
    CURDATE()      AS snapshot_date,
    order_num,
    country_name,
    carrier_name,
    channel_name,
    warehouse_code,
    current_stage,
    stage_start_date,
    stalled_days,
    cur_p50        AS baseline_p50,
    CASE
        WHEN stalled_days IS NOT NULL
         AND cur_p50 IS NOT NULL
         AND stalled_days > GREATEST(COALESCE(cur_p75, cur_p50 * 1.3), cur_p50 + 2)
        THEN 1
        ELSE 0
    END            AS is_stalled_anomaly,
    predicted_eta,
    CASE cur_lvl
        WHEN 'warehouse' THEN 'high'
        WHEN 'channel'   THEN 'medium'
        ELSE 'low'
    END            AS eta_confidence
FROM evaluated;

COMMIT;