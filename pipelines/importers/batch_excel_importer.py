"""B3-06: 批次装箱 Excel 幂等导入器 (货件序号*.xlsx -> ods_shipment_batch_excel)
原则：ODS 严守原文落库，不提前扣减少发箱数，分数解析与扣减统一交由 DWD SQL 执行
"""
from __future__ import annotations

import argparse
import sys
from datetime import date, datetime
from pathlib import Path
from typing import Any

import openpyxl
import pymysql

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from pipelines.adapters.base import get_db_conn

# 对齐原始批次 Excel 表头（兼容常见别名）
HEADER_ALIASES: dict[str, set[str]] = {
    "order_num_raw":      {"货件单号", "货件编号", "shipment_id", "order_num"},
    "store_raw":          {"店铺", "站点", "store"},
    "sku_raw":            {"msku", "sku", "fnsku"},
    "declared_qty_raw":   {"申报量", "申报数量", "declared_qty"},
    "shipped_qty_raw":    {"已发货", "已发货数量", "shipped_qty"},
    "warehouse_raw":      {"物流中心编码", "fba仓库", "目的仓库", "warehouse_code"},
    "pieces_per_box_raw": {"单箱数量", "每箱件数", "pieces_per_box"},
    "boxes_raw":          {"箱数", "计划箱数", "boxes"},
    "short_box_raw":      {"少发箱数", "少发", "short_box"},
}
SKIP_LABELS = {"合计", "总计", "小计", "total"}


def cell_to_raw_str(val: Any) -> str | None:
    if val is None:
        return None
    if isinstance(val, float) and val.is_integer():
        return str(int(val))
    text = str(val).strip()
    return text if text != "" else None


def locate_header_row(ws: openpyxl.worksheet.worksheet.Worksheet) -> tuple[int, dict[str, int]]:
    """在前 10 行中自动定位表头行及列索引"""
    for row_idx, row in enumerate(ws.iter_rows(min_row=1, max_row=10, values_only=True), start=1):
        col_map: dict[str, int] = {}
        for col_idx, cell_val in enumerate(row):
            name = (cell_to_raw_str(cell_val) or "").lower()
            for target_col, aliases in HEADER_ALIASES.items():
                if name in aliases and target_col not in col_map:
                    col_map[target_col] = col_idx
        if {"order_num_raw", "sku_raw", "boxes_raw"}.issubset(col_map.keys()):
            return row_idx, col_map
    raise ValueError("未在前 10 行找到有效表头（需至少包含：货件单号 / MSKU / 箱数）")


def parse_batch_excel(excel_path: Path, sync_batch: str) -> list[dict[str, Any]]:
    wb = openpyxl.load_workbook(excel_path, data_only=True, read_only=True)
    source_file = excel_path.name
    records: list[dict[str, Any]] = []
    try:
        for ws in wb.worksheets:
            try:
                header_row, col_map = locate_header_row(ws)
            except ValueError:
                continue
            last_order_num: str | None = None
            for excel_row_no, row in enumerate(
                ws.iter_rows(min_row=header_row + 1, values_only=True), start=header_row + 1
            ):
                def pick(key: str) -> str | None:
                    idx = col_map.get(key)
                    return cell_to_raw_str(row[idx]) if idx is not None and idx < len(row) else None

                sku_raw = pick("sku_raw")
                order_raw = pick("order_num_raw")
                if not sku_raw or sku_raw.lower() in SKIP_LABELS:
                    continue
                if order_raw and order_raw.lower() in SKIP_LABELS:
                    continue
                if order_raw:
                    last_order_num = order_raw
                elif last_order_num:
                    order_raw = last_order_num
                else:
                    continue

                records.append(
                    {
                        "source_file": source_file,
                        "sheet_name": ws.title,
                        "row_num": excel_row_no,
                        "row_no": excel_row_no,
                        "order_num_raw": order_raw,
                        "store_raw": pick("store_raw"),
                        "sku_raw": sku_raw,
                        "warehouse_raw": pick("warehouse_raw"),
                        "warehouse_code_raw": pick("warehouse_raw"),
                        "declared_qty_raw": pick("declared_qty_raw"),
                        "shipped_qty_raw": pick("shipped_qty_raw"),
                        "pieces_per_box_raw": pick("pieces_per_box_raw"),
                        "boxes_raw": pick("boxes_raw"),
                        "short_box_raw": pick("short_box_raw"),
                        "sync_batch": sync_batch,
                        "biz_date": date.today(),
                    }
                )
    finally:
        wb.close()
    return records


def get_table_columns(conn: pymysql.connections.Connection, table_name: str) -> list[str]:
    with conn.cursor() as cur:
        cur.execute(f"SHOW COLUMNS FROM fba_dw.{table_name}")
        return [r["Field"] for r in cur.fetchall()]


def import_files(paths: list[Path], dry_run: bool = False) -> int:
    started_at = datetime.now()
    sync_batch = f"{started_at:%Y%m%d_%H%M%S}_batch_excel"
    total_rows = 0

    if dry_run:
        for p in paths:
            rows = parse_batch_excel(p, sync_batch)
            total_rows += len(rows)
            print(f"[DRY-RUN] {p.name}: 解析出 {len(rows)} 行明细")
            if rows:
                print(f"          样本行: {rows[0]}")
        return total_rows

    conn = get_db_conn()
    try:
        table_cols = set(get_table_columns(conn, "ods_shipment_batch_excel"))
        for p in paths:
            rows = parse_batch_excel(p, sync_batch)
            if not rows:
                print(f"[SKIP] {p.name}: 未解析到有效明细行")
                continue

            insert_cols = [c for c in rows[0].keys() if c in table_cols]
            col_sql = ", ".join(insert_cols)
            val_sql = ", ".join(["%s"] * len(insert_cols))
            insert_sql = f"INSERT INTO fba_dw.ods_shipment_batch_excel ({col_sql}) VALUES ({val_sql})"
            values = [tuple(r[c] for c in insert_cols) for r in rows]

            with conn.cursor() as cur:
                # 文件级事务幂等：同一批次文件重导时先删后插，杜绝重复叠加
                cur.execute(
                    "DELETE FROM fba_dw.ods_shipment_batch_excel WHERE source_file = %s",
                    (p.name,),
                )
                cur.executemany(insert_sql, values)
            conn.commit()
            total_rows += len(values)
            print(f"[OK] {p.name}: 幂等写入 {len(values)} 行 -> ods_shipment_batch_excel")

        finished_at = datetime.now()
        with conn.cursor() as cur:
            cur.execute(
                """
                INSERT INTO fba_dw.meta_etl_job_log (
                    sync_batch, biz_date, step_name, status,
                    rows_affected, started_at, finished_at, duration_sec
                ) VALUES (%s, %s, %s, %s, %s, %s, %s, %s)
                """,
                (
                    sync_batch,
                    date.today(),
                    "ods_import_batch_excel",
                    "success",
                    total_rows,
                    started_at,
                    finished_at,
                    max(0, int((finished_at - started_at).total_seconds())),
                ),
            )
        conn.commit()
        return total_rows
    except Exception:
        conn.rollback()
        raise
    finally:
        conn.close()


def collect_excel_files(target: Path) -> list[Path]:
    if target.is_file():
        return [target]
    return sorted(p for p in target.glob("*.xlsx") if not p.name.startswith("~$"))


def main() -> None:
    parser = argparse.ArgumentParser(description="批次装箱 Excel 幂等导入 -> ods_shipment_batch_excel")
    parser.add_argument("target", help="单个 .xlsx 文件路径或包含多个批次 Excel 的文件夹路径")
    parser.add_argument("--dry-run", action="store_true", help="仅解析打印行数与样本，不写数据库")
    args = parser.parse_args()

    files = collect_excel_files(Path(args.target))
    if not files:
        print(f"[WARN] 未找到任何 .xlsx 文件: {args.target}")
        return
    total = import_files(files, dry_run=args.dry_run)
    print(f"[DONE] 共处理 {len(files)} 个文件，合计 {total} 行")


if __name__ == "__main__":
    main()