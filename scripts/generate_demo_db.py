"""生成独立脱敏演示库 fba_dw_demo（克隆 fba_dw 表结构 + 灌入 100% 虚构数据）
用途：供 Streamlit 运营台与 BI 看板截图展示，完全隔离真实生产数据。
"""
from __future__ import annotations

import json
import random
import sys
from datetime import date, datetime, timedelta
from pathlib import Path
from typing import Any

PROJECT_ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(PROJECT_ROOT))
from pipelines.adapters.base import get_db_conn

DEMO_DB = "fba_dw_demo"
SRC_DB = "fba_dw"

CORE_TABLES = [
    "ads_shipment_anomaly_monitor",
    "ads_carrier_cost_sla_monthly",
    "dws_shipment_current",
    "dws_batch_summary",
    "dwd_shipment_manual_ext",
    "meta_dq_check_log",
    "meta_etl_job_log",
    "sys_audit_log",
]

FAKE_CARRIERS = [
    ("CR01", "星辰国际物流", "美森快船"),
    ("CR02", "蓝海跨境速运", "以星普船"),
    ("CR03", "极光供应链", "盐田海卡"),
    ("CR04", "云帆头程", "空派专线"),
]
FAKE_WAREHOUSES = ["ONT8", "LAX9", "SMF3", "LGB8", "MDW2", "FTW1"]


def safe_insert(cur, table: str, rows: list[dict[str, Any]]) -> int:
    """动态对齐目标表真实列名，避免字段差异报错"""
    if not rows:
        return 0
    cur.execute(f"SHOW COLUMNS FROM `{DEMO_DB}`.`{table}`")
    col_info = cur.fetchall()
    valid_cols = {c["Field"] for c in col_info}

    inserted = 0
    for row in rows:
        payload = {k: v for k, v in row.items() if k in valid_cols}
        if not payload:
            continue
        cols = list(payload.keys())
        col_sql = ", ".join(f"`{c}`" for c in cols)
        val_sql = ", ".join(["%s"] * len(cols))
        sql = f"INSERT IGNORE INTO `{DEMO_DB}`.`{table}` ({col_sql}) VALUES ({val_sql})"
        cur.execute(sql, tuple(payload[c] for c in cols))
        inserted += cur.rowcount
    return inserted


def build_demo_data() -> None:
    random.seed(42)
    today = date.today()
    now = datetime.now()

    conn = get_db_conn()
    try:
        with conn.cursor() as cur:
            # 1. 重建独立演示库并克隆表结构
            cur.execute(f"CREATE DATABASE IF NOT EXISTS `{DEMO_DB}` DEFAULT CHARSET=utf8mb4")
            for tbl in CORE_TABLES:
                cur.execute(f"DROP TABLE IF EXISTS `{DEMO_DB}`.`{tbl}`")
                cur.execute(f"CREATE TABLE `{DEMO_DB}`.`{tbl}` LIKE `{SRC_DB}`.`{tbl}`")

            # 2. 生成 12 个月成本与时效评分卡 (ads_carrier_cost_sla_monthly)
            monthly_rows = []
            for m_offset in range(11, -1, -1):
                dt = today.replace(day=1) - timedelta(days=m_offset * 30)
                stat_month = dt.strftime("%Y-%m")
                for c_code, c_name, ch_name in FAKE_CARRIERS:
                    cnt = random.randint(8, 26)
                    avg_days = round(random.uniform(16.0, 38.0), 1)
                    cost_kg = round(random.uniform(7.5, 16.5), 2)
                    monthly_rows.append(
                        {
                            "stat_month": stat_month,
                            "country_name": "美国",
                            "carrier_name": c_name,
                            "channel_name": ch_name,
                            "shipment_cnt": cnt,
                            "completed_cnt": cnt,
                            "on_time_cnt": int(cnt * random.uniform(0.78, 0.96)),
                            "on_time_rate": round(random.uniform(0.78, 0.96), 4),
                            "exception_cnt": random.randint(0, 2),
                            "exception_rate": round(random.uniform(0.01, 0.08), 4),
                            "avg_transit_days": avg_days,
                            "p50_transit_days": avg_days,
                            "p75_transit_days": round(avg_days + random.uniform(3.0, 6.0), 1),
                            "valid_cost_cnt": cnt,
                            "total_weight_kg": round(cnt * random.uniform(350, 700), 2),
                            "weighted_cost_per_kg": cost_kg,
                            "total_cost": round(cnt * random.uniform(350, 700) * cost_kg, 2),
                            "total_short_box": round(random.uniform(0, 2), 2),
                            "updated_at": now,
                        }
                    )
            safe_insert(cur, "ads_carrier_cost_sla_monthly", monthly_rows)

            # 3. 生成 24 票在途滞留监控 + DWS 宽表 + 对应的人工台账基线
            anomaly_rows = []
            dws_rows = []
            manual_rows = []
            stages = ["ARRIVED_WAIT_DEL", "SAILING", "WAIT_DEP"]
            for i in range(1, 25):
                order_num = f"FBA_DEMO_{i:04d}"
                c_code, c_name, ch_name = random.choice(FAKE_CARRIERS)
                wh = random.choice(FAKE_WAREHOUSES)
                is_anomaly = 1 if i <= 4 else 0
                stage = "ARRIVED_WAIT_DEL" if is_anomaly else random.choice(stages)
                stalled = random.randint(12, 24) if is_anomaly else random.randint(1, 7)
                aw_dt = today - timedelta(days=random.randint(18, 40))
                dep_dt = aw_dt + timedelta(days=3)
                arr_dt = today - timedelta(days=stalled) if stage == "ARRIVED_WAIT_DEL" else None
                p50 = round(random.uniform(22.0, 32.0), 1)
                eta = today + timedelta(days=random.randint(2, 12))
                weight = round(random.uniform(180.0, 620.0), 1)
                unit_p = round(random.uniform(8.5, 14.5), 2)
                cost = round(weight * unit_p, 2)

                anomaly_rows.append(
                    {
                        "snapshot_date": today,
                        "order_num": order_num,
                        "country_name": "美国",
                        "carrier_name": c_name,
                        "channel_name": ch_name,
                        "warehouse_code": wh,
                        "current_stage": stage,
                        "stage_start_date": arr_dt or dep_dt,
                        "stalled_days": stalled,
                        "baseline_p50": p50,
                        "predicted_eta": eta,
                        "eta_confidence": random.choice(["high", "medium"]),
                        "is_stalled_anomaly": is_anomaly,
                        "updated_at": now,
                    }
                )
                dws_rows.append(
                    {
                        "order_num": order_num,
                        "country_name": "美国",
                        "carrier_code": c_code,
                        "carrier_name": c_name,
                        "channel_name": ch_name,
                        "warehouse_code": wh,
                        "aw_date": aw_dt,
                        "dep_date": dep_dt,
                        "arr_date": arr_dt,
                        "del_date": None,
                        "weight_kg": weight,
                        "unit_price": None if i in (5, 6) else unit_p,
                        "total_cost": None if i in (5, 6) else cost,
                        "latest_status": "在途",
                        "is_terminal": 0,
                        "updated_at": now,
                    }
                )
                manual_rows.append(
                    {
                        "order_num": order_num,
                        "warehouse_code": wh,
                        "country_name": "美国",
                        "channel_name": ch_name,
                        "carrier_code": c_code,
                        "carrier_name": c_name,
                        "manual_aw_date": aw_dt if c_code != "CR01" else None,
                        "manual_dep_date": dep_dt if c_code != "CR01" else None,
                        "manual_arr_date": arr_dt if c_code != "CR01" else None,
                        "manual_del_date": None,
                        "manual_status": None,
                        "weight_kg": weight,
                        "unit_price": None if i in (5, 6) else unit_p,
                        "legacy_total_cost": None if i in (5, 6) else cost,
                        "updated_by": "demo_seed",
                        "updated_at": now,
                    }
                )
            safe_insert(cur, "ads_shipment_anomaly_monitor", anomaly_rows)
            safe_insert(cur, "dws_shipment_current", dws_rows)
            safe_insert(cur, "dwd_shipment_manual_ext", manual_rows)

            # 4. 生成 7 条 DQ 巡检日志 (meta_dq_check_log)
            dq_rows = [
                ("DQ01_UNMAPPED_STAGE", "ERROR", 0, "DWD轨迹明细存在未映射状态码(UNMAPPED)", "[]"),
                ("DQ02_TA_MISCLASSIFIED", "ERROR", 0, "红线防线: TA(铁路已到达)被误判为DELIVERED", "[]"),
                ("DQ03_DATE_ORDER_INVALID", "WARN", 0, "DWS货件里程碑日期存在倒挂(出货/开船/到港/送达)", "[]"),
                ("DQ04_TERMINAL_MISSING_DEL", "WARN", 1, "终态货件(上架/已送达)缺失出货日或送达日", json.dumps(["FBA_DEMO_0005"])),
                ("DQ05_COST_OUTLIER", "WARN", 2, "头程费用异常(负值/公斤单价不在2~150元/缺总费)", json.dumps(["FBA_DEMO_0005", "FBA_DEMO_0006"])),
                ("DQ06_ITEM_SHORT_BOX_INVALID", "ERROR", 0, "装箱明细异常(少发超计划箱数/负箱数/申报量<=0)", "[]"),
                ("DQ07_DWS_RECONCILE_GAP", "ERROR", 0, "层间对账缺口(台账漏进DWS或批次在途+终态不平)", "[]"),
            ]
            safe_insert(
                cur,
                "meta_dq_check_log",
                [
                    {
                        "sync_batch": f"{today:%Y%m%d}_dq",
                        "biz_date": today,
                        "rule_code": rc,
                        "severity": sev,
                        "failed_count": fc,
                        "rule_name": rn,
                        "sample_keys": sk,
                        "checked_at": now,
                    }
                    for rc, sev, fc, rn, sk in dq_rows
                ],
            )

            # 5. 生成最近 8 条 ELT 作业审计日志 (meta_etl_job_log)
            batch_id = f"{now:%Y%m%d_%H%M%S}_demo"
            steps = [
                ("ods_sync_mingzhi", 128, 3.82),
                ("dwd_track_event", 128, 1.45),
                ("dwd_item_detail", 64, 0.68),
                ("dws_shipment_current", 24, 0.92),
                ("dws_batch_summary", 8, 0.31),
                ("ads_sla_baseline", 42, 1.84),
                ("ads_monthly_scorecard", 48, 0.55),
                ("dq_checks", 7, 0.41),
            ]
            safe_insert(
                cur,
                "meta_etl_job_log",
                [
                    {
                        "sync_batch": batch_id,
                        "biz_date": today,
                        "step_name": s_name,
                        "status": "success",
                        "rows_affected": r_cnt,
                        "started_at": now - timedelta(seconds=dur + idx),
                        "finished_at": now - timedelta(seconds=idx),
                        "duration_sec": dur,
                        "error_msg": None,
                    }
                    for idx, (s_name, r_cnt, dur) in enumerate(steps)
                ],
            )

            # 6. 生成 2 条脱敏人工变更审计样例 (sys_audit_log)
            audit_rows = [
                {
                    "table_name": "dwd_shipment_manual_ext",
                    "record_key": "FBA_DEMO_0005",
                    "action_type": "UPDATE",
                    "operator_name": "ops_demo",
                    "before_json": json.dumps({"manual_del_date": None, "unit_price": None}, ensure_ascii=False),
                    "after_json": json.dumps(
                        {"manual_del_date": (today - timedelta(days=2)).isoformat(), "unit_price": 11.5},
                        ensure_ascii=False,
                    ),
                    "operated_at": now - timedelta(hours=2),
                },
                {
                    "table_name": "dwd_shipment_manual_ext",
                    "record_key": "FBA_DEMO_0006",
                    "action_type": "UPDATE",
                    "operator_name": "ops_demo",
                    "before_json": json.dumps({"legacy_total_cost": None, "remark": None}, ensure_ascii=False),
                    "after_json": json.dumps({"legacy_total_cost": 4280.0, "remark": "核对账单补录总费"}, ensure_ascii=False),
                    "operated_at": now - timedelta(minutes=35),
                },
            ]
            safe_insert(cur, "sys_audit_log", audit_rows)

        conn.commit()
        print(f"[SUCCESS] 独立脱敏演示库 `{DEMO_DB}` 已生成完毕（含 sys_audit_log 样例）！")
    finally:
        conn.close()


if __name__ == "__main__":
    build_demo_data()