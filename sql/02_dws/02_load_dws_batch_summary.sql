-- ============================================================================
-- B1-02: DWD + DWS -> 批次履约与少发汇总宽表 (dws_batch_summary)
-- 关键设计：先按 (source_file, order_num) 预聚合对齐粒度，再关联货件宽表，彻底防运费膨胀
-- ============================================================================

USE fba_dw;

INSERT INTO fba_dw.dws_batch_summary (
    source_file,
    shipment_count,
    shelved_count,
    in_transit_count,
    total_declared_qty,
    total_planned_boxes,
    total_actual_boxes,
    total_short_box,
    total_short_qty,
    short_box_rate,
    total_cost,
    earliest_aw_date,
    latest_amazon_eta,
    is_completed
)
SELECT *
FROM (
    WITH order_in_batch AS (
        -- 先把 SKU 明细粒度降到 (批次, 货件)，保证与 dws_shipment_current 严格 1:1 关联
        SELECT
            source_file,
            order_num,
            SUM(declared_qty)  AS declared_qty,
            SUM(planned_boxes) AS planned_boxes,
            SUM(actual_boxes)  AS actual_boxes,
            SUM(short_box)     AS short_box,
            SUM(short_qty)     AS short_qty
        FROM fba_dw.dwd_shipment_item_detail
        WHERE source_file IS NOT NULL
          AND TRIM(source_file) <> ''
        GROUP BY source_file, order_num
    )
    SELECT
        ob.source_file,
        COUNT(*)                                                                  AS shipment_count,
        SUM(CASE WHEN COALESCE(s.is_terminal, 0) = 1 THEN 1 ELSE 0 END)           AS shelved_count,
        SUM(CASE WHEN COALESCE(s.is_terminal, 0) = 0 THEN 1 ELSE 0 END)           AS in_transit_count,
        SUM(ob.declared_qty)                                                      AS total_declared_qty,
        SUM(ob.planned_boxes)                                                     AS total_planned_boxes,
        SUM(ob.actual_boxes)                                                      AS total_actual_boxes,
        SUM(ob.short_box)                                                         AS total_short_box,
        SUM(ob.short_qty)                                                         AS total_short_qty,
        COALESCE(
            ROUND(SUM(ob.short_box) / NULLIF(SUM(ob.planned_boxes), 0), 4),
            0
        )                                                                         AS short_box_rate,
        COALESCE(SUM(s.total_cost), 0)                                            AS total_cost,
        MIN(s.aw_date)                                                            AS earliest_aw_date,
        MAX(s.amazon_eta)                                                         AS latest_amazon_eta,
        CASE
            WHEN COUNT(*) > 0
             AND SUM(CASE WHEN COALESCE(s.is_terminal, 0) = 1 THEN 1 ELSE 0 END) = COUNT(*)
            THEN 1
            ELSE 0
        END                                                                       AS is_completed
    FROM order_in_batch ob
    LEFT JOIN fba_dw.dws_shipment_current s
      ON s.order_num = ob.order_num
    GROUP BY ob.source_file
) AS src
ON DUPLICATE KEY UPDATE
    shipment_count      = src.shipment_count,
    shelved_count       = src.shelved_count,
    in_transit_count    = src.in_transit_count,
    total_declared_qty  = src.total_declared_qty,
    total_planned_boxes = src.total_planned_boxes,
    total_actual_boxes  = src.total_actual_boxes,
    total_short_box     = src.total_short_box,
    total_short_qty     = src.total_short_qty,
    short_box_rate      = src.short_box_rate,
    total_cost          = src.total_cost,
    earliest_aw_date    = src.earliest_aw_date,
    latest_amazon_eta   = src.latest_amazon_eta,
    is_completed        = src.is_completed;