"""多物流商轨迹采集适配器抽象基类（支持增量拉取、MD5哈希去重与作业日志审计）"""
from __future__ import annotations

import hashlib
import json
import os
from abc import ABC, abstractmethod
from datetime import date, datetime
from pathlib import Path
from typing import Any

import pymysql


def load_local_env() -> None:
    for parent in Path(__file__).resolve().parents:
        env_path = parent / ".env"
        if env_path.exists():
            for raw in env_path.read_text(encoding="utf-8").splitlines():
                line = raw.strip()
                if not line or line.startswith("#") or "=" not in line:
                    continue
                k, v = line.split("=", 1)
                os.environ.setdefault(k.strip(), v.strip().strip('"').strip("'"))
            return


def get_db_conn() -> pymysql.connections.Connection:
    load_local_env()
    return pymysql.connect(
        host=os.getenv("DB_HOST", "127.0.0.1"),
        port=int(os.getenv("DB_PORT", "3306")),
        user=os.getenv("DB_USER", "root"),
        password=os.getenv("DB_PASSWORD", ""),
        database=os.getenv("DB_NAME", "fba_dw"),
        charset="utf8mb4",
        cursorclass=pymysql.cursors.DictCursor,
    )


class BaseCarrierAdapter(ABC):
    carrier_code: str = ""
    ingest_source: str = "api_sync"

    @abstractmethod
    def fetch_tracking(self, order_num: str) -> dict[str, Any] | None:
        """向物流商接口请求单票轨迹，返回标准化顶层 JSON 字典；无数据时返回 None"""

    def get_active_orders(self, conn) -> list[str]:
            """获取待拉取货件：
            1. 未终态在途货件 (is_terminal = 0)
            2. 近 30 天内已上架但缺失送达日的补查货件（避免 DQ04 终态缺送达日断档）
            """
            sql = """
                SELECT order_num, COALESCE(aw_date, '1900-01-01') AS sort_dt
                FROM dws_shipment_current
                WHERE carrier_code = %s
                AND (
                    is_terminal = 0
                    OR (
                        latest_status = '上架'
                        AND del_date IS NULL
                        AND COALESCE(arr_date, aw_date) >= CURDATE() - INTERVAL 30 DAY
                    )
                )
                ORDER BY sort_dt DESC, order_num
            """
            with conn.cursor() as cur:
                cur.execute(sql, (self.carrier_code,))
                return [r["order_num"] for r in cur.fetchall()]

    def get_latest_hashes(
        self, conn: pymysql.connections.Connection, order_nums: list[str]
    ) -> dict[str, str]:
        """读取每票货最新一次入库的 MD5 哈希，用于报文无变化时跳过写入"""
        if not order_nums:
            return {}
        placeholders = ",".join(["%s"] * len(order_nums))
        sql = f"""
            SELECT order_num, payload_hash
            FROM (
                SELECT order_num, payload_hash,
                       ROW_NUMBER() OVER (PARTITION BY order_num ORDER BY ingested_at DESC, id DESC) AS rn
                FROM fba_dw.ods_logistics_track_raw
                WHERE carrier_code = %s
                  AND order_num IN ({placeholders})
            ) t
            WHERE rn = 1
        """
        with conn.cursor() as cur:
            cur.execute(sql, [self.carrier_code, *order_nums])
            return {r["order_num"]: r["payload_hash"] for r in cur.fetchall()}

    @staticmethod
    def canonical_hash(payload: dict[str, Any]) -> tuple[str, str]:
        raw_str = json.dumps(payload, ensure_ascii=False, sort_keys=True)
        return raw_str, hashlib.md5(raw_str.encode("utf-8")).hexdigest()

    def write_job_log(
        self,
        conn: pymysql.connections.Connection,
        sync_batch: str,
        status: str,
        rows_affected: int,
        started_at: datetime,
        error_msg: str | None = None,
    ) -> None:
        finished_at = datetime.now()
        duration_sec = max(0, round((finished_at - started_at).total_seconds(),2))
        sql = """
            INSERT INTO fba_dw.meta_etl_job_log (
                sync_batch, biz_date, step_name, status,
                rows_affected, started_at, finished_at, duration_sec, error_msg
            ) VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s)
        """
        with conn.cursor() as cur:
            cur.execute(
                sql,
                (
                    sync_batch,
                    date.today(),
                    f"ods_sync_{self.carrier_code}",
                    status,
                    rows_affected,
                    started_at,
                    finished_at,
                    duration_sec,
                    error_msg[:1000] if error_msg else None,
                ),
            )
        conn.commit()

    def sync(self, order_nums: list[str] | None = None, dry_run: bool = False) -> dict[str, int]:
        started_at = datetime.now()
        sync_batch = f"{started_at:%Y%m%d_%H%M%S}_{self.carrier_code}"
        conn = get_db_conn()
        stats = {"queried": 0, "inserted": 0, "unchanged": 0, "failed": 0}
        errors: list[str] = []

        try:
            targets = order_nums or self.get_active_orders(conn)
            stats["queried"] = len(targets)
            latest_hashes = self.get_latest_hashes(conn, targets)

            if dry_run:
                print(
                    f"[DRY-RUN] carrier={self.carrier_code}, 待拉取在途货件={len(targets)}, "
                    f"已有历史快照={len(latest_hashes)}"
                )
                return stats

            insert_sql = """
                INSERT INTO fba_dw.ods_logistics_track_raw (
                    carrier_code, ingest_source, order_num, payload_hash,
                    raw_payload, sync_batch, biz_date
                ) VALUES (%s, %s, %s, %s, %s, %s, %s)
            """
            today = date.today()
            for order_num in targets:
                try:
                    payload = self.fetch_tracking(order_num)
                    if not payload:
                        continue
                    raw_str, p_hash = self.canonical_hash(payload)
                    if latest_hashes.get(order_num) == p_hash:
                        stats["unchanged"] += 1
                        continue
                    with conn.cursor() as cur:
                        cur.execute(
                            insert_sql,
                            (
                                self.carrier_code,
                                self.ingest_source,
                                order_num,
                                p_hash,
                                raw_str,
                                sync_batch,
                                today,
                            ),
                        )
                    conn.commit()
                    latest_hashes[order_num] = p_hash
                    stats["inserted"] += 1
                except Exception as exc:
                    conn.rollback()
                    stats["failed"] += 1
                    errors.append(f"{order_num}: {exc}")

            status = "success" if stats["failed"] == 0 else ("partial" if stats["inserted"] > 0 else "failed")
            err_text = "; ".join(errors[:10]) if errors else None
            self.write_job_log(conn, sync_batch, status, stats["inserted"], started_at, err_text)
            print(f"[{status.upper()}] batch={sync_batch} stats={stats}")
            return stats
        except Exception as exc:
            self.write_job_log(conn, sync_batch, "failed", stats["inserted"], started_at, str(exc))
            raise
        finally:
            conn.close()