-- ============================================================================
-- B2-05: ADS 三张集市表与 23 列导出视图验收脚本
-- ============================================================================

-- 1. 总行数与视图列数核验
SELECT 'ads_logistics_sla_baseline'   AS obj_name, COUNT(*) AS row_cnt FROM fba_dw.ads_logistics_sla_baseline
UNION ALL
SELECT 'ads_carrier_cost_sla_monthly',             COUNT(*)            FROM fba_dw.ads_carrier_cost_sla_monthly
UNION ALL
SELECT 'ads_shipment_anomaly_monitor',             COUNT(*)            FROM fba_dw.ads_shipment_anomaly_monitor
UNION ALL
SELECT 'vw_ads_shipment_export_23col(rows)',       COUNT(*)            FROM fba_dw.vw_ads_shipment_export_23col
UNION ALL
SELECT 'vw_ads_shipment_export_23col(cols)',       COUNT(*)            FROM information_schema.columns
WHERE table_schema = 'fba_dw' AND table_name = 'vw_ads_shipment_export_23col';

-- 2. 三级基线覆盖情况（按层级与阶段）
SELECT baseline_level, stage_metric, COUNT(*) AS group_cnt, ROUND(AVG(p50_days), 1) AS avg_p50
FROM fba_dw.ads_logistics_sla_baseline
WHERE calc_date = (SELECT MAX(calc_date) FROM fba_dw.ads_logistics_sla_baseline)
GROUP BY baseline_level, stage_metric
ORDER BY FIELD(baseline_level, 'warehouse', 'channel', 'country'), stage_metric;

-- 3. 月度评分卡抽检（近半年按票数倒序）
SELECT stat_month, country_name, carrier_name, channel_name,
       shipment_cnt, completed_cnt, on_time_rate, exception_rate,
       p50_transit_days, p75_transit_days, weighted_cost_per_kg
FROM fba_dw.ads_carrier_cost_sla_monthly
ORDER BY stat_month DESC, shipment_cnt DESC
LIMIT 15;

-- 4. 在途滞留异常监控抽检（优先看标红滞留件）
SELECT order_num, country_name, carrier_name, channel_name, warehouse_code,
       current_stage, stage_start_date, stalled_days, baseline_p50,
       is_stalled_anomaly, predicted_eta, eta_confidence
FROM fba_dw.ads_shipment_anomaly_monitor
WHERE snapshot_date = CURDATE()
ORDER BY is_stalled_anomaly DESC, stalled_days DESC
LIMIT 15;