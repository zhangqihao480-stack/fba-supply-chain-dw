-- ============================================================================
-- B3-04: ODS原始轨迹JSON -> DWD轨迹明细表 (dwd_logistics_track_event)
-- 特性：MySQL 8.0 JSON_TABLE 原生展开数组 + 统一utf8mb4_unicode_ci + 53条映射规则 + 100% 幂等
-- ============================================================================

USE fba_dw;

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
    sync_batch
)
SELECT *
FROM (
    WITH latest_ods AS (
        -- 每票货只取最新 1 份原始报文展开，避免历史快照重复扫描
        SELECT
            carrier_code,
            order_num,
            raw_payload,
            sync_batch,
            ROW_NUMBER() OVER (
                PARTITION BY carrier_code, order_num
                ORDER BY ingested_at DESC, id DESC
            ) AS rn
        FROM fba_dw.ods_logistics_track_raw
        WHERE raw_payload IS NOT NULL
    ),
    exploded AS (
        SELECT
            o.carrier_code,
            COALESCE(
                NULLIF(TRIM(JSON_UNQUOTE(JSON_EXTRACT(o.raw_payload, '$.order_num'))) COLLATE utf8mb4_unicode_ci, ''),
                o.order_num
            ) AS order_num,
            CASE
                WHEN JSON_UNQUOTE(JSON_EXTRACT(o.raw_payload, '$.order_id')) REGEXP '^[0-9]+$'
                THEN CAST(JSON_UNQUOTE(JSON_EXTRACT(o.raw_payload, '$.order_id')) AS UNSIGNED)
                ELSE NULL
            END AS order_id,
            NULLIF(NULLIF(TRIM(JSON_UNQUOTE(JSON_EXTRACT(o.raw_payload, '$.warehouse_code'))) COLLATE utf8mb4_unicode_ci, ''), 'null') AS warehouse_code,
            NULLIF(NULLIF(TRIM(JSON_UNQUOTE(JSON_EXTRACT(o.raw_payload, '$.product_name')))   COLLATE utf8mb4_unicode_ci, ''), 'null') AS product_name,
            NULLIF(NULLIF(TRIM(JSON_UNQUOTE(JSON_EXTRACT(o.raw_payload, '$.country_code')))   COLLATE utf8mb4_unicode_ci, ''), 'null') AS country_code,
            NULLIF(NULLIF(TRIM(JSON_UNQUOTE(JSON_EXTRACT(o.raw_payload, '$.tracking_num')))   COLLATE utf8mb4_unicode_ci, ''), 'null') AS tracking_num,
            UPPER(TRIM(COALESCE(jt.track_code, ''))) COLLATE utf8mb4_unicode_ci AS track_code,
            LEFT(NULLIF(TRIM(jt.track_name) COLLATE utf8mb4_unicode_ci, ''), 128) AS track_name,
            NULLIF(NULLIF(TRIM(jt.location) COLLATE utf8mb4_unicode_ci, ''), 'None') AS location,
            NULLIF(
                TRIM(REGEXP_REPLACE(COALESCE(jt.description, ''), '^None[[:space:]:：,-]*', '')) COLLATE utf8mb4_unicode_ci,
                ''
            ) AS description,
            STR_TO_DATE(SUBSTRING(TRIM(jt.create_date), 1, 19), '%Y-%m-%d %H:%i:%s') AS event_time,
            o.sync_batch
        FROM latest_ods o
        JOIN JSON_TABLE(
            o.raw_payload,
            '$.track_list[*]' COLUMNS (
                track_code  VARCHAR(32)  PATH '$.track_code',
                track_name  VARCHAR(128) PATH '$.track_name',
                location    VARCHAR(128) PATH '$.location',
                description TEXT         PATH '$.description',
                create_date VARCHAR(32)  PATH '$.create_date'
            )
        ) jt
        WHERE o.rn = 1
          AND (NULLIF(TRIM(jt.track_code), '') IS NOT NULL OR NULLIF(TRIM(jt.description), '') IS NOT NULL)
          AND NULLIF(TRIM(jt.create_date), '') IS NOT NULL
    )
    SELECT
        e.order_num,
        e.carrier_code,
        e.order_id,
        e.warehouse_code,
        e.product_name,
        e.country_code,
        e.tracking_num,
        e.track_code,
        e.track_name,
        COALESCE(
            m_exact.std_stage,
            (
                SELECT m_kw.std_stage
                FROM fba_dw.dim_carrier_event_mapping m_kw
                WHERE m_kw.carrier_code = '*'
                  AND m_kw.match_type   = 'keyword'
                  AND m_kw.is_active    = 1
                  AND CONCAT_WS(' ', COALESCE(e.track_name, ''), COALESCE(e.description, '')) COLLATE utf8mb4_unicode_ci
                      LIKE CONCAT('%', m_kw.raw_pattern, '%') COLLATE utf8mb4_unicode_ci
                ORDER BY m_kw.priority ASC
                LIMIT 1
            ),
            'UNMAPPED'
        ) AS std_stage,
        e.location,
        e.description,
        e.event_time,
        e.sync_batch
    FROM exploded e
    LEFT JOIN fba_dw.dim_carrier_event_mapping m_exact
      ON m_exact.carrier_code = e.carrier_code
     AND m_exact.match_type   = 'exact_code'
     AND m_exact.is_active    = 1
     AND m_exact.raw_pattern  = e.track_code
    WHERE e.event_time IS NOT NULL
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