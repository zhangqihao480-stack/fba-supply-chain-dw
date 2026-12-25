"""23列《货件时效表》单向导入器 -> dwd_shipment_manual_ext
用途：
1. 为 6 家非 API 物流商提供持续、幂等的台账录入通道，消除新旧库双轨漂移。
2. 对 API 物流商（铭志、乐众）执行严格防锁死策略：仅写入人工差异日期、终态状态及财务/业务补录列，不覆盖自动在途轨迹。
"""
from __future__ import annotations

import argparse
import os
import re
import sys
import time
from datetime import date, datetime
from decimal import Decimal, InvalidOperation
from pathlib import Path
from typing import Any

import openpyxl

PROJECT_ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(PROJECT_ROOT))
from pipelines.adapters.base import get_db_conn, load_local_env

HEADER_ALIASES: dict[str, set[str]] = {
    "order_num": {"货件编号", "货件单号", "shipment_id", "order_num"},
    "warehouse_code": {"fba仓库", "目的仓库", "物流中心编码", "warehouse_code"},
    "country_name": {"国家", "目的国", "country_name"},
    "channel_name": {"渠道", "运输渠道", "channel_name"},
    "carrier_name": {"物流商", "承运商", "货代", "carrier_name"},
    "aw_date": {"出货时间", "出货日期", "aw_date"},
    "dep_date": {"实际开船", "开船日期", "开船时间", "dep_date"},
    "arr_date": {"实际到港", "到港日期", "到港时间", "arr_date"},
    "del_date": {"送达时间", "送达日期", "签收日期", "del_date"},
    "status": {"状态", "当前状态", "货件状态", "status", "latest_status"},
    "dynamic": {"最新动态", "轨迹动态", "latest_dynamic"},
    "amazon_eta": {"后台送达日期", "亚马逊预计送达", "amazon_eta"},
    "weight_kg": {"实际计费重量/kg", "计费重量", "计费重", "weight_kg"},
    "unit_price": {"计费价格", "公斤单价", "单价", "unit_price"},
    "only_freight": {"仅运费", "运费", "only_freight"},
    "misc_fee": {"杂费", "misc_fee"},
    "customs_fee": {"报关费", "customs_fee"},
    "legacy_total_cost": {"总计费用", "头程总费用", "总费用", "total_cost"},
    "warehouse_fee": {"送仓费", "warehouse_fee"},
    "remark": {"备注", "remark"},
    "price_check": {"单价辅助核对", "price_check"},
    "order_9810": {"9810订单号", "order_9810"},
}

FALLBACK_CARRIERS: dict[str, tuple[str, str]] = {
    "铭志": ("mingzhi", "api"),
    "天拓": ("tiantuo", "legacy"),
    "扬程": ("yangcheng", "legacy"),
    "明日之星": ("mingrizhixing", "legacy"),
    "乐众": ("lezhong", "api"),
    "飞梦": ("feimeng", "legacy"),
    "环越": ("huanyue", "legacy"),
    "AGL": ("agl", "legacy"),
}

DATE_PATTERNS = (
    "%Y-%m-%d",
    "%Y/%m/%d",
    "%Y.%m.%d",
    "%Y-%m-%d %H:%M:%S",
    "%Y/%m/%d %H:%M:%S",
)


def _norm_header(val: Any) -> str:
    return re.sub(r"\s+", "", str(val or "")).strip().lower()


def parse_excel_date(val: Any) -> date | None:
    """兼容 Excel Date、yyyy/m/d、yyyy-mm-dd 及带时间戳字符串"""
    if val is None:
        return None
    if isinstance(val, datetime):
        return val.date()
    if isinstance(val, date):
        return val
    text = str(val).strip()
    if not text or text.lower() in {"none", "null", "nan", "-", "/"}:
        return None
    # 处理如 2026/7/1 或 2026-7-1
    m = re.match(r"^(\d{4})[/\-.](\d{1,2})[/\-.](\d{1,2})", text)
    if m:
        try:
            return date(int(m.group(1)), int(m.group(2)), int(m.group(3)))
        except ValueError:
            return None
    for fmt in DATE_PATTERNS:
        try:
            return datetime.strptime(text[:19], fmt).date()
        except ValueError:
            continue
    return None


def parse_decimal(val: Any) -> Decimal | None:
    if val is None:
        return None
    if isinstance(val, Decimal):
        return val
    if isinstance(val, (int, float)):
        if val != val:  # NaN
            return None
        return Decimal(str(round(val, 4)))
    text = re.sub(r"[¥$￥,\s]", "", str(val).strip())
    if not text or text.lower() in {"none", "null", "nan", "-", "/"}:
        return None
    try:
        return Decimal(text)
    except InvalidOperation:
        return None


def parse_text(val: Any) -> str | None:
    if val is None:
        return None
    text = str(val).strip()
    if not text or text.lower() in {"none", "null", "nan"}:
        return None
    return text


def locate_header_row(ws) -> tuple[int, dict[str, int]] | None:
    """在前 10 行内查找包含货件编号及核心列的表头行"""
    for row_idx in range(1, min(11, ws.max_row + 1)):
        col_map: dict[str, int] = {}
        for col_idx in range(1, ws.max_column + 1):
            cell_norm = _norm_header(ws.cell(row=row_idx, column=col_idx).value)
            if not cell_norm:
                continue
            for field, aliases in HEADER_ALIASES.items():
                if cell_norm in aliases and field not in col_map:
                    col_map[field] = col_idx
                    break
        if "order_num" in col_map and len({"carrier_name", "status", "aw_date"} & set(col_map)) >= 2:
            return row_idx, col_map
    return None


def parse_manual_excel(excel_path: Path, sheet_name: str | None = None) -> list[dict[str, Any]]:
    wb = openpyxl.load_workbook(excel_path, data_only=True, read_only=True)
    try:
        target_sheets = [wb[sheet_name]] if sheet_name else [wb[name] for name in wb.sheetnames]
        matched_ws = None
        header_info = None
        for ws in target_sheets:
            found = locate_header_row(ws)
            if found:
                matched_ws = ws
                header_info = found
                break

        if matched_ws is None or header_info is None:
            raise ValueError(f"未在 {excel_path.name} 中找到符合 23 列货件时效表结构的表头。")

        header_row, col_map = header_info
        records: list[dict[str, Any]] = []
        for row in matched_ws.iter_rows(min_row=header_row + 1, values_only=True):
            def _get(field: str) -> Any:
                idx = col_map.get(field)
                if idx is None or idx - 1 >= len(row):
                    return None
                return row[idx - 1]

            order_num = parse_text(_get("order_num"))
            if not order_num or order_num.lower() in {"合计", "总计", "小计", "total"}:
                continue

            records.append(
                {
                    "order_num": order_num,
                    "warehouse_code": parse_text(_get("warehouse_code")),
                    "country_name": parse_text(_get("country_name")),
                    "channel_name": parse_text(_get("channel_name")),
                    "carrier_name": parse_text(_get("carrier_name")),
                    "aw_date": parse_excel_date(_get("aw_date")),
                    "dep_date": parse_excel_date(_get("dep_date")),
                    "arr_date": parse_excel_date(_get("arr_date")),
                    "del_date": parse_excel_date(_get("del_date")),
                    "status": parse_text(_get("status")),
                    "dynamic": parse_text(_get("dynamic")),
                    "amazon_eta": parse_excel_date(_get("amazon_eta")),
                    "weight_kg": parse_decimal(_get("weight_kg")),
                    "unit_price": parse_decimal(_get("unit_price")),
                    "only_freight": parse_decimal(_get("only_freight")),
                    "misc_fee": parse_decimal(_get("misc_fee")),
                    "customs_fee": parse_decimal(_get("customs_fee")),
                    "legacy_total_cost": parse_decimal(_get("legacy_total_cost")),
                    "warehouse_fee": parse_decimal(_get("warehouse_fee")),
                    "remark": parse_text(_get("remark")),
                    "price_check": parse_text(_get("price_check")),
                    "order_9810": parse_text(_get("order_9810")),
                }
            )
        return records
    finally:
        wb.close()


def load_carrier_lookup(cur) -> dict[str, tuple[str, str]]:
    lookup: dict[str, tuple[str, str]] = {k.upper(): v for k, v in FALLBACK_CARRIERS.items()}
    cur.execute("SELECT carrier_name, carrier_code, ingest_tier FROM dim_carrier_channel WHERE is_active = 1")
    for r in cur.fetchall():
        if r.get("carrier_name"):
            lookup[str(r["carrier_name"]).strip().upper()] = (r["carrier_code"], r["ingest_tier"])
    return lookup


def load_auto_track_dates(cur) -> dict[str, dict[str, date | None]]:
    """读取 DWD 轨迹层每票的自动里程碑日期，用于 API 物流商防锁死判定"""
    cur.execute(
        """
        SELECT
            order_num,
            DATE(MIN(CASE WHEN std_stage = 'SHIPPED'   THEN event_time END)) AS auto_aw_date,
            DATE(MAX(CASE WHEN std_stage = 'DEPARTED'  THEN event_time END)) AS auto_dep_date,
            DATE(MAX(CASE WHEN std_stage = 'ARRIVED'   THEN event_time END)) AS auto_arr_date,
            DATE(MAX(CASE WHEN std_stage = 'DELIVERED' THEN event_time END)) AS auto_del_date
        FROM dwd_logistics_track_event
        GROUP BY order_num
        """
    )
    return {r["order_num"]: r for r in cur.fetchall()}


def build_upsert_payload(
    rec: dict[str, Any],
    carrier_lookup: dict[str, tuple[str, str]],
    auto_tracks: dict[str, dict[str, date | None]],
) -> tuple[dict[str, Any], bool]:
    """按 API/非API 分流构造写入 dwd_shipment_manual_ext 的安全载荷"""
    c_name = rec.get("carrier_name")
    c_code, ingest_tier = carrier_lookup.get(c_name.upper(), (None, "legacy")) if c_name else (None, "legacy")
    auto_info = auto_tracks.get(rec["order_num"])
    is_api_with_track = ingest_tier == "api" and auto_info is not None

    if is_api_with_track:
        # 铭志等 API 物流商：仅在台账日期与自动轨迹日期不一致且非空时写入，防止锁死 API 自动更新
        m_aw = rec["aw_date"] if (rec["aw_date"] and rec["aw_date"] != auto_info.get("auto_aw_date")) else None
        m_dep = rec["dep_date"] if (rec["dep_date"] and rec["dep_date"] != auto_info.get("auto_dep_date")) else None
        m_arr = rec["arr_date"] if (rec["arr_date"] and rec["arr_date"] != auto_info.get("auto_arr_date")) else None
        m_del = rec["del_date"] if (rec["del_date"] and rec["del_date"] != auto_info.get("auto_del_date")) else None

        st = rec["status"]
        m_status = st if st in ("在途", "上架", "索赔成功") else None
        m_dynamic = None
    else:
        # 6 家非 API 物流商或尚无轨迹记录的货件：台账为主真源
        m_aw = rec["aw_date"]
        m_dep = rec["dep_date"]
        m_arr = rec["arr_date"]
        m_del = rec["del_date"]
        m_status = rec["status"]
        m_dynamic = rec["dynamic"]

    payload = {
        "order_num": rec["order_num"],
        "warehouse_code": rec["warehouse_code"],
        "country_name": rec["country_name"],
        "channel_name": rec["channel_name"],
        "carrier_code": c_code,
        "carrier_name": c_name,
        "manual_aw_date": m_aw,
        "manual_dep_date": m_dep,
        "manual_arr_date": m_arr,
        "manual_del_date": m_del,
        "manual_status": m_status,
        "manual_dynamic": m_dynamic,
        "amazon_eta": rec["amazon_eta"],
        "weight_kg": rec["weight_kg"],
        "unit_price": rec["unit_price"],
        "only_freight": rec["only_freight"],
        "misc_fee": rec["misc_fee"],
        "customs_fee": rec["customs_fee"],
        "warehouse_fee": rec["warehouse_fee"],
        "legacy_total_cost": rec["legacy_total_cost"],
        "remark": rec["remark"],
        "price_check": rec["price_check"],
        "order_9810": rec["order_9810"],
        "updated_by": "excel_import",
    }
    return payload, is_api_with_track


def import_manual_excel(excel_path: Path, sheet_name: str | None = None, dry_run: bool = False) -> dict[str, int]:
    t0 = time.perf_counter()
    started_at = datetime.now()
    sync_batch = f"{started_at:%Y%m%d_%H%M%S}_manual_xl"

    records = parse_manual_excel(excel_path, sheet_name=sheet_name)
    conn = get_db_conn()
    try:
        with conn.cursor() as cur:
            carrier_lookup = load_carrier_lookup(cur)
            auto_tracks = load_auto_track_dates(cur)

            api_cnt = 0
            non_api_cnt = 0
            affected = 0

            payloads: list[dict[str, Any]] = []
            for rec in records:
                payload, is_api = build_upsert_payload(rec, carrier_lookup, auto_tracks)
                payloads.append(payload)
                if is_api:
                    api_cnt += 1
                else:
                    non_api_cnt += 1

            if dry_run:
                print(
                    f"[DRY-RUN] 解析文件: {excel_path.name} | 总计 {len(payloads)} 票 "
                    f"(非API/无轨迹: {non_api_cnt} 票, API防锁死模式: {api_cnt} 票)"
                )
                for sample in payloads[:5]:
                    print("  样例:", {k: str(v) for k, v in sample.items() if v is not None})
                return {"parsed": len(payloads), "api": api_cnt, "non_api": non_api_cnt, "affected": 0}

            cols = list(payloads[0].keys()) if payloads else []
            if cols:
                col_sql = ", ".join(f"`{c}`" for c in cols)
                val_sql = ", ".join(["%s"] * len(cols))
                # 使用 COALESCE 避免 Excel 空白单元格意外冲掉库内已有人工值
                upd_parts = []
                for c in cols:
                    if c == "order_num":
                        continue
                    if c == "updated_by":
                        upd_parts.append("`updated_by` = new_val.`updated_by`")
                    else:
                        upd_parts.append(f"`{c}` = COALESCE(new_val.`{c}`, `dwd_shipment_manual_ext`.`{c}`)")
                upd_parts.append("`updated_at` = NOW()")

                sql = f"""
                    INSERT INTO `dwd_shipment_manual_ext` ({col_sql})
                    VALUES ({val_sql}) AS new_val
                    ON DUPLICATE KEY UPDATE {', '.join(upd_parts)}
                """
                for p in payloads:
                    cur.execute(sql, tuple(p[c] for c in cols))
                    affected += cur.rowcount

            finished_at = datetime.now()
            duration_sec = round(time.perf_counter() - t0, 2)
            cur.execute(
                """
                INSERT INTO meta_etl_job_log (
                    sync_batch, biz_date, step_name, status,
                    rows_affected, started_at, finished_at, duration_sec, error_msg
                ) VALUES (%s, %s, %s, %s, %s, %s, %s, %s, NULL)
                """,
                (
                    sync_batch,
                    date.today(),
                    "ods_import_manual_excel",
                    "success",
                    len(payloads),
                    started_at,
                    finished_at,
                    duration_sec,
                ),
            )
        conn.commit()
        print(
            f"[SUCCESS] 已导入 {excel_path.name}：{len(payloads)} 票 "
            f"(非API/无轨迹 {non_api_cnt} 票，API防锁死 {api_cnt} 票)，耗时 {duration_sec}s"
        )
        return {"parsed": len(payloads), "api": api_cnt, "non_api": non_api_cnt, "affected": affected}
    except Exception as exc:
        conn.rollback()
        try:
            with conn.cursor() as cur:
                cur.execute(
                    """
                    INSERT INTO meta_etl_job_log (
                        sync_batch, biz_date, step_name, status,
                        rows_affected, started_at, finished_at, duration_sec, error_msg
                    ) VALUES (%s, %s, %s, 'failed', 0, %s, %s, %s, %s)
                    """,
                    (
                        sync_batch,
                        date.today(),
                        "ods_import_manual_excel",
                        started_at,
                        datetime.now(),
                        round(time.perf_counter() - t0, 2),
                        str(exc)[:1000],
                    ),
                )
            conn.commit()
        except Exception:
            pass
        raise
    finally:
        conn.close()


def main() -> None:
    load_local_env()
    parser = argparse.ArgumentParser(description="导入 23 列《货件时效表》至 dwd_shipment_manual_ext")
    parser.add_argument("excel_path", nargs="?", default=os.getenv("MANUAL_EXCEL_PATH", ""), help="Excel 文件路径")
    parser.add_argument("--sheet", default=None, help="指定工作表名（默认自动匹配第一个符合表头的工作表）")
    parser.add_argument("--dry-run", action="store_true", help="仅解析校验并打印样例，不写库")
    args = parser.parse_args()

    if not args.excel_path:
        parser.error("请通过命令行传入 Excel 路径，或在 .env 中配置 MANUAL_EXCEL_PATH。")

    path = Path(args.excel_path)
    if not path.is_file():
        raise FileNotFoundError(f"未找到台账文件: {path}")

    import_manual_excel(path, sheet_name=args.sheet, dry_run=args.dry_run)


if __name__ == "__main__":
    main()