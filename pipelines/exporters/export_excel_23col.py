"""C2-01: 23列标准货件时效表自动化单向导出器 (vw_ads_shipment_export_23col -> 货件时效表.xlsx)
特性：严格对齐 A-W 23 列标准视图、自动冻结首行与开启筛选、联动滞留监控表标红异常在途件、写入作业审计日志
"""
from __future__ import annotations

import argparse
import os
import sys
from datetime import date, datetime
from decimal import Decimal
from pathlib import Path
from typing import Any

import openpyxl
from openpyxl.styles import Alignment, Border, Font, PatternFill, Side
from openpyxl.utils import get_column_letter

PROJECT_ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(PROJECT_ROOT))
from pipelines.adapters.base import get_db_conn, load_local_env

# 样式定义
HEADER_FILL = PatternFill(start_color="1F4E78", end_color="1F4E78", fill_type="solid")
HEADER_FONT = Font(name="微软雅黑", size=10, bold=True, color="FFFFFF")
BODY_FONT = Font(name="微软雅黑", size=10, color="1F2937")
ANOMALY_FILL = PatternFill(start_color="FCE4D6", end_color="FCE4D6", fill_type="solid")
ANOMALY_FONT = Font(name="微软雅黑", size=10, bold=True, color="C00000")
ZEBRA_FILL = PatternFill(start_color="F8FAFC", end_color="F8FAFC", fill_type="solid")
THIN_BORDER = Border(
    left=Side(style="thin", color="D9E1F2"),
    right=Side(style="thin", color="D9E1F2"),
    top=Side(style="thin", color="D9E1F2"),
    bottom=Side(style="thin", color="D9E1F2"),
)


def fetch_export_data() -> tuple[list[str], list[tuple[Any, ...]], set[str]]:
    """读取 23 列标准视图及最新滞留异常票号集合"""
    conn = get_db_conn()
    try:
        with conn.cursor() as cur:
            cur.execute("SELECT * FROM fba_dw.vw_ads_shipment_export_23col")
            rows_dict = cur.fetchall()
            headers = [desc[0] for desc in cur.description] if cur.description else []
            rows = [tuple(r[h] for h in headers) for r in rows_dict]

            cur.execute(
                """
                SELECT order_num
                FROM fba_dw.ads_shipment_anomaly_monitor
                WHERE snapshot_date = (SELECT MAX(snapshot_date) FROM fba_dw.ads_shipment_anomaly_monitor)
                  AND is_stalled_anomaly = 1
                """
            )
            anomaly_orders = {r["order_num"] for r in cur.fetchall() if r.get("order_num")}
        return headers, rows, anomaly_orders
    finally:
        conn.close()


def normalize_cell(val: Any) -> Any:
    if isinstance(val, Decimal):
        return float(val)
    return val


def calc_display_width(val: Any) -> int:
    if val is None:
        return 0
    width = 0
    for ch in str(val):
        width += 2 if ord(ch) > 127 else 1
    return width


def write_excel(
    output_path: Path,
    headers: list[str],
    rows: list[tuple[Any, ...]],
    anomaly_orders: set[str],
) -> None:
    wb = openpyxl.Workbook()
    ws = wb.active
    ws.title = "货件时效表"

    # 1. 写入表头
    ws.append(headers)
    ws.row_dimensions[1].height = 24
    for col_idx in range(1, len(headers) + 1):
        cell = ws.cell(row=1, column=col_idx)
        cell.fill = HEADER_FILL
        cell.font = HEADER_FONT
        cell.alignment = Alignment(horizontal="center", vertical="center", wrap_text=True)
        cell.border = THIN_BORDER

    # 2. 写入数据行并标红滞留异常件
    col_widths = [calc_display_width(h) for h in headers]
    for row_idx, row_vals in enumerate(rows, start=2):
        order_num = str(row_vals[0]).strip() if row_vals and row_vals[0] is not None else ""
        is_anomaly = order_num in anomaly_orders
        clean_row = [normalize_cell(v) for v in row_vals]
        ws.append(clean_row)
        ws.row_dimensions[row_idx].height = 20

        for col_idx, val in enumerate(clean_row, start=1):
            cell = ws.cell(row=row_idx, column=col_idx)
            cell.border = THIN_BORDER
            cell.alignment = Alignment(vertical="center")
            if is_anomaly:
                cell.fill = ANOMALY_FILL
                cell.font = ANOMALY_FONT if col_idx == 1 else BODY_FONT
            else:
                cell.font = BODY_FONT
                if row_idx % 2 == 1:
                    cell.fill = ZEBRA_FILL

            if isinstance(val, datetime):
                cell.number_format = "yyyy-mm-dd hh:mm"
            elif isinstance(val, date):
                cell.number_format = "yyyy-mm-dd"

            col_widths[col_idx - 1] = max(col_widths[col_idx - 1], min(calc_display_width(val), 42))

    # 3. 冻结首行与 A 列、开启自动筛选、自适应列宽
    ws.freeze_panes = "B2"
    last_col_letter = get_column_letter(len(headers))
    ws.auto_filter.ref = f"A1:{last_col_letter}{max(len(rows) + 1, 1)}"

    for col_idx, w in enumerate(col_widths, start=1):
        ws.column_dimensions[get_column_letter(col_idx)].width = max(10, min(w + 4, 46))

    output_path.parent.mkdir(parents=True, exist_ok=True)
    # 原子替换，防止导出中途中断损坏云盘同步中的文件
    tmp_path = output_path.with_suffix(".tmp.xlsx")
    wb.save(tmp_path)
    tmp_path.replace(output_path)


def write_job_log(
    sync_batch: str, rows_affected: int, started_at: datetime, error_msg: str | None = None
) -> None:
    finished_at = datetime.now()
    duration_sec = max(0, int((finished_at - started_at).total_seconds()))
    conn = get_db_conn()
    try:
        with conn.cursor() as cur:
            cur.execute(
                """
                INSERT INTO fba_dw.meta_etl_job_log (
                    sync_batch, biz_date, step_name, status,
                    rows_affected, started_at, finished_at, duration_sec, error_msg
                ) VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s)
                """,
                (
                    sync_batch,
                    date.today(),
                    "export_excel_23col",
                    "failed" if error_msg else "success",
                    rows_affected,
                    started_at,
                    finished_at,
                    duration_sec,
                    error_msg[:1000] if error_msg else None,
                ),
            )
        conn.commit()
    finally:
        conn.close()


def parse_args() -> argparse.Namespace:
    load_local_env()
    default_out = os.getenv(
        "EXPORT_EXCEL_PATH",
        str(PROJECT_ROOT / "exports" / f"货件时效表_{date.today():%Y%m%d}.xlsx"),
    )
    parser = argparse.ArgumentParser(description="单向导出 23 列标准货件时效表.xlsx")
    parser.add_argument("-o", "--output", default=default_out, help="导出文件路径（默认输出到项目 exports/ 目录）")
    parser.add_argument("--dry-run", action="store_true", help="仅校验视图行数与异常票号数，不生成文件")
    return parser.parse_args()


def main() -> None:
    args = parse_args()
    started_at = datetime.now()
    sync_batch = f"{started_at:%Y%m%d_%H%M%S}_export_23col"

    try:
        headers, rows, anomaly_orders = fetch_export_data()
        if len(headers) != 23:
            raise ValueError(f"视图列数异常：期望 23 列，实际 {len(headers)} 列")

        if args.dry_run:
            print(
                f"[DRY-RUN] 视图行数={len(rows)}, 列数={len(headers)}, "
                f"需标红滞留异常件={len(anomaly_orders)} ({sorted(anomaly_orders)})"
            )
            return

        out_path = Path(args.output)
        write_excel(out_path, headers, rows, anomaly_orders)
        write_job_log(sync_batch, len(rows), started_at)
        print(
            f"[SUCCESS] 已单向导出 {len(rows)} 行 x {len(headers)} 列 -> {out_path} "
            f"(标红滞留异常件: {len(anomaly_orders)} 票)"
        )
    except Exception as exc:
        write_job_log(sync_batch, 0, started_at, str(exc))
        raise


if __name__ == "__main__":
    main()