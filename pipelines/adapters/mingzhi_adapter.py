"""B3-05: 铭志物流商增量轨迹采集适配器 (登录拿Bearer Token -> API -> ods_logistics_track_raw)"""
from __future__ import annotations

import argparse
import os
import sys
import time
from pathlib import Path
from typing import Any
from urllib.parse import urljoin

import requests

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from pipelines.adapters.base import BaseCarrierAdapter, load_local_env

NO_PROXY = {"http": None, "https": None}


class MingzhiAdapter(BaseCarrierAdapter):
    carrier_code = "mingzhi"
    ingest_source = "api_sync"

    def __init__(self) -> None:
        load_local_env()
        self.api_base = os.getenv("MINGZHI_API_BASE", "").strip().rstrip("/")
        self.login_url = self._build_url(os.getenv("MINGZHI_LOGIN_URL", "/auth/login/"))
        self.track_url = self._build_url(os.getenv("MINGZHI_TRACK_URL", "/api/FbaOrderParcelTrack/"))
        self.username = os.getenv("MINGZHI_USERNAME", "").strip()
        self.password = os.getenv("MINGZHI_PASSWORD", "").strip()
        self.origin = os.getenv("MINGZHI_ORIGIN", "http://erp.mz56.com").strip().rstrip("/")
        self.timeout = int(os.getenv("MINGZHI_TIMEOUT", "60"))
        self.sleep_sec = float(os.getenv("MINGZHI_SLEEP_SEC", "0.5"))

        self._token: str | None = None
        self.session = requests.Session()
        self.session.trust_env = False  # 绕过系统代理，与旧脚本 proxies=None 保持一致
        self.session.headers.update(
            {
                "Content-Type": "application/json",
                "Origin": self.origin,
                "Referer": f"{self.origin}/",
                "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64)",
            }
        )

    def _build_url(self, path_or_url: str) -> str:
        raw = path_or_url.strip()
        if raw.startswith(("http://", "https://")):
            return raw
        if not self.api_base:
            return ""
        return urljoin(f"{self.api_base}/", raw.lstrip("/"))

    def _login(self) -> str:
        if not self.login_url or not self.username or not self.password:
            raise ValueError("请在 .env 中完整配置 MINGZHI_API_BASE / MINGZHI_USERNAME / MINGZHI_PASSWORD")
        resp = self.session.post(
            self.login_url,
            json={"username": self.username, "password": self.password},
            proxies=NO_PROXY,
            timeout=15,
        )
        resp.raise_for_status()
        data = resp.json()
        token = data.get("token")
        if not token:
            raise RuntimeError(f"铭志登录失败: {data}")
        self._token = token
        return token

    def _get_token(self) -> str:
        return self._token or self._login()

    def _normalize_payload(self, order_num: str, resp_json: dict[str, Any]) -> dict[str, Any] | None:
        """校验 code=200 并对齐 ODS 顶层 7 键结构"""
        if resp_json.get("code") != 200:
            raise RuntimeError(f"接口返回异常: {resp_json}")
        body = resp_json.get("data")
        if isinstance(body, list):
            # 优先精确匹配当前单号，否则取首条
            matched = next((x for x in body if isinstance(x, dict) and x.get("order_num") == order_num), None)
            body = matched or (body[0] if body else None)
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
        if not self.track_url:
            raise ValueError("未配置 MINGZHI_API_BASE 或 MINGZHI_TRACK_URL")

        last_err: Exception | None = None
        for attempt in range(1, 4):
            try:
                token = self._get_token()
                resp = self.session.post(
                    self.track_url,
                    json={"order_nums": order_num},
                    headers={"Authorization": f"Bearer {token}"},
                    proxies=NO_PROXY,
                    timeout=self.timeout,
                )
                if resp.status_code == 401:
                    self._token = None
                    token = self._login()
                    resp = self.session.post(
                        self.track_url,
                        json={"order_nums": order_num},
                        headers={"Authorization": f"Bearer {token}"},
                        proxies=NO_PROXY,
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