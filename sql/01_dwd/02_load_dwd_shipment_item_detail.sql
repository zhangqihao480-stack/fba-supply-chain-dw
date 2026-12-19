-- ============================================================================
-- B3-02: ODS批次Excel原文 -> DWD货件SKU装箱与少发明细 (dwd_shipment_item_detail)
-- 特性：兼容整数/小数/纯分数(1/2)/带分数(1 1/2)，同货件同SKU聚合防覆盖，100%幂等
-- ============================================================================

USE fba_dw;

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
    WITH parsed AS (
        SELECT
            TRIM(order_num_raw) AS order_num,
            NULLIF(TRIM(store_raw), '') AS store_name,
            TRIM(sku_raw) AS sku,
            CASE
                WHEN TRIM(declared_qty_raw) REGEXP '^[0-9]+(\\.[0-9]+)?$'
                THEN ROUND(CAST(TRIM(declared_qty_raw) AS DECIMAL(12,2)))
                ELSE 0
            END AS declared_qty,
            CASE
                WHEN TRIM(shipped_qty_raw) REGEXP '^[0-9]+(\\.[0-9]+)?$'
                THEN ROUND(CAST(TRIM(shipped_qty_raw) AS DECIMAL(12,2)))
                ELSE NULL
            END AS shipped_qty,
            CASE
                WHEN TRIM(pieces_per_box_raw) REGEXP '^[0-9]+(\\.[0-9]+)?$'
                THEN ROUND(CAST(TRIM(pieces_per_box_raw) AS DECIMAL(12,2)))
                ELSE 0
            END AS pieces_per_box,
            -- 解析计划箱数：支持 12 / 12.5 / 1/2 / 1 1/2
            CASE
                WHEN TRIM(boxes_raw) REGEXP '^[0-9]+(\\.[0-9]+)?$'
                THEN CAST(TRIM(boxes_raw) AS DECIMAL(10,2))
                WHEN TRIM(boxes_raw) REGEXP '^[0-9]+[[:space:]]*/[[:space:]]*[1-9][0-9]*$'
                THEN ROUND(
                    CAST(SUBSTRING_INDEX(TRIM(boxes_raw), '/', 1) AS DECIMAL(10,4))
                    / CAST(SUBSTRING_INDEX(TRIM(boxes_raw), '/', -1) AS DECIMAL(10,4)),
                    2
                )
                WHEN TRIM(boxes_raw) REGEXP '^[0-9]+[[:space:]]+[0-9]+/[1-9][0-9]*$'
                THEN ROUND(
                    CAST(SUBSTRING_INDEX(TRIM(boxes_raw), ' ', 1) AS DECIMAL(10,4))
                    + CAST(SUBSTRING_INDEX(SUBSTRING_INDEX(TRIM(boxes_raw), ' ', -1), '/', 1) AS DECIMAL(10,4))
                    / CAST(SUBSTRING_INDEX(TRIM(boxes_raw), '/', -1) AS DECIMAL(10,4)),
                    2
                )
                ELSE 0.00
            END AS planned_boxes,
            -- 解析少发箱数：同上
            CASE
                WHEN TRIM(short_box_raw) REGEXP '^[0-9]+(\\.[0-9]+)?$'
                THEN CAST(TRIM(short_box_raw) AS DECIMAL(10,2))
                WHEN TRIM(short_box_raw) REGEXP '^[0-9]+[[:space:]]*/[[:space:]]*[1-9][0-9]*$'
                THEN ROUND(
                    CAST(SUBSTRING_INDEX(TRIM(short_box_raw), '/', 1) AS DECIMAL(10,4))
                    / CAST(SUBSTRING_INDEX(TRIM(short_box_raw), '/', -1) AS DECIMAL(10,4)),
                    2
                )
                WHEN TRIM(short_box_raw) REGEXP '^[0-9]+[[:space:]]+[0-9]+/[1-9][0-9]*$'
                THEN ROUND(
                    CAST(SUBSTRING_INDEX(TRIM(short_box_raw), ' ', 1) AS DECIMAL(10,4))
                    + CAST(SUBSTRING_INDEX(SUBSTRING_INDEX(TRIM(short_box_raw), ' ', -1), '/', 1) AS DECIMAL(10,4))
                    / CAST(SUBSTRING_INDEX(TRIM(short_box_raw), '/', -1) AS DECIMAL(10,4)),
                    2
                )
                ELSE 0.00
            END AS short_box,
            source_file
        FROM fba_dw.ods_shipment_batch_excel
        WHERE NULLIF(TRIM(order_num_raw), '') IS NOT NULL
          AND NULLIF(TRIM(sku_raw), '') IS NOT NULL
    )
    SELECT
        order_num,
        MAX(store_name)                                                  AS store_name,
        sku,
        SUM(declared_qty)                                                AS declared_qty,
        SUM(shipped_qty)                                                 AS shipped_qty,
        MAX(pieces_per_box)                                              AS pieces_per_box,
        SUM(planned_boxes)                                               AS planned_boxes,
        SUM(short_box)                                                   AS short_box,
        GREATEST(SUM(planned_boxes) - SUM(short_box), 0)                 AS actual_boxes,
        ROUND(SUM(short_box) * MAX(pieces_per_box))                      AS short_qty,
        MAX(source_file)                                                 AS source_file
    FROM parsed
    GROUP BY order_num, sku
) AS src
ON DUPLICATE KEY UPDATE
    store_name     = src.store_name,
    declared_qty   = src.declared_qty,
    shipped_qty    = src.shipped_qty,
    pieces_per_box = src.pieces_per_box,
    planned_boxes  = src.planned_boxes,
    short_box      = src.short_box,
    actual_boxes   = src.actual_boxes,
    short_qty      = src.short_qty,
    source_file    = src.source_file;