-- ============================================================================
-- B2-02: DWS -> ADS 月度物流商与渠道成本时效评分卡 (ads_carrier_cost_sla_monthly)
-- 特性：窗口函数计算月度 P50/P75、动态 SLA 准点率、加权公斤单价、事务级全刷幂等
-- ============================================================================

USE fba_dw;

START TRANSACTION;

DELETE FROM fba_dw.ads_carrier_cost_sla_monthly;

INSERT INTO fba_dw.ads_carrier_cost_sla_monthly (
    stat_month,
    country_name,
    carrier_name,
    channel_name,
    shipment_cnt,
    completed_cnt,
    on_time_cnt,
    on_time_rate,
    exception_cnt,
    exception_rate,
    avg_transit_days,
    p50_transit_days,
    p75_transit_days,
    valid_cost_cnt,
    total_weight_kg,
    total_cost,
    weighted_cost_per_kg,
    total_short_box
)
WITH base AS (
    SELECT
        DATE_FORMAT(aw_date, '%Y-%m')                        AS stat_month,
        COALESCE(NULLIF(TRIM(country_name), ''), '未知')     AS country_name,
        COALESCE(NULLIF(TRIM(carrier_code), ''), '')         AS carrier_code,
        COALESCE(NULLIF(TRIM(carrier_name), ''), '未知')     AS carrier_name,
        COALESCE(NULLIF(TRIM(channel_name), ''), '')         AS channel_name,
        total_transit_days,
        has_exception_event,
        weight_kg,
        total_cost,
        total_short_box
    FROM fba_dw.dws_shipment_current
    WHERE aw_date IS NOT NULL
),
-- 1. 计算各渠道历史总时效 P75（至少 3 票完结样本），作为未配置 SLA 目标时的基准
hist_chan_p75 AS (
    SELECT country_name, channel_name, MAX(total_transit_days) AS p75_days
    FROM (
        SELECT
            country_name,
            channel_name,
            total_transit_days,
            ROW_NUMBER() OVER (PARTITION BY country_name, channel_name ORDER BY total_transit_days) AS rn,
            COUNT(*)     OVER (PARTITION BY country_name, channel_name)                             AS grp_cnt
        FROM base
        WHERE total_transit_days IS NOT NULL
          AND channel_name <> ''
    ) t
    WHERE grp_cnt >= 3
      AND rn = CEIL(0.75 * grp_cnt)
    GROUP BY country_name, channel_name
),
-- 2. 国家维度历史总时效 P75 兜底
hist_country_p75 AS (
    SELECT country_name, MAX(total_transit_days) AS p75_days
    FROM (
        SELECT
            country_name,
            total_transit_days,
            ROW_NUMBER() OVER (PARTITION BY country_name ORDER BY total_transit_days) AS rn,
            COUNT(*)     OVER (PARTITION BY country_name)                             AS grp_cnt
        FROM base
        WHERE total_transit_days IS NOT NULL
    ) t
    WHERE rn = CEIL(0.75 * grp_cnt)
    GROUP BY country_name
),
-- 3. 关联目标时效：人工配置(渠道级 > 物流商级) > 历史渠道P75 > 历史国家P75
enriched AS (
    SELECT
        b.*,
        COALESCE(
            cc_ch.sla_target_days,
            cc_ca.sla_target_days,
            ch_p75.p75_days,
            ct_p75.p75_days
        ) AS sla_target_days
    FROM base b
    LEFT JOIN fba_dw.dim_carrier_channel cc_ch
      ON cc_ch.carrier_code = b.carrier_code
     AND cc_ch.channel_name = b.channel_name
     AND b.channel_name <> ''
    LEFT JOIN fba_dw.dim_carrier_channel cc_ca
      ON cc_ca.carrier_code = b.carrier_code
     AND cc_ca.channel_name = ''
    LEFT JOIN hist_chan_p75 ch_p75
      ON ch_p75.country_name = b.country_name
     AND ch_p75.channel_name = b.channel_name
    LEFT JOIN hist_country_p75 ct_p75
      ON ct_p75.country_name = b.country_name
),
-- 4. 窗口函数计算月度分组内 P50 与 P75
monthly_pct AS (
    SELECT
        stat_month,
        country_name,
        carrier_name,
        channel_name,
        MAX(CASE WHEN rn = CEIL(0.50 * grp_cnt) THEN total_transit_days END) AS p50_transit_days,
        MAX(CASE WHEN rn = CEIL(0.75 * grp_cnt) THEN total_transit_days END) AS p75_transit_days
    FROM (
        SELECT
            stat_month,
            country_name,
            carrier_name,
            channel_name,
            total_transit_days,
            ROW_NUMBER() OVER (
                PARTITION BY stat_month, country_name, carrier_name, channel_name
                ORDER BY total_transit_days
            ) AS rn,
            COUNT(*) OVER (
                PARTITION BY stat_month, country_name, carrier_name, channel_name
            ) AS grp_cnt
        FROM base
        WHERE total_transit_days IS NOT NULL
    ) r
    GROUP BY stat_month, country_name, carrier_name, channel_name
),
-- 5. 月度指标聚合
monthly_agg AS (
    SELECT
        stat_month,
        country_name,
        carrier_name,
        channel_name,
        COUNT(*) AS shipment_cnt,
        SUM(CASE WHEN total_transit_days IS NOT NULL THEN 1 ELSE 0 END) AS completed_cnt,
        SUM(
            CASE
                WHEN total_transit_days IS NOT NULL
                 AND sla_target_days IS NOT NULL
                 AND total_transit_days <= sla_target_days
                THEN 1 ELSE 0
            END
        ) AS on_time_cnt,
        SUM(has_exception_event) AS exception_cnt,
        ROUND(AVG(total_transit_days), 2) AS avg_transit_days,
        SUM(CASE WHEN weight_kg > 0 AND total_cost > 0 THEN 1 ELSE 0 END) AS valid_cost_cnt,
        ROUND(SUM(CASE WHEN weight_kg > 0 AND total_cost > 0 THEN weight_kg ELSE 0 END), 2) AS total_weight_kg,
        ROUND(SUM(CASE WHEN weight_kg > 0 AND total_cost > 0 THEN total_cost ELSE 0 END), 2) AS total_cost,
        COALESCE(SUM(total_short_box), 0) AS total_short_box
    FROM enriched
    GROUP BY stat_month, country_name, carrier_name, channel_name
)
SELECT
    a.stat_month,
    a.country_name,
    a.carrier_name,
    a.channel_name,
    a.shipment_cnt,
    a.completed_cnt,
    a.on_time_cnt,
    ROUND(a.on_time_cnt / NULLIF(a.completed_cnt, 0), 4)       AS on_time_rate,
    a.exception_cnt,
    ROUND(a.exception_cnt / NULLIF(a.shipment_cnt, 0), 4)      AS exception_rate,
    a.avg_transit_days,
    p.p50_transit_days,
    p.p75_transit_days,
    a.valid_cost_cnt,
    a.total_weight_kg,
    a.total_cost,
    ROUND(a.total_cost / NULLIF(a.total_weight_kg, 0), 2)      AS weighted_cost_per_kg,
    a.total_short_box
FROM monthly_agg a
LEFT JOIN monthly_pct p
  ON p.stat_month   = a.stat_month
 AND p.country_name = a.country_name
 AND p.carrier_name = a.carrier_name
 AND p.channel_name = a.channel_name;

COMMIT;