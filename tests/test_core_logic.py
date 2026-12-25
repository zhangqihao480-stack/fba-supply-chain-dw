"""核心业务逻辑单元测试（零数据库依赖，可直接运行 pytest）

覆盖模块：
1. pipelines/analytics/calc_sla_baseline.py  -> MAD 去极值、指数衰减加权分位数、三级降级基线
2. pipelines/adapters/lezhong_adapter.py     -> POD 上传节点识别、轨迹按时间升序归一
3. pipelines/importers/manual_excel_importer.py -> 日期/金额解析、API 物流商防锁死策略
"""
from __future__ import annotations

from datetime import date, datetime
from decimal import Decimal

import pytest

from pipelines.adapters.lezhong_adapter import LezhongAdapter, is_pod_upload_node
from pipelines.analytics.calc_sla_baseline import (
    build_rows,
    mad_filter,
    summarize,
    weighted_quantile,
)
from pipelines.importers.manual_excel_importer import (
    FALLBACK_CARRIERS,
    build_upsert_payload,
    parse_decimal,
    parse_excel_date,
)


# ============================================================================
# 1. SLA 基线算法测试 (MAD 去极值 + 指数时间衰减分位数)
# ============================================================================


def test_mad_filter_removes_extreme_outlier():
    samples = [
        (12, date(2026, 11, 1)),
        (13, date(2026, 11, 5)),
        (14, date(2026, 11, 10)),
        (13, date(2026, 11, 15)),
        (15, date(2026, 11, 20)),
        (95, date(2026, 11, 25)),  # 极端查验异常值
    ]
    cleaned = mad_filter(samples)
    cleaned_vals = [v for v, _ in cleaned]
    assert 95 not in cleaned_vals
    assert len(cleaned) == 5


def test_mad_filter_keeps_small_sample_intact():
    samples = [
        (12, date(2026, 11, 1)),
        (14, date(2026, 11, 5)),
        (90, date(2026, 11, 10)),
    ]
    assert mad_filter(samples) == samples


def test_weighted_quantile_and_time_decay():
    # 近期样本权重远高于远期样本，加权 P50 应偏向近期值 (20)
    pairs = [(10, 0.2), (20, 0.8)]
    assert weighted_quantile(list(pairs), 0.50) == 20.0
    assert weighted_quantile(list(pairs), 0.75) == 20.0

    # 验证 summarize 的 180 天半衰期衰减方向
    calc_dt = date(2026, 12, 23)
    samples = [
        (40, date(2025, 1, 1)),   # 约 2 年前，权重极低
        (40, date(2025, 2, 1)),
        (18, date(2026, 12, 1)),  # 近期，权重高
        (20, date(2026, 12, 10)),
    ]
    p50, p75, w_mean, min_d, max_d, cnt = summarize(samples, calc_dt)
    assert p50 <= 20.0
    assert w_mean < 26.0
    assert (min_d, max_d, cnt) == (18, 40, 4)


def test_build_rows_three_level_fallback_and_min_samples():
    records = [
        {
            "country_name": "美国",
            "channel_name": "美森正班",
            "warehouse_code": "ONT8",
            "aw_date": date(2026, 12, 1),
            "ship_to_dep_days": 4,
            "dep_to_arr_days": 12,
            "arr_to_del_days": 5,
        },
        {
            "country_name": "美国",
            "channel_name": "美森正班",
            "warehouse_code": "ONT8",
            "aw_date": date(2026, 12, 5),
            "ship_to_dep_days": 5,
            "dep_to_arr_days": 13,
            "arr_to_del_days": 6,
        },
        {
            "country_name": "美国",
            "channel_name": "美森正班",
            "warehouse_code": "LAX9",  # 仅 1 条样本，不足 warehouse 门槛 (3)
            "aw_date": date(2026, 12, 10),
            "ship_to_dep_days": 6,
            "dep_to_arr_days": 14,
            "arr_to_del_days": 7,
        },
    ]
    rows = build_rows(records, calc_dt=date(2026, 12, 23))
    levels = {r[1] for r in rows}
    # country (3条>=1) 与 channel (3条>=3) 应生成，warehouse (2条和1条均<3) 不应生成
    assert "country" in levels
    assert "channel" in levels
    assert "warehouse" not in levels


# ============================================================================
# 2. 乐众适配器测试 (POD 上传节点识别与轨迹归一)
# ============================================================================


@pytest.mark.parametrize(
    "desc,expected",
    [
        ("POD签收单已上传", True),
        ("pod upload completed", True),
        ("客户POD文件已上传系统", True),
        ("货物已到达目的地仓库", False),
        ("铁路已到达转运站", False),
        ("POD 审核中", False),
        ("", False),
    ],
)
def test_is_pod_upload_node(desc: str, expected: bool):
    assert is_pod_upload_node(desc) is expected


def test_lezhong_normalize_payload_sorts_and_maps_pod():
    adapter = LezhongAdapter()
    raw_item = {
        "shipper_hawbcode": "FBA123456",
        "destination_country": "US",
        "server_hawbcode": "LZ999",
        "details": [
            {
                "track_code": "DL",
                "track_description": "POD已上传，签收完成",
                "track_location": "ONT8",
                "track_occur_date": "2026-12-20 10:00:00",
            },
            {
                "track_code": "IR",
                "track_description": "快件电子信息已收到",
                "track_location": "Shenzhen",
                "track_occur_date": "2026-12-01 08:00:00",
            },
        ],
    }
    normalized = adapter._normalize_payload("FBA123456", raw_item)
    assert normalized is not None
    assert normalized["order_num"] == "FBA123456"
    # 按时间升序排列，且 POD 节点被归入 POD_UPLOAD
    assert [n["track_code"] for n in normalized["track_list"]] == ["IR", "POD_UPLOAD"]


# ============================================================================
# 3. 23 列台账导入器测试 (日期解析 + API 防锁死策略)
# ============================================================================


@pytest.mark.parametrize(
    "raw_val,expected",
    [
        (date(2026, 7, 1), date(2026, 7, 1)),
        (datetime(2026, 7, 1, 14, 30, 0), date(2026, 7, 1)),
        ("2026/7/1", date(2026, 7, 1)),
        ("2026-07-01", date(2026, 7, 1)),
        ("2026.7.1", date(2026, 7, 1)),
        ("2026-07-01 09:15:00", date(2026, 7, 1)),
        (None, None),
        ("", None),
        ("-", None),
        ("/", None),
        ("null", None),
    ],
)
def test_parse_excel_date(raw_val, expected):
    assert parse_excel_date(raw_val) == expected


def test_parse_decimal():
    assert parse_decimal("¥1,234.50") == Decimal("1234.50")
    assert parse_decimal(18.5) == Decimal("18.5")
    assert parse_decimal("-") is None


def _base_record(carrier_name: str, **overrides) -> dict:
    rec = {
        "order_num": "FBA0001",
        "warehouse_code": "ONT8",
        "country_name": "美国",
        "channel_name": "美森限时达",
        "carrier_name": carrier_name,
        "aw_date": date(2026, 11, 1),
        "dep_date": date(2026, 11, 5),
        "arr_date": date(2026, 11, 18),
        "del_date": date(2026, 11, 22),
        "status": "在途",
        "dynamic": "已到港清关中",
        "amazon_eta": None,
        "weight_kg": Decimal("100.0"),
        "unit_price": Decimal("12.5"),
        "only_freight": Decimal("1250.0"),
        "misc_fee": None,
        "customs_fee": None,
        "legacy_total_cost": None,
        "warehouse_fee": None,
        "remark": None,
        "price_check": None,
        "order_9810": None,
    }
    rec.update(overrides)
    return rec


def test_build_upsert_payload_api_anti_lock_protection():
    carrier_lookup = {k.upper(): v for k, v in FALLBACK_CARRIERS.items()}
    auto_tracks = {
        "FBA0001": {
            "auto_aw_date": date(2026, 11, 1),   # 与 Excel 一致 -> 必须置 None 防止锁死
            "auto_dep_date": date(2026, 11, 5),  # 与 Excel 一致 -> 置 None
            "auto_arr_date": date(2026, 11, 17), # 与 Excel (11-18) 不一致 -> 保留人工修正
            "auto_del_date": None,               # 自动尚无送达日 -> 保留人工补录
        }
    }
    rec = _base_record("铭志")
    payload, is_api = build_upsert_payload(rec, carrier_lookup, auto_tracks)

    assert is_api is True
    assert payload["carrier_code"] == "mingzhi"
    assert payload["manual_aw_date"] is None
    assert payload["manual_dep_date"] is None
    assert payload["manual_arr_date"] == date(2026, 11, 18)
    assert payload["manual_del_date"] == date(2026, 11, 22)
    assert payload["manual_status"] == "在途"
    assert payload["manual_dynamic"] is None


def test_build_upsert_payload_non_api_keeps_all_fields():
    carrier_lookup = {k.upper(): v for k, v in FALLBACK_CARRIERS.items()}
    rec = _base_record("天拓")
    payload, is_api = build_upsert_payload(rec, carrier_lookup, auto_tracks={})

    assert is_api is False
    assert payload["carrier_code"] == "tiantuo"
    assert payload["manual_aw_date"] == date(2026, 11, 1)
    assert payload["manual_dep_date"] == date(2026, 11, 5)
    assert payload["manual_dynamic"] == "已到港清关中"
