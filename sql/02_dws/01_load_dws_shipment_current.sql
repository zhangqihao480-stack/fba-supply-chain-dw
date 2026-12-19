-- ============================================================================
-- B1-01: DWD -> DWS 货件全生命周期累积快照宽表 (dws_shipment_current)
-- 特性：SQL-First、三源UNION防漏单、窗口函数取最新动态、100%幂等重跑
-- ============================================================================

USE fba_dw;

INSERT INTO fba_dw.dws_shipment_current (
    order_num,
    warehouse_code,
    country_name,
    channel_name,
    carrier_code,
    carrier_name,
    product_name,
    aw_date,
    dep_date,
    arr_date,
    del_date,
    amazon_eta,
    latest_status,
    latest_dynamic,
    is_terminal,
    has_exception_event,
    ship_to_dep_days,
    dep_to_arr_days,
    arr_to_del_days,
    total_transit_days,
    weight_kg,
    unit_price,
    only_freight,
    misc_fee,
    customs_fee,
    warehouse_fee,
    total_cost,
    cost_per_kg,
    remark,
    price_check,
    order_9810,
    has_item_detail,
    sku_count,
    total_declared_qty,
    total_actual_boxes,
    total_short_box,
    total_short_qty,
    batch_source_file,
    last_sync_batch,
    last_synced_at
)
SELECT *
FROM (
    WITH
    -- 1. 三源并集作为货件主键全集，避免新 API/新批次货件漏进宽表
    all_orders AS (
        SELECT order_num FROM fba_dw.dwd_shipment_manual_ext
        UNION
        SELECT order_num FROM fba_dw.dwd_logistics_track_event
        UNION
        SELECT order_num FROM fba_dw.dwd_shipment_item_detail
    ),
    -- 2. 自动轨迹聚合：提取四大里程碑日期与真异常标记
    track_agg AS (
        SELECT
            order_num,
            MIN(CASE WHEN std_stage = 'SHIPPED'   THEN DATE(event_time) END) AS auto_aw_date,
            MAX(CASE WHEN std_stage = 'DEPARTED'  THEN DATE(event_time) END) AS auto_dep_date,
            MAX(CASE WHEN std_stage = 'ARRIVED'   THEN DATE(event_time) END) AS auto_arr_date,
            MAX(CASE WHEN std_stage = 'DELIVERED' THEN DATE(event_time) END) AS auto_del_date,
            MAX(CASE WHEN std_stage = 'EXCEPTION' THEN 1 ELSE 0 END)         AS has_exception_event,
            MAX(created_at)                                                  AS last_synced_at
        FROM fba_dw.dwd_logistics_track_event
        GROUP BY order_num
    ),
    -- 3. 窗口函数提取每票货最新 1 条轨迹详情
    track_latest AS (
        SELECT
            order_num,
            carrier_code,
            warehouse_code,
            product_name,
            country_code,
            sync_batch,
            CASE
                WHEN description IS NOT NULL AND description <> '' AND track_name IS NOT NULL AND track_name <> ''
                     AND description LIKE CONCAT(track_name, '%')
                THEN description
                ELSE CONCAT_WS('：', NULLIF(track_name, ''), NULLIF(description, ''))
            END AS auto_dynamic
        FROM (
            SELECT
                order_num,
                carrier_code,
                warehouse_code,
                product_name,
                country_code,
                track_name,
                description,
                sync_batch,
                ROW_NUMBER() OVER (
                    PARTITION BY order_num
                    ORDER BY event_time DESC, id DESC
                ) AS rn
            FROM fba_dw.dwd_logistics_track_event
        ) ranked
        WHERE rn = 1
    ),
    -- 4. 批次装箱明细按货件聚合
    item_agg AS (
        SELECT
            order_num,
            COUNT(DISTINCT sku) AS sku_count,
            SUM(declared_qty)   AS total_declared_qty,
            SUM(actual_boxes)   AS total_actual_boxes,
            SUM(short_box)      AS total_short_box,
            SUM(short_qty)      AS total_short_qty,
            MAX(source_file)    AS batch_source_file
        FROM fba_dw.dwd_shipment_item_detail
        GROUP BY order_num
    ),
    -- 5. 合并三路信息：解决人工优先、状态判定、费用兜底
    merged AS (
        SELECT
            o.order_num,
            COALESCE(m.warehouse_code, tl.warehouse_code) AS warehouse_code,
            COALESCE(
                m.country_name,
                CASE UPPER(tl.country_code)
                    WHEN 'US' THEN '美国'
                    WHEN 'CA' THEN '加拿大'
                    WHEN 'MX' THEN '墨西哥'
                    WHEN 'BR' THEN '巴西'
                    ELSE tl.country_code
                END
            ) AS country_name,
            m.channel_name,
            COALESCE(m.carrier_code, tl.carrier_code) AS carrier_code,
            COALESCE(m.carrier_name, cc.carrier_name) AS carrier_name,
            tl.product_name,
            COALESCE(m.manual_aw_date,  ta.auto_aw_date)  AS aw_date,
            COALESCE(m.manual_dep_date, ta.auto_dep_date) AS dep_date,
            COALESCE(m.manual_arr_date, ta.auto_arr_date) AS arr_date,
            COALESCE(m.manual_del_date, ta.auto_del_date) AS del_date,
            m.amazon_eta,
            COALESCE(
                NULLIF(m.manual_status, ''),
                CASE
                    WHEN COALESCE(m.manual_del_date, ta.auto_del_date) IS NOT NULL THEN '已送达'
                    ELSE '在途'
                END
            ) AS latest_status,
            COALESCE(NULLIF(m.manual_dynamic, ''), tl.auto_dynamic) AS latest_dynamic,
            COALESCE(ta.has_exception_event, 0)                     AS has_exception_event,
            m.weight_kg,
            m.unit_price,
            m.only_freight,
            m.misc_fee,
            m.customs_fee,
            m.warehouse_fee,
            CASE
                WHEN m.only_freight IS NOT NULL
                  OR m.misc_fee IS NOT NULL
                  OR m.customs_fee IS NOT NULL
                  OR m.warehouse_fee IS NOT NULL
                THEN ROUND(
                    COALESCE(m.only_freight, m.weight_kg * m.unit_price, 0)
                    + COALESCE(m.misc_fee, 0)
                    + COALESCE(m.customs_fee, 0)
                    + COALESCE(m.warehouse_fee, 0),
                    2
                )
                WHEN m.legacy_total_cost IS NOT NULL THEN m.legacy_total_cost
                WHEN m.weight_kg > 0 AND m.unit_price > 0 THEN ROUND(m.weight_kg * m.unit_price, 2)
                ELSE NULL
            END AS total_cost,
            m.remark,
            m.price_check,
            m.order_9810,
            CASE WHEN ia.order_num IS NOT NULL THEN 1 ELSE 0 END AS has_item_detail,
            COALESCE(ia.sku_count, 0)          AS sku_count,
            COALESCE(ia.total_declared_qty, 0) AS total_declared_qty,
            COALESCE(ia.total_actual_boxes, 0) AS total_actual_boxes,
            COALESCE(ia.total_short_box, 0)    AS total_short_box,
            COALESCE(ia.total_short_qty, 0)    AS total_short_qty,
            ia.batch_source_file,
            COALESCE(tl.sync_batch, 'manual_only')     AS last_sync_batch,
            COALESCE(ta.last_synced_at, m.updated_at)  AS last_synced_at
        FROM all_orders o
        LEFT JOIN fba_dw.dwd_shipment_manual_ext m
          ON m.order_num = o.order_num
        LEFT JOIN track_agg ta
          ON ta.order_num = o.order_num
        LEFT JOIN track_latest tl
          ON tl.order_num = o.order_num
        LEFT JOIN item_agg ia
          ON ia.order_num = o.order_num
        LEFT JOIN fba_dw.dim_carrier_channel cc
          ON cc.channel_name = ''
         AND cc.carrier_code = COALESCE(m.carrier_code, tl.carrier_code)
    )
    -- 6. 基于统一合并结果，预计算终态标记、各段耗时（剔除异常脏值）与综合公斤单价
    SELECT
        order_num,
        warehouse_code,
        country_name,
        channel_name,
        carrier_code,
        carrier_name,
        product_name,
        aw_date,
        dep_date,
        arr_date,
        del_date,
        amazon_eta,
        latest_status,
        latest_dynamic,
        CASE WHEN latest_status IN ('上架', '索赔成功', '已送达') THEN 1 ELSE 0 END AS is_terminal,
        has_exception_event,
        CASE
            WHEN aw_date IS NOT NULL AND dep_date IS NOT NULL
             AND DATEDIFF(dep_date, aw_date) BETWEEN 1 AND 90
            THEN DATEDIFF(dep_date, aw_date)
            ELSE NULL
        END AS ship_to_dep_days,
        CASE
            WHEN dep_date IS NOT NULL AND arr_date IS NOT NULL
             AND DATEDIFF(arr_date, dep_date) BETWEEN 1 AND 90
            THEN DATEDIFF(arr_date, dep_date)
            ELSE NULL
        END AS dep_to_arr_days,
        CASE
            WHEN arr_date IS NOT NULL AND del_date IS NOT NULL
             AND DATEDIFF(del_date, arr_date) BETWEEN 1 AND 90
            THEN DATEDIFF(del_date, arr_date)
            ELSE NULL
        END AS arr_to_del_days,
        CASE
            WHEN latest_status IN ('上架', '索赔成功', '已送达')
             AND aw_date IS NOT NULL AND del_date IS NOT NULL
             AND DATEDIFF(del_date, aw_date) BETWEEN 1 AND 365
            THEN DATEDIFF(del_date, aw_date)
            ELSE NULL
        END AS total_transit_days,
        weight_kg,
        unit_price,
        only_freight,
        misc_fee,
        customs_fee,
        warehouse_fee,
        total_cost,
        CASE
            WHEN weight_kg > 0 AND total_cost > 0
            THEN ROUND(total_cost / weight_kg, 2)
            ELSE NULL
        END AS cost_per_kg,
        remark,
        price_check,
        order_9810,
        has_item_detail,
        sku_count,
        total_declared_qty,
        total_actual_boxes,
        total_short_box,
        total_short_qty,
        batch_source_file,
        last_sync_batch,
        last_synced_at
    FROM merged
) AS src
ON DUPLICATE KEY UPDATE
    warehouse_code      = src.warehouse_code,
    country_name        = src.country_name,
    channel_name        = src.channel_name,
    carrier_code        = src.carrier_code,
    carrier_name        = src.carrier_name,
    product_name        = src.product_name,
    aw_date             = src.aw_date,
    dep_date            = src.dep_date,
    arr_date            = src.arr_date,
    del_date            = src.del_date,
    amazon_eta          = src.amazon_eta,
    latest_status       = src.latest_status,
    latest_dynamic      = src.latest_dynamic,
    is_terminal         = src.is_terminal,
    has_exception_event = src.has_exception_event,
    ship_to_dep_days    = src.ship_to_dep_days,
    dep_to_arr_days     = src.dep_to_arr_days,
    arr_to_del_days     = src.arr_to_del_days,
    total_transit_days  = src.total_transit_days,
    weight_kg           = src.weight_kg,
    unit_price          = src.unit_price,
    only_freight        = src.only_freight,
    misc_fee            = src.misc_fee,
    customs_fee         = src.customs_fee,
    warehouse_fee       = src.warehouse_fee,
    total_cost          = src.total_cost,
    cost_per_kg         = src.cost_per_kg,
    remark              = src.remark,
    price_check         = src.price_check,
    order_9810          = src.order_9810,
    has_item_detail     = src.has_item_detail,
    sku_count           = src.sku_count,
    total_declared_qty  = src.total_declared_qty,
    total_actual_boxes  = src.total_actual_boxes,
    total_short_box     = src.total_short_box,
    total_short_qty     = src.total_short_qty,
    batch_source_file   = src.batch_source_file,
    last_sync_batch     = src.last_sync_batch,
    last_synced_at      = src.last_synced_at;