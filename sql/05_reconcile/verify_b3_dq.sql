-- ============================================================================
-- B3-03: 查看当日 7 条 DQ 体检报告，并抽看 1 条 ODS 原始 JSON 结构（供 B3-2 写解析用）
-- ============================================================================

-- 1. 今日 7 条 DQ 巡检全览（目标：所有 ERROR 级别规则 failed_count = 0）
SELECT
    rule_code,
    severity,
    failed_count,
    rule_name,
    sample_keys,
    checked_at
FROM fba_dw.meta_dq_check_log
WHERE biz_date = CURDATE()
ORDER BY rule_code;

-- 2. 查看 1 条真实 ODS 轨迹报文结构（仅看字段层级，供 B3-2 精准写 JSON_TABLE 与采集适配器）
SELECT JSON_PRETTY(raw_payload) AS sample_raw_json
FROM fba_dw.ods_logistics_track_raw
ORDER BY id DESC
LIMIT 1;