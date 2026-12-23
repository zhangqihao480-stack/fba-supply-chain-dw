"""乐众 (Lezhong) 物流商增量轨迹采集适配器
接口：POST application/x-www-form-urlencoded (强制直连，绕过系统代理防 403)
标准化输出契约对齐 01_load_dwd_logistics_track_event.sql 的 JSON_TABLE 结构：
- order_num / tracking_num / country_code / track_list[*]
- 含「POD」且含「上传/UPLOAD」的节点自动归入 track_code='POD_UPLOAD'，精准触发 del_date
"""
from __future__ import annotations

import argparse
import json
import os
import sys
import time
from pathlib import Path
from typing import Any

import requests

PROJECT_ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(PROJECT_ROOT))
from pipelines.adapters.base import BaseCarrierAdapter, load_local_env


def is_pod_upload_node(description: str) -> bool:
    """判定是否为乐众 POD 上传节点（严格作为 del_date 依据）"""
    upper = (description or "").upper()
    return "POD" in upper and ("上传" in upper or "UPLOAD" in upper)


class LezhongAdapter(BaseCarrierAdapter):
    carrier_code = "lezhong"
    ingest_source = "api_sync"

    def __init__(self) -> None:
        load_local_env()
        self.track_url = os.getenv(
            "LZ_TRACK_URL",
            "http://www.lelefba.com/webService/PublicService.asmx/ServiceInterfaceUTF8",
        )
        self.service_method = os.getenv("LZ_SERVICE_METHOD", "gettrack")
        self.app_token = os.getenv("LZ_APP_TOKEN", "").strip()
        self.app_key = os.getenv("LZ_APP_KEY", "").strip()
        self.timeout = int(os.getenv("LZ_TIMEOUT", "30"))
        self.sleep_sec = float(os.getenv("LZ_REQUEST_INTERVAL", "0.3"))

        self.session = requests.Session()
        self.session.trust_env = False  # 绕过系统代理，避免 403
        self.session.headers.update(
            {
                "Content-Type": "application/x-www-form-urlencoded; charset=utf-8",
                "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) fba-dw-etl/1.0",
            }
        )

    def _validate_credentials(self) -> None:
        if not self.app_token or not self.app_key:
            raise ValueError("缺少乐众 API 凭证：请在 .env 中配置 LZ_APP_TOKEN 和 LZ_APP_KEY。")

    def _normalize_payload(self, order_num: str, item: dict[str, Any]) -> dict[str, Any] | None:
        raw_details = item.get("details") or []
        if not isinstance(raw_details, list) or not raw_details:
            return None

        # 按时间升序重排，保证 payload_hash 稳定
        sorted_details = sorted(
            raw_details,
            key=lambda x: str(x.get("track_occur_date") or ""),
        )

        track_list: list[dict[str, Any]] = []
        for node in sorted_details:
            desc = (node.get("track_description") or node.get("track_description_en") or "").strip()
            raw_code = (node.get("track_code") or "").strip()
            norm_code = "POD_UPLOAD" if is_pod_upload_node(desc) else raw_code

            track_list.append(
                {
                    "track_code": norm_code,
                    # track_name 与 description 保持一致，避免 DWS 拼接最新动态时重复加前缀
                    "track_name": desc,
                    "location": (node.get("track_location") or "").strip(),
                    "description": desc,
                    "create_date": (node.get("track_occur_date") or "").strip(),
                }
            )

        return {
            "order_id": "",
            "order_num": (item.get("shipper_hawbcode") or order_num).strip(),
            "warehouse_code": "",
            "product_name": "",
            "country_code": (item.get("destination_country") or "").strip(),
            "tracking_num": (item.get("server_hawbcode") or "").strip(),
            "track_status": (item.get("track_status") or "").strip(),
            "track_status_name": (item.get("track_status_name") or "").strip(),
            "pod_url": (item.get("pod_url") or "").strip(),
            "track_list": track_list,
        }

    def fetch_tracking(self, order_num: str) -> dict[str, Any] | None:
        self._validate_credentials()
        form_data = {
            "appToken": self.app_token,
            "appKey": self.app_key,
            "serviceMethod": self.service_method,
            "paramsJson": json.dumps({"tracking_number": order_num}, ensure_ascii=False),
        }

        last_err: Exception | None = None
        for attempt in range(1, 4):
            try:
                resp = self.session.post(
                    self.track_url,
                    data=form_data,
                    timeout=self.timeout,
                    proxies={"http": None, "https": None},
                )
                resp.raise_for_status()
                body = resp.json()

                if body.get("success") != 1:
                    msg = body.get("cnmessage") or body.get("message") or str(body)
                    # 无轨迹记录不算系统故障，返回 None 跳过
                    if "未找到" in str(msg) or "不存在" in str(msg) or "暂无" in str(msg):
                        return None
                    raise RuntimeError(f"乐众接口返回失败: {msg}")

                data_list = body.get("data") or []
                if not isinstance(data_list, list) or not data_list:
                    return None

                matched = next(
                    (d for d in data_list if str(d.get("shipper_hawbcode") or "").strip() == order_num),
                    data_list[0],
                )
                if self.sleep_sec > 0:
                    time.sleep(self.sleep_sec)
                return self._normalize_payload(order_num, matched)
            except Exception as exc:
                last_err = exc
                if attempt < 3:
                    time.sleep(attempt * 1.5)

        raise RuntimeError(f"乐众单号 {order_num} 拉取失败（重试 3 次）: {last_err}")


def main() -> None:
    parser = argparse.ArgumentParser(description="乐众物流商增量轨迹采集适配器")
    parser.add_argument("--orders", nargs="*", default=None, help="指定查询单号列表（默认自动从 DWS 拉取在途/补查单）")
    parser.add_argument("--dry-run", action="store_true", help="仅打印待拉取清单，不请求接口")
    args = parser.parse_args()

    adapter = LezhongAdapter()
    adapter.sync(order_nums=args.orders, dry_run=args.dry_run)


if __name__ == "__main__":
    main()