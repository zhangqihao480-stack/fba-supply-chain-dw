"""C1-01: FBA 供应链数仓每日 ELT 全链路编排脚本 (ODS -> DWD -> DWS -> ADS -> DQ门禁)
特性：步骤级耗时审计落库(meta_etl_job_log)、断点续跑(--from-step)、DQ ERROR阻断门禁(非0退出码对接DolphinScheduler)
"""
from __future__ import annotations

import argparse
import os
import subprocess
import sys
from datetime import date, datetime
from pathlib import Path

import pymysql
from pymysql.constants import CLIENT

PROJECT_ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(PROJECT_ROOT))
from pipelines.adapters.base import load_local_env

API_STEPS = {"ods_mingzhi_sync", "ods_sync_mingzhi", "ods_sync_lezhong"}

# 定义全链路 DAG 步骤：(步骤名, 类型 sql/py, 相对路径)
PIPELINE_STEPS: list[tuple[str, str, str]] = [
    ("ods_sync_mingzhi",      "py",  "pipelines/adapters/mingzhi_adapter.py"),
    ("ods_sync_lezhong",      "py",  "pipelines/adapters/lezhong_adapter.py"),
    ("dwd_track_event",       "sql", "sql/01_dwd/01_load_dwd_logistics_track_event.sql"),
    ("dwd_item_detail",       "sql", "sql/01_dwd/02_load_dwd_shipment_item_detail.sql"),
    ("dws_shipment_current",  "sql", "sql/02_dws/01_load_dws_shipment_current.sql"),
    ("dws_batch_summary",     "sql", "sql/02_dws/02_load_dws_batch_summary.sql"),
    ("ads_sla_baseline",      "py",  "pipelines/analytics/calc_sla_baseline.py"),
    ("ads_monthly_scorecard", "sql", "sql/03_ads/01_load_ads_carrier_cost_sla_monthly.sql"),
    ("ads_anomaly_monitor",   "sql", "sql/03_ads/02_load_ads_shipment_anomaly_monitor.sql"),
    ("ads_export_view",       "sql", "sql/03_ads/03_create_vw_shipment_export_23col.sql"),
    ("dq_checks",             "sql", "sql/04_dq/01_run_dq_checks.sql"),
]


def get_multi_stmt_conn() -> pymysql.connections.Connection:
    load_local_env()
    return pymysql.connect(
        host=os.getenv("DB_HOST", "127.0.0.1"),
        port=int(os.getenv("DB_PORT", "3306")),
        user=os.getenv("DB_USER", "root"),
        password=os.getenv("DB_PASSWORD", ""),
        database=os.getenv("DB_NAME", "fba_dw"),
        charset="utf8mb4",
        client_flag=CLIENT.MULTI_STATEMENTS,
        cursorclass=pymysql.cursors.DictCursor,
    )


def write_step_log(
    sync_batch: str,
    step_name: str,
    status: str,
    rows_affected: int,
    started_at: datetime,
    error_msg: str | None = None,
) -> None:
    finished_at = datetime.now()
    duration_sec = max(0, round((finished_at - started_at).total_seconds(), 2))
    conn = get_multi_stmt_conn()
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
                    step_name,
                    status,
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


def run_sql_file(sql_path: Path) -> int:
    sql_text = sql_path.read_text(encoding="utf-8").strip()
    if not sql_text:
        return 0
    conn = get_multi_stmt_conn()
    total_affected = 0
    try:
        with conn.cursor() as cur:
            cur.execute(sql_text)
            if cur.rowcount > 0:
                total_affected += cur.rowcount
            while cur.nextset():
                if cur.rowcount > 0:
                    total_affected += cur.rowcount
        conn.commit()
        return total_affected
    except Exception:
        conn.rollback()
        raise
    finally:
        conn.close()


def run_py_script(py_path: Path) -> None:
    result = subprocess.run(
        [sys.executable, str(py_path)],
        cwd=str(PROJECT_ROOT),
        check=False,
    )
    if result.returncode != 0:
        raise RuntimeError(f"脚本退出码异常: returncode={result.returncode}")


def check_dq_gate() -> list[dict]:
    """检查当日是否存在 ERROR 级别的 DQ 异常（阻断门禁）"""
    conn = get_multi_stmt_conn()
    try:
        with conn.cursor() as cur:
            cur.execute(
                """
                SELECT rule_code, severity, failed_count, rule_name, sample_keys
                FROM fba_dw.meta_dq_check_log
                WHERE biz_date = CURDATE()
                ORDER BY rule_code
                """
            )
            rows = cur.fetchall()
    finally:
        conn.close()

    print("\n--- 当日 DQ 质检报告 ---")
    errors = []
    for r in rows:
        tag = (
            "FAIL"
            if (r["severity"] == "ERROR" and r["failed_count"] > 0)
            else ("WARN" if r["failed_count"] > 0 else "PASS")
        )
        print(f"  [{tag:4s}] {r['rule_code']} ({r['severity']}) failed={r['failed_count']} | {r['rule_name']}")
        if r["severity"] == "ERROR" and r["failed_count"] > 0:
            errors.append(r)
    return errors


def parse_args() -> argparse.Namespace:
    step_names = [s[0] for s in PIPELINE_STEPS]
    parser = argparse.ArgumentParser(description="FBA 供应链数仓每日 ELT 全链路编排脚本")
    parser.add_argument("--skip-api", action="store_true", help="跳过外网 API 采集（铭志/乐众），仅执行库内 SQL + SLA + DQ")
    parser.add_argument("--from-step", choices=step_names, help="从指定步骤开始断点续跑")
    parser.add_argument("--dry-run", action="store_true", help="仅打印执行计划，不实际运行")
    return parser.parse_args()


def main() -> None:
    args = parse_args()
    sync_batch = f"{datetime.now():%Y%m%d_%H%M%S}_daily_etl"
    steps = list(PIPELINE_STEPS)

    if args.from_step:
        start_idx = next(i for i, s in enumerate(steps) if s[0] == args.from_step)
        steps = steps[start_idx:]
    if args.skip_api:
        steps = [s for s in steps if s[0] not in API_STEPS]

    print(f"=== 启动每日 ELT 管道 | batch={sync_batch} | 共 {len(steps)} 步 ===")
    if args.dry_run:
        for idx, (name, kind, rel_path) in enumerate(steps, start=1):
            print(f"  [{idx:02d}] ({kind.upper():3s}) {name:22s} -> {rel_path}")
        return

    api_warnings: list[str] = []
    for idx, (name, kind, rel_path) in enumerate(steps, start=1):
        full_path = PROJECT_ROOT / rel_path
        if not full_path.exists():
            raise FileNotFoundError(f"缺少管道文件: {full_path}")

        started_at = datetime.now()
        print(f"\n[{idx:02d}/{len(steps):02d}] 执行 {name} ({rel_path}) ...")
        try:
            rows_affected = 0
            if kind == "sql":
                rows_affected = run_sql_file(full_path)
            else:
                run_py_script(full_path)
            elapsed = (datetime.now() - started_at).total_seconds()
            # 铭志与乐众适配器内部均已写作业日志，其余步骤由编排器统一记账
            if name not in API_STEPS:
                write_step_log(sync_batch, name, "success", rows_affected, started_at)
            print(f"  [OK] {name} 完成 (耗时 {elapsed:.1f}s)")
        except Exception as exc:
            if name in API_STEPS:
                api_warnings.append(f"{name}: {exc}")
                print(f"  [WARN] 采集渠道 {name} 异常，继续执行后续步骤: {exc}")
                continue
            write_step_log(sync_batch, name, "failed", 0, started_at, str(exc))
            print(f"  [ERROR] {name} 失败: {exc}")
            sys.exit(1)

    if any(s[0] == "dq_checks" for s in steps):
        dq_errors = check_dq_gate()
        if dq_errors:
            print(f"\n[BLOCKED] 触发 DQ 阻断门禁：共 {len(dq_errors)} 条 ERROR 规则未通过，任务退出码=2")
            sys.exit(2)

    if api_warnings:
        print(f"\n=== 每日 ELT 管道完成（部分采集告警） | batch={sync_batch} ===")
        for msg in api_warnings:
            print(f"  [WARN] {msg}")
    else:
        print(f"\n=== 每日 ELT 管道全部成功完成 | batch={sync_batch} ===")


if __name__ == "__main__":
    main()