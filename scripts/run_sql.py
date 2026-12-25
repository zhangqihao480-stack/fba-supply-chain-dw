"""通用多语句 SQL 执行器（复用 .env 配置，无需本地安装 mysql CLI）

用法示例：
    python scripts/run_sql.py sql/05_reconcile/verify_dual_track_diff.sql
    python scripts/run_sql.py sql/04_dq/01_run_dq_checks.sql --db fba_dw_demo
"""
from __future__ import annotations

import argparse
import os
import sys
from pathlib import Path

PROJECT_ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(PROJECT_ROOT))

from pipelines.run_daily_etl import get_multi_stmt_conn


def _format_rows(rows: list[dict], max_col_width: int = 40) -> str:
    if not rows:
        return "(0 rows)"
    cols = list(rows[0].keys())
    str_rows = []
    widths = {c: len(str(c)) for c in cols}
    for r in rows:
        row_map = {}
        for c in cols:
            val = "" if r[c] is None else str(r[c])
            if len(val) > max_col_width:
                val = val[: max_col_width - 3] + "..."
            row_map[c] = val
            widths[c] = max(widths[c], len(val))
        str_rows.append(row_map)

    header = " | ".join(str(c).ljust(widths[c]) for c in cols)
    sep = "-+-".join("-" * widths[c] for c in cols)
    body = "\n".join(
        " | ".join(r[c].ljust(widths[c]) for c in cols) for r in str_rows
    )
    return f"{header}\n{sep}\n{body}\n({len(rows)} rows)"


def execute_sql_file(sql_path: Path, db_override: str | None = None) -> int:
    if not sql_path.is_file():
        raise FileNotFoundError(f"未找到 SQL 文件: {sql_path}")

    sql_text = sql_path.read_text(encoding="utf-8").strip()
    if not sql_text:
        print(f"[SKIP] SQL 文件为空: {sql_path}")
        return 0

    if db_override:
        os.environ["DB_NAME"] = db_override

    conn = get_multi_stmt_conn()
    total_affected = 0
    result_idx = 0
    try:
        with conn.cursor() as cur:
            cur.execute(sql_text)
            while True:
                if cur.description is not None:
                    result_idx += 1
                    rows = cur.fetchall()
                    print(f"\n--- Result Set #{result_idx} ---")
                    print(_format_rows(rows))
                elif cur.rowcount > 0:
                    total_affected += cur.rowcount
                if not cur.nextset():
                    break
        conn.commit()
        print(
            f"\n[OK] 执行完成: {sql_path.name} "
            f"(结果集 {result_idx} 个，影响行数 {total_affected})"
        )
        return total_affected
    except Exception:
        conn.rollback()
        raise
    finally:
        conn.close()


def main() -> None:
    parser = argparse.ArgumentParser(description="通用多语句 SQL 文件执行器")
    parser.add_argument("sql_file", help="SQL 文件路径（相对项目根目录或绝对路径）")
    parser.add_argument(
        "--db",
        default=None,
        help="覆盖 .env 中的 DB_NAME（例如 --db fba_dw_demo）",
    )
    args = parser.parse_args()

    raw_path = Path(args.sql_file)
    sql_path = raw_path if raw_path.is_absolute() else (PROJECT_ROOT / raw_path)
    execute_sql_file(sql_path, db_override=args.db)


if __name__ == "__main__":
    main()
