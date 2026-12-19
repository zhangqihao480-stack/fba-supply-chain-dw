"""B3-05: 铭志物流商增量轨迹采集适配器 (API -> ods_logistics_track_raw)"""
from __future__ import annotations

import argparse
import os
import sys
import time
from pathlib import Path
from typing import Any

import requests

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from pipelines.adapters.base import BaseCarrierAdapter, load_local_env


class MingzhiAdapter(BaseCarrierAdapter):
    carrier_code = "mingzhi"
    ingest_source = "api_sync"

    def __init__(self) -> None:
        load_local_env()
        self.api_url = os.getenv("MINGZHI_API_URL", "").strip()
        self.api_token = os.getenv("MINGZHI_API_TOKEN", "").strip()
        self.api_cookie = os.getenv("MINGZHI_COOKIE", "").strip()
        self.timeout = int(os.getenv("MINGZHI_TIMEOUT", "15"))
        self.sleep_sec = float(os.getenv("MINGZHI_SLEEP_SEC", "0.5"))
        self.session = requests.Session()
        self.session.headers.update(
            {
                "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64)",
                "Accept": "application/json, text/plain, */*",
            }
        )
        if self.api_token:
            self.session.headers["Authorization"] = self.api_token
        if self.api_cookie:
            self.session.headers["Cookie"] = self.api_cookie

    def _normalize_payload(self, order_num: str, resp_json: dict[str, Any]) -> dict[str, Any] | None:
        """兼容接口外层包裹(data/list)并统一对齐 ODS 顶层 7 键结构"""
        body = resp_json.get("data", resp_json)
        if isinstance(body, list):
            body = body[0] if body else None
        if not isinstance(body, dict) or not body.get("track_list"):
            return None
        return {
            "order_id": body.get("order_id"),
            "order_num": body.get("order_num") or order_num,
            "warehouse_code": body.get("warehouse_code"),
            "product_name": body.get("product_name"),
            "country_code": body.get("country_code"),
            "tracking_num": body.get("tracking_num"),
            "track_list": body.get("track_list", []),
        }

    def fetch_tracking(self, order_num: str) -> dict[str, Any] | None:
        if not self.api_url:
            raise ValueError("未配置环境变量 MINGZHI_API_URL，请先在 .env 中填入铭志查询接口地址")

        last_err: Exception | None = None
        for attempt in range(1, 4):
            try:
                # 若旧采集脚本为 GET 请求或参数键名不同，仅需调整此处请求方式与参数键
                resp = self.session.post(
                    self.api_url,
                    json={"order_num": order_num},
                    timeout=self.timeout,
                )
                resp.raise_for_status()
                time.sleep(self.sleep_sec)
                return self._normalize_payload(order_num, resp.json())
            except Exception as exc:
                last_err = exc
                time.sleep(attempt * 1.5)
        raise RuntimeError(f"重试 3 次仍失败: {last_err}")


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="铭志在途货件增量轨迹同步 -> ods_logistics_track_raw")
    parser.add_argument("--orders", nargs="*", help="仅同步指定货件编号（留空则自动拉取全部在途铭志货件）")
    parser.add_argument("--dry-run", action="store_true", help="仅检查数据库连接、在途列表与历史哈希，不发起外网请求")
    return parser.parse_args()


if __name__ == "__main__":
    args = parse_args()
    adapter = MingzhiAdapter()
    adapter.sync(order_nums=args.orders, dry_run=args.dry_run)