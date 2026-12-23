-- A3-02: 初始化物流商维表 (8家) 与 轨迹状态映射维表 (28精确码 + 25中文关键词 = 53条)
-- 幂等机制: ON DUPLICATE KEY UPDATE，可重复执行
USE fba_dw;

-- 1. 初始化 8 家物流商（仅铭志走日常 API，其余 7 家为历史归档 legacy）
INSERT INTO dim_carrier_channel (
    carrier_code, carrier_name, channel_name, ingest_tier, sla_target_days, is_active
)
VALUES
    ('mingzhi',       '铭志',     '', 'api',    NULL, 1),
    ('tiantuo',       '天拓',     '', 'legacy', NULL, 1),
    ('yangcheng',     '扬程',     '', 'legacy', NULL, 1),
    ('mingrizhixing', '明日之星', '', 'legacy', NULL, 1),
    ('lezhong',       '乐众',     '', 'legacy', NULL, 1),
    ('feimeng',       '飞梦',     '', 'legacy', NULL, 1),
    ('huanyue',       '环越',     '', 'legacy', NULL, 1),
    ('agl',           'AGL',      '', 'legacy', NULL, 1)
AS new_val
ON DUPLICATE KEY UPDATE
    carrier_name = new_val.carrier_name,
    ingest_tier  = new_val.ingest_tier,
    is_active    = new_val.is_active;

-- 2. 初始化 6 阶段轨迹状态映射（28 个实测铭志码 + 25 个通用中文关键词）
-- 红线防线：
--   (1) TA / 铁路已到达 强制归入 IN_TRANSIT_SUB，严禁映射为 DELIVERED
--   (2) DIN（国内查验通知）归入 EXCEPTION；DIC（国内查验结束）与 REL（查验放行）归入 IN_TRANSIT_SUB
--   (3) 通用关键词增加优先级 55 的「查验放行」「查验结束」防线，高于优先级 60 的「查验」异常词
INSERT INTO dim_carrier_event_mapping (
    carrier_code, match_type, raw_pattern, std_stage, is_milestone, priority, remark, is_active
)
VALUES
    -- priority 10: 四大里程碑
    ('mingzhi', 'exact_code', 'AW',   'SHIPPED',        1, 10, '已全部入仓（出货时间）', 1),
    ('mingzhi', 'exact_code', 'DEP',  'DEPARTED',       1, 10, '已离港（实际开船）', 1),
    ('mingzhi', 'exact_code', 'ARR',  'ARRIVED',        1, 10, '已到港（实际到港）', 1),
    ('mingzhi', 'exact_code', 'DEL',  'DELIVERED',      1, 10, '已送达（POD已上传）', 1),
    -- priority 20: 10 个履约真异常
    ('mingzhi', 'exact_code', 'SLL',  'EXCEPTION',      0, 20, '船司晚开', 1),
    ('mingzhi', 'exact_code', 'DIN',  'EXCEPTION',      0, 20, '国内查验通知', 1),
    ('mingzhi', 'exact_code', 'SAL',  'EXCEPTION',      0, 20, '船司晚到', 1),
    ('mingzhi', 'exact_code', 'CBR',  'EXCEPTION',      0, 20, '换船', 1),
    ('mingzhi', 'exact_code', 'SOCS', 'EXCEPTION',      0, 20, '船司换船', 1),
    ('mingzhi', 'exact_code', 'COV',  'EXCEPTION',      0, 20, '二程换船', 1),
    ('mingzhi', 'exact_code', 'NC',   'EXCEPTION',      0, 20, '通知查验', 1),
    ('mingzhi', 'exact_code', 'TCIS', 'EXCEPTION',      0, 20, '提柜进查验站', 1),
    ('mingzhi', 'exact_code', 'CBE',  'EXCEPTION',      0, 20, '已改约', 1),
    ('mingzhi', 'exact_code', 'RBO',  'EXCEPTION',      0, 20, '重新预约中', 1),
    -- priority 30: 14 个正常中转节点（TA 严禁映射 DELIVERED）
    ('mingzhi', 'exact_code', 'TA',   'IN_TRANSIT_SUB', 0, 30, '铁路已到达（严禁映射DELIVERED）', 1),
    ('mingzhi', 'exact_code', 'ALC',  'IN_TRANSIT_SUB', 0, 30, '已装柜', 1),
    ('mingzhi', 'exact_code', 'DEC',  'IN_TRANSIT_SUB', 0, 30, '已报关', 1),
    ('mingzhi', 'exact_code', 'SCD',  'IN_TRANSIT_SUB', 0, 30, '开始报关', 1),
    ('mingzhi', 'exact_code', 'DIC',  'IN_TRANSIT_SUB', 0, 30, '国内查验结束', 1),
    ('mingzhi', 'exact_code', 'ADS',  'IN_TRANSIT_SUB', 0, 30, '已卸船', 1),
    ('mingzhi', 'exact_code', 'PL',   'IN_TRANSIT_SUB', 0, 30, '已提柜', 1),
    ('mingzhi', 'exact_code', 'ASP',  'IN_TRANSIT_SUB', 0, 30, '已拆柜', 1),
    ('mingzhi', 'exact_code', 'SCC',  'IN_TRANSIT_SUB', 0, 30, '开始清关', 1),
    ('mingzhi', 'exact_code', 'CC',   'IN_TRANSIT_SUB', 0, 30, '已清关', 1),
    ('mingzhi', 'exact_code', 'REL',  'IN_TRANSIT_SUB', 0, 30, '查验放行', 1),
    ('mingzhi', 'exact_code', 'WT',   'IN_TRANSIT_SUB', 0, 30, '等待上铁路', 1),
    ('mingzhi', 'exact_code', 'OT',   'IN_TRANSIT_SUB', 0, 30, '已上铁路火车', 1),
    ('mingzhi', 'exact_code', 'BOO',  'IN_TRANSIT_SUB', 0, 30, '已预约', 1),
    -- priority 40: TA 中文防线
    ('*', 'keyword', '铁路已到达', 'IN_TRANSIT_SUB', 0, 40, '防线：防止铁路到达被误判为送达', 1),
    -- priority 50: 通用里程碑关键词
    ('*', 'keyword', '已送达',     'DELIVERED',      1, 50, '通用送达关键词', 1),
    ('*', 'keyword', '已签收',     'DELIVERED',      1, 50, '通用签收关键词', 1),
    ('*', 'keyword', '已到港',     'ARRIVED',        1, 50, '通用到港关键词', 1),
    ('*', 'keyword', '已离港',     'DEPARTED',       1, 50, '通用离港关键词', 1),
    ('*', 'keyword', '已开船',     'DEPARTED',       1, 50, '通用开船关键词', 1),
    ('*', 'keyword', '已全部入仓', 'SHIPPED',        1, 50, '通用出货入仓关键词', 1),
    ('*', 'keyword', '已出货',     'SHIPPED',        1, 50, '通用出货关键词', 1),
    -- priority 55: 查验放行/结束防线（高于 priority 60 的「查验」）
    ('*', 'keyword', '查验放行',   'IN_TRANSIT_SUB', 0, 55, '防线：查验放行属正常推进，非新增异常', 1),
    ('*', 'keyword', '查验结束',   'IN_TRANSIT_SUB', 0, 55, '防线：查验结束属正常推进，非新增异常', 1),
    -- priority 60: 通用异常关键词
    ('*', 'keyword', '查验',       'EXCEPTION',      0, 60, '查验异常', 1),
    ('*', 'keyword', '晚开',       'EXCEPTION',      0, 60, '船司晚开', 1),
    ('*', 'keyword', '晚到',       'EXCEPTION',      0, 60, '船司晚到', 1),
    ('*', 'keyword', '换船',       'EXCEPTION',      0, 60, '换船/二程换船', 1),
    ('*', 'keyword', '改约',       'EXCEPTION',      0, 60, '已改约', 1),
    ('*', 'keyword', '重新预约',   'EXCEPTION',      0, 60, '重新预约中', 1),
    ('*', 'keyword', '延误',       'EXCEPTION',      0, 60, '通用延误关键词', 1),
    -- priority 70: 通用中转关键词
    ('*', 'keyword', '报关',       'IN_TRANSIT_SUB', 0, 70, '开始/已完成报关', 1),
    ('*', 'keyword', '装柜',       'IN_TRANSIT_SUB', 0, 70, '已装柜', 1),
    ('*', 'keyword', '卸船',       'IN_TRANSIT_SUB', 0, 70, '已卸船', 1),
    ('*', 'keyword', '清关',       'IN_TRANSIT_SUB', 0, 70, '开始/已完成清关', 1),
    ('*', 'keyword', '提柜',       'IN_TRANSIT_SUB', 0, 70, '已提柜', 1),
    ('*', 'keyword', '拆柜',       'IN_TRANSIT_SUB', 0, 70, '已拆柜', 1),
    ('*', 'keyword', '预约',       'IN_TRANSIT_SUB', 0, 70, '已预约', 1),
    ('*', 'keyword', '铁路',       'IN_TRANSIT_SUB', 0, 70, '铁路转运过程', 1)
AS new_val
ON DUPLICATE KEY UPDATE
    std_stage    = new_val.std_stage,
    is_milestone = new_val.is_milestone,
    priority     = new_val.priority,
    remark       = new_val.remark,
    is_active    = new_val.is_active;

-- ============================================================================
-- 乐众 (lezhong) 升级为 API 采集级 + 13 条精确码 + 补充关键词防线
-- ============================================================================
UPDATE fba_dw.dim_carrier_channel
SET ingest_tier = 'api'
WHERE carrier_code = 'lezhong';

INSERT INTO fba_dw.dim_carrier_event_mapping
    (carrier_code, match_type, raw_pattern, std_stage, is_milestone, priority, remark, is_active)
VALUES
    -- 乐众里程碑精确码 (priority=10)
    ('lezhong', 'exact_code', 'IR',         'SHIPPED',        1, 10, '乐众: 快件电子信息已收到 -> aw_date', 1),
    ('lezhong', 'exact_code', 'DA',         'DEPARTED',       1, 10, '乐众: 船只离开始发港 -> dep_date', 1),
    ('lezhong', 'exact_code', 'DC',         'ARRIVED',        1, 10, '乐众: 船只到达目的港 -> arr_date', 1),
    ('lezhong', 'exact_code', 'POD_UPLOAD', 'DELIVERED',      1, 10, '乐众: POD已上传归一化节点 -> del_date', 1),

    -- 乐众在途子节点精确码 (priority=30；FDD 仅作参考，不直接写 del_date)
    ('lezhong', 'exact_code', 'AF',         'IN_TRANSIT_SUB', 0, 30, '乐众: 快件到达作业中心', 1),
    ('lezhong', 'exact_code', 'DF',         'IN_TRANSIT_SUB', 0, 30, '乐众: 快件操作完成离开作业中心', 1),
    ('lezhong', 'exact_code', 'CDS',        'IN_TRANSIT_SUB', 0, 30, '乐众: 始发地开始报关', 1),
    ('lezhong', 'exact_code', 'SCO',        'IN_TRANSIT_SUB', 0, 30, '乐众: 始发地完成报关', 1),
    ('lezhong', 'exact_code', 'CP',         'IN_TRANSIT_SUB', 0, 30, '乐众: 正在清关', 1),
    ('lezhong', 'exact_code', 'DCC',        'IN_TRANSIT_SUB', 0, 30, '乐众: 目的地完成清关', 1),
    ('lezhong', 'exact_code', 'DWH',        'IN_TRANSIT_SUB', 0, 30, '乐众: 到达承运商目的地仓', 1),
    ('lezhong', 'exact_code', 'CCA',        'IN_TRANSIT_SUB', 0, 30, '乐众: 确认亚马逊FC预约', 1),
    ('lezhong', 'exact_code', 'FDD',        'IN_TRANSIT_SUB', 0, 30, '乐众: 完整投递至FC(不写del_date，严格以POD上传为准)', 1),

    -- 补充通用关键词防线（承接乐众空 track_code 的提醒/预测节点）
    ('*',       'keyword',    'POD已上传',   'DELIVERED',      1, 45, '通用关键词: POD上传送达防线', 1),
    ('*',       'keyword',    '拥堵',       'EXCEPTION',      0, 60, '通用关键词: 港口/路线拥堵', 1),
    ('*',       'keyword',    '延后',       'EXCEPTION',      0, 60, '通用关键词: 船期/派送延后', 1),
    ('*',       'keyword',    '预计',       'IN_TRANSIT_SUB', 0, 70, '通用关键词: 预计开船/到达等预测节点', 1),
    ('*',       'keyword',    '已出仓',     'IN_TRANSIT_SUB', 0, 70, '通用关键词: 已出仓装柜', 1),
    ('*',       'keyword',    '送仓',       'IN_TRANSIT_SUB', 0, 70, '通用关键词: 派送/送仓动态', 1),
    ('*',       'keyword',    '卡车',       'IN_TRANSIT_SUB', 0, 70, '通用关键词: 卡车预约/派送中', 1),
    ('*',       'keyword',    '卡车',       'IN_TRANSIT_SUB', 0, 70, '通用关键词: 卡车预约/派送中', 1),
    ('*',       'keyword',    '船名',       'IN_TRANSIT_SUB', 0, 70, '通用关键词: 船名/航次信息节点', 1),
    ('*',       'keyword',    '航次',       'IN_TRANSIT_SUB', 0, 70, '通用关键词: 船名/航次信息节点', 1)
ON DUPLICATE KEY UPDATE
    std_stage    = VALUES(std_stage),
    is_milestone = VALUES(is_milestone),
    priority     = VALUES(priority),
    remark       = VALUES(remark),
    is_active    = VALUES(is_active);