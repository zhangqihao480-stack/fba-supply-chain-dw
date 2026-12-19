-- ============================================================================
-- A4-01: 历史数据无损幂等迁移脚本（fba_tracking -> fba_dw）
-- 特性：100% 幂等，支持现在建开发快照跑第1次、上线割接前追平跑第2次
-- 顺序：ODS -> DWD轨迹 -> DWD装箱明细 -> DWD人工与历史台账 -> META日志 -> DIM_SKU种子
-- ============================================================================

USE fba_dw;

-- ----------------------------------------------------------------------------
-- Step 1: 迁移 ODS 原始轨迹快照 (fba_tracking.ods_fba_raw -> ods_logistics_track_raw)
-- ----------------------------------------------------------------------------
INSERT INTO fba_dw.ods_logistics_track_raw (
    carrier_code,
    ingest_source,
    order_num,
    payload_hash,
    raw_payload,
    sync_batch,
    biz_date,
    ingested_at
)
SELECT
    'mingzhi'                                                                             AS carrier_code,
    'legacy_mig'                                                                          AS ingest_source,
    TRIM(r.order_num) COLLATE utf8mb4_unicode_ci                                          AS order_num,
    MD5(CAST(r.raw_json AS CHAR))                                                         AS payload_hash,
    CAST(r.raw_json AS JSON)                                                              AS raw_payload,
    COALESCE(NULLIF(TRIM(r.sync_batch), ''), DATE_FORMAT(r.created_at, '%Y%m%d_%H%i%s'))  AS sync_batch,
    COALESCE(DATE(r.created_at), CURDATE())                                               AS biz_date,
    COALESCE(r.created_at, CURRENT_TIMESTAMP)                                             AS ingested_at
FROM fba_tracking.ods_fba_raw r
WHERE r.raw_json IS NOT NULL
  AND JSON_VALID(r.raw_json) = 1
  AND NOT EXISTS (
      SELECT 1
      FROM fba_dw.ods_logistics_track_raw t
      WHERE t.carrier_code = 'mingzhi'
        AND t.order_num    = TRIM(r.order_num) COLLATE utf8mb4_unicode_ci
        AND t.sync_batch   = COALESCE(NULLIF(TRIM(r.sync_batch), ''), DATE_FORMAT(r.created_at, '%Y%m%d_%H%i%s')) COLLATE utf8mb4_unicode_ci
        AND t.payload_hash = MD5(CAST(r.raw_json AS CHAR)) COLLATE utf8mb4_unicode_ci
        AND t.ingested_at  = COALESCE(r.created_at, CURRENT_TIMESTAMP)
  );


-- ----------------------------------------------------------------------------
-- Step 2: 迁移 DWD 轨迹明细并做 6 阶段映射 (dwd_fba_tracking_detail -> dwd_logistics_track_event)
-- ----------------------------------------------------------------------------
INSERT INTO fba_dw.dwd_logistics_track_event (
    order_num,
    carrier_code,
    order_id,
    warehouse_code,
    product_name,
    country_code,
    tracking_num,
    track_code,
    track_name,
    std_stage,
    location,
    description,
    event_time,
    sync_batch,
    created_at
)
SELECT *
FROM (
    SELECT
        TRIM(d.order_num) COLLATE utf8mb4_unicode_ci                                          AS order_num,
        'mingzhi'                                                                             AS carrier_code,
        d.order_id                                                                            AS order_id,
        NULLIF(TRIM(d.warehouse_code), '') COLLATE utf8mb4_unicode_ci                         AS warehouse_code,
        NULLIF(TRIM(d.product_name), '') COLLATE utf8mb4_unicode_ci                           AS product_name,
        NULLIF(TRIM(d.country_code), '') COLLATE utf8mb4_unicode_ci                           AS country_code,
        NULLIF(TRIM(d.tracking_num), '') COLLATE utf8mb4_unicode_ci                           AS tracking_num,
        UPPER(TRIM(d.track_code)) COLLATE utf8mb4_unicode_ci                                  AS track_code,
        NULLIF(TRIM(d.track_name), '') COLLATE utf8mb4_unicode_ci                             AS track_name,
        COALESCE(
            m_exact.std_stage,
            (
                SELECT m_kw.std_stage
                FROM fba_dw.dim_carrier_event_mapping m_kw
                WHERE m_kw.carrier_code = '*'
                  AND m_kw.match_type   = 'keyword'
                  AND m_kw.is_active    = 1
                  AND CONCAT_WS(' ', COALESCE(d.track_name, ''), COALESCE(d.description, '')) COLLATE utf8mb4_unicode_ci
                      LIKE CONCAT('%', m_kw.raw_pattern, '%')
                ORDER BY m_kw.priority ASC
                LIMIT 1
            ),
            'UNMAPPED'
        )                                                                                     AS std_stage,
        NULLIF(NULLIF(TRIM(d.location), ''), 'None') COLLATE utf8mb4_unicode_ci               AS location,
        NULLIF(
            TRIM(REGEXP_REPLACE(COALESCE(d.description, ''), '^None[[:space:]:：,-]*', '')),
            ''
        ) COLLATE utf8mb4_unicode_ci                                                          AS description,
        CAST(d.event_time AS DATETIME)                                                        AS event_time,
        COALESCE(NULLIF(TRIM(d.sync_batch), ''), 'legacy_mig') COLLATE utf8mb4_unicode_ci     AS sync_batch,
        COALESCE(d.created_at, CURRENT_TIMESTAMP)                                             AS created_at
    FROM fba_tracking.dwd_fba_tracking_detail d
    LEFT JOIN fba_dw.dim_carrier_event_mapping m_exact
      ON m_exact.carrier_code = 'mingzhi'
     AND m_exact.match_type   = 'exact_code'
     AND m_exact.is_active    = 1
     AND m_exact.raw_pattern  = UPPER(TRIM(d.track_code)) COLLATE utf8mb4_unicode_ci
    WHERE d.event_time IS NOT NULL
      AND NULLIF(TRIM(d.order_num), '') IS NOT NULL
      AND NULLIF(TRIM(d.track_code), '') IS NOT NULL
) AS src
ON DUPLICATE KEY UPDATE
    order_id       = src.order_id,
    warehouse_code = src.warehouse_code,
    product_name   = src.product_name,
    country_code   = src.country_code,
    tracking_num   = src.tracking_num,
    track_name     = src.track_name,
    std_stage      = src.std_stage,
    location       = src.location,
    description    = src.description;


-- ----------------------------------------------------------------------------
-- Step 3: 迁移 DWD 批次装箱与少发明细 (shipment_items -> dwd_shipment_item_detail)
-- 口径校验：旧库 shipment_items.boxes 已扣减少发箱数(即实发箱数)，故计划箱数 = boxes + short_box
-- ----------------------------------------------------------------------------
INSERT INTO fba_dw.dwd_shipment_item_detail (
    order_num,
    store_name,
    sku,
    declared_qty,
    shipped_qty,
    pieces_per_box,
    planned_boxes,
    short_box,
    actual_boxes,
    short_qty,
    source_file
)
SELECT *
FROM (
    SELECT
        TRIM(i.order_num) COLLATE utf8mb4_unicode_ci                            AS order_num,
        NULLIF(TRIM(i.store), '') COLLATE utf8mb4_unicode_ci                    AS store_name,
        TRIM(i.sku) COLLATE utf8mb4_unicode_ci                                  AS sku,
        COALESCE(i.declared_qty, 0)                                             AS declared_qty,
        NULL                                                                    AS shipped_qty,
        COALESCE(i.pieces_per_box, 0)                                           AS pieces_per_box,
        COALESCE(i.boxes, 0) + COALESCE(i.short_box, 0)                         AS planned_boxes,
        COALESCE(i.short_box, 0)                                                AS short_box,
        COALESCE(i.boxes, 0)                                                    AS actual_boxes,
        ROUND(COALESCE(i.short_box, 0) * COALESCE(i.pieces_per_box, 0))         AS short_qty,
        NULLIF(TRIM(i.source_file), '') COLLATE utf8mb4_unicode_ci              AS source_file
    FROM fba_tracking.shipment_items i
    WHERE NULLIF(TRIM(i.order_num), '') IS NOT NULL
      AND NULLIF(TRIM(i.sku), '') IS NOT NULL
) AS src
ON DUPLICATE KEY UPDATE
    store_name     = src.store_name,
    declared_qty   = src.declared_qty,
    pieces_per_box = src.pieces_per_box,
    planned_boxes  = src.planned_boxes,
    short_box      = src.short_box,
    actual_boxes   = src.actual_boxes,
    short_qty      = src.short_qty,
    source_file    = src.source_file;


-- ----------------------------------------------------------------------------
-- Step 4: 迁移旧台账至 DWD 人工扩展表 (dws_fba_shipment_current -> dwd_shipment_manual_ext)
-- 注意：必须在 Step 2 之后执行，以便对照 dwd_logistics_track_event 防止铭志在途件被锁死
-- ----------------------------------------------------------------------------
INSERT INTO fba_dw.dwd_shipment_manual_ext (
    order_num,
    warehouse_code,
    country_name,
    channel_name,
    carrier_code,
    carrier_name,
    manual_aw_date,
    manual_dep_date,
    manual_arr_date,
    manual_del_date,
    manual_status,
    manual_dynamic,
    amazon_eta,
    weight_kg,
    unit_price,
    legacy_total_cost,
    updated_by
)
SELECT *
FROM (
    SELECT
        p.order_num,
        p.warehouse_code,
        p.country_name,
        p.channel_name,
        p.carrier_code,
        p.carrier_name,
        CASE
            WHEN COALESCE(p.carrier_code, '') <> 'mingzhi' OR p.track_cnt = 0 THEN p.parsed_aw_date
            WHEN p.parsed_aw_date IS NOT NULL AND (p.auto_aw_date IS NULL OR p.parsed_aw_date <> p.auto_aw_date) THEN p.parsed_aw_date
            ELSE NULL
        END AS manual_aw_date,
        CASE
            WHEN COALESCE(p.carrier_code, '') <> 'mingzhi' OR p.track_cnt = 0 THEN p.parsed_dep_date
            WHEN p.parsed_dep_date IS NOT NULL AND (p.auto_dep_date IS NULL OR p.parsed_dep_date <> p.auto_dep_date) THEN p.parsed_dep_date
            ELSE NULL
        END AS manual_dep_date,
        CASE
            WHEN COALESCE(p.carrier_code, '') <> 'mingzhi' OR p.track_cnt = 0 THEN p.parsed_arr_date
            WHEN p.parsed_arr_date IS NOT NULL AND (p.auto_arr_date IS NULL OR p.parsed_arr_date <> p.auto_arr_date) THEN p.parsed_arr_date
            ELSE NULL
        END AS manual_arr_date,
        CASE
            WHEN COALESCE(p.carrier_code, '') <> 'mingzhi' OR p.track_cnt = 0 THEN p.parsed_del_date
            WHEN p.parsed_del_date IS NOT NULL AND (p.auto_del_date IS NULL OR p.parsed_del_date <> p.auto_del_date) THEN p.parsed_del_date
            ELSE NULL
        END AS manual_del_date,
        CASE
            WHEN p.latest_status IN ('上架', '索赔成功') THEN p.latest_status
            WHEN COALESCE(p.carrier_code, '') <> 'mingzhi' THEN p.latest_status
            WHEN p.auto_del_date IS NOT NULL AND p.latest_status = '在途' THEN '在途'
            ELSE NULL
        END AS manual_status,
        CASE
            WHEN p.track_cnt = 0 THEN p.latest_dynamic
            ELSE NULL
        END AS manual_dynamic,
        p.parsed_amazon_eta AS amazon_eta,
        p.weight_kg,
        p.unit_price,
        p.total_cost        AS legacy_total_cost,
        'legacy_mig'        AS updated_by
    FROM (
        SELECT
            TRIM(s.order_num) COLLATE utf8mb4_unicode_ci                           AS order_num,
            NULLIF(TRIM(s.warehouse_code), '') COLLATE utf8mb4_unicode_ci          AS warehouse_code,
            COALESCE(
                NULLIF(TRIM(s.country_name), '') COLLATE utf8mb4_unicode_ci,
                CASE UPPER(TRIM(s.country_code)) COLLATE utf8mb4_unicode_ci
                    WHEN 'US' THEN '美国'
                    WHEN 'CA' THEN '加拿大'
                    WHEN 'MX' THEN '墨西哥'
                    WHEN 'BR' THEN '巴西'
                    ELSE NULLIF(TRIM(s.country_code), '') COLLATE utf8mb4_unicode_ci
                END
            )                                                                      AS country_name,
            NULLIF(TRIM(s.channel), '') COLLATE utf8mb4_unicode_ci                 AS channel_name,
            COALESCE(
                c.carrier_code,
                CASE WHEN COALESCE(ta.track_cnt, 0) > 0 THEN 'mingzhi' ELSE NULL END
            )                                                                      AS carrier_code,
            COALESCE(
                NULLIF(TRIM(s.carrier), '') COLLATE utf8mb4_unicode_ci,
                CASE WHEN COALESCE(ta.track_cnt, 0) > 0 THEN '铭志' ELSE NULL END
            )                                                                      AS carrier_name,
            CASE
                WHEN TRIM(s.aw_date) REGEXP '^[0-9]{4}[-/.][0-9]{1,2}[-/.][0-9]{1,2}'
                THEN STR_TO_DATE(SUBSTRING_INDEX(REPLACE(REPLACE(TRIM(s.aw_date), '/', '-'), '.', '-'), ' ', 1), '%Y-%c-%e')
                ELSE NULL
            END                                                                    AS parsed_aw_date,
            CASE
                WHEN TRIM(s.dep_date) REGEXP '^[0-9]{4}[-/.][0-9]{1,2}[-/.][0-9]{1,2}'
                THEN STR_TO_DATE(SUBSTRING_INDEX(REPLACE(REPLACE(TRIM(s.dep_date), '/', '-'), '.', '-'), ' ', 1), '%Y-%c-%e')
                ELSE NULL
            END                                                                    AS parsed_dep_date,
            CASE
                WHEN TRIM(s.arr_date) REGEXP '^[0-9]{4}[-/.][0-9]{1,2}[-/.][0-9]{1,2}'
                THEN STR_TO_DATE(SUBSTRING_INDEX(REPLACE(REPLACE(TRIM(s.arr_date), '/', '-'), '.', '-'), ' ', 1), '%Y-%c-%e')
                ELSE NULL
            END                                                                    AS parsed_arr_date,
            CASE
                WHEN TRIM(s.del_date) REGEXP '^[0-9]{4}[-/.][0-9]{1,2}[-/.][0-9]{1,2}'
                THEN STR_TO_DATE(SUBSTRING_INDEX(REPLACE(REPLACE(TRIM(s.del_date), '/', '-'), '.', '-'), ' ', 1), '%Y-%c-%e')
                ELSE NULL
            END                                                                    AS parsed_del_date,
            CASE
                WHEN TRIM(s.amazon_eta) REGEXP '^[0-9]{4}[-/.][0-9]{1,2}[-/.][0-9]{1,2}'
                THEN STR_TO_DATE(SUBSTRING_INDEX(REPLACE(REPLACE(TRIM(s.amazon_eta), '/', '-'), '.', '-'), ' ', 1), '%Y-%c-%e')
                ELSE NULL
            END                                                                    AS parsed_amazon_eta,
            NULLIF(TRIM(s.latest_status), '') COLLATE utf8mb4_unicode_ci           AS latest_status,
            NULLIF(TRIM(s.latest_dynamic), '') COLLATE utf8mb4_unicode_ci          AS latest_dynamic,
            s.weight_kg,
            s.unit_price,
            s.total_cost,
            COALESCE(ta.track_cnt, 0)                                              AS track_cnt,
            ta.auto_aw_date,
            ta.auto_dep_date,
            ta.auto_arr_date,
            ta.auto_del_date
        FROM fba_tracking.dws_fba_shipment_current s
        LEFT JOIN fba_dw.dim_carrier_channel c
          ON c.channel_name = ''
         AND c.carrier_name = TRIM(s.carrier) COLLATE utf8mb4_unicode_ci
        LEFT JOIN (
            SELECT
                order_num,
                COUNT(*) AS track_cnt,
                MIN(CASE WHEN std_stage = 'SHIPPED'   THEN DATE(event_time) END) AS auto_aw_date,
                MAX(CASE WHEN std_stage = 'DEPARTED'  THEN DATE(event_time) END) AS auto_dep_date,
                MAX(CASE WHEN std_stage = 'ARRIVED'   THEN DATE(event_time) END) AS auto_arr_date,
                MAX(CASE WHEN std_stage = 'DELIVERED' THEN DATE(event_time) END) AS auto_del_date
            FROM fba_dw.dwd_logistics_track_event
            GROUP BY order_num
        ) ta
          ON ta.order_num = TRIM(s.order_num) COLLATE utf8mb4_unicode_ci
        WHERE NULLIF(TRIM(s.order_num), '') IS NOT NULL
    ) p
) AS src
ON DUPLICATE KEY UPDATE
    warehouse_code    = src.warehouse_code,
    country_name      = src.country_name,
    channel_name      = src.channel_name,
    carrier_code      = src.carrier_code,
    carrier_name      = src.carrier_name,
    manual_aw_date    = src.manual_aw_date,
    manual_dep_date   = src.manual_dep_date,
    manual_arr_date   = src.manual_arr_date,
    manual_del_date   = src.manual_del_date,
    manual_status     = src.manual_status,
    manual_dynamic    = src.manual_dynamic,
    amazon_eta        = src.amazon_eta,
    weight_kg         = src.weight_kg,
    unit_price        = src.unit_price,
    legacy_total_cost = src.legacy_total_cost,
    updated_by        = src.updated_by;


-- ----------------------------------------------------------------------------
-- Step 5: 迁移历史同步日志 (dws_sync_log -> meta_etl_job_log)
-- ----------------------------------------------------------------------------
INSERT INTO fba_dw.meta_etl_job_log (
    sync_batch,
    biz_date,
    step_name,
    status,
    rows_affected,
    started_at,
    finished_at,
    duration_sec,
    error_msg
)
SELECT
    COALESCE(NULLIF(TRIM(l.sync_batch), ''), CONCAT('legacy_', l.id)) AS sync_batch,
    COALESCE(DATE(l.started_at), CURDATE())                           AS biz_date,
    'legacy_dws_sync'                                                 AS step_name,
    CASE
        WHEN LOWER(TRIM(l.status)) IN ('success', 'ok', 'completed') THEN 'success'
        WHEN LOWER(TRIM(l.status)) IN ('failed', 'error', 'fail')    THEN 'failed'
        ELSE COALESCE(NULLIF(LOWER(TRIM(l.status)), ''), 'unknown')
    END                                                               AS status,
    COALESCE(l.total_changed, 0)                                      AS rows_affected,
    COALESCE(l.started_at, CURRENT_TIMESTAMP)                         AS started_at,
    l.finished_at                                                     AS finished_at,
    CASE
        WHEN l.started_at IS NOT NULL AND l.finished_at IS NOT NULL AND l.finished_at >= l.started_at
        THEN TIMESTAMPDIFF(SECOND, l.started_at, l.finished_at)
        ELSE NULL
    END                                                               AS duration_sec,
    l.error_msg                                                       AS error_msg
FROM fba_tracking.dws_sync_log l
WHERE NOT EXISTS (
    SELECT 1
    FROM fba_dw.meta_etl_job_log t
    WHERE t.step_name  = 'legacy_dws_sync'
      AND t.sync_batch = COALESCE(NULLIF(TRIM(l.sync_batch), ''), CONCAT('legacy_', l.id)) COLLATE utf8mb4_unicode_ci
      AND t.started_at = COALESCE(l.started_at, CURRENT_TIMESTAMP)
);


-- ----------------------------------------------------------------------------
-- Step 6: 从批次明细顺手种入 dim_sku 种子数据（不硬编码品牌名，自动匹配 dim_store）
-- ----------------------------------------------------------------------------
INSERT IGNORE INTO fba_dw.dim_sku (store_id, msku, is_active)
SELECT DISTINCT
    st.store_id,
    i.sku AS msku,
    1     AS is_active
FROM fba_dw.dwd_shipment_item_detail i
JOIN fba_dw.dim_store st
  ON st.store_name   = i.store_name
  OR st.store_code   = i.store_name
  OR st.country_name = i.store_name
  OR st.country_code = UPPER(i.store_name)
WHERE i.sku IS NOT NULL;