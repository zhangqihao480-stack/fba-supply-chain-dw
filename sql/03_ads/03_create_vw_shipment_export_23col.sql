-- ============================================================================
-- B2-04: A-W 23列标准单向导出视图 (vw_ads_shipment_export_23col)
-- 用途：对齐日常《货件时效表.xlsx》23列结构，供 Streamlit 单向格式化导出
-- ============================================================================

USE fba_dw;

CREATE OR REPLACE VIEW fba_dw.vw_ads_shipment_export_23col AS
SELECT
    order_num       AS `货件编号`,         -- A
    warehouse_code  AS `FBA仓库`,          -- B
    country_name    AS `国家`,             -- C
    channel_name    AS `渠道`,             -- D
    carrier_name    AS `物流商`,           -- E
    aw_date         AS `出货时间`,         -- F
    dep_date        AS `实际开船`,         -- G
    arr_date        AS `实际到港`,         -- H
    del_date        AS `送达时间`,         -- I
    latest_status   AS `当前状态`,         -- J
    latest_dynamic  AS `最新动态`,         -- K
    amazon_eta      AS `后台送达日期`,     -- L
    weight_kg       AS `实际计费重量/kg`,  -- M
    unit_price      AS `计费价格`,         -- N
    only_freight    AS `仅运费`,           -- O
    misc_fee        AS `杂费`,             -- P
    customs_fee     AS `报关费`,           -- Q
    total_cost      AS `总计费用`,         -- R
    warehouse_fee   AS `送仓费`,           -- S
    remark          AS `备注`,             -- T
    price_check     AS `单价辅助核对`,     -- U
    order_9810      AS `9810订单号`,       -- V
    last_synced_at  AS `同步时间`          -- W
FROM fba_dw.dws_shipment_current
ORDER BY COALESCE(aw_date, DATE('1900-01-01')) DESC, order_num DESC;