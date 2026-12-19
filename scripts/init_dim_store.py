"""A3-03: 初始化 dim_store（通过 .env 读取品牌前缀，防止真实品牌名进入 Git）"""
import os
from pathlib import Path
import pymysql

MARKETPLACES = [
    ("US", "美国",   "ATVPDKIKX0DER"),
    ("CA", "加拿大", "A2EUQ1WTGCTBG2"),
    ("MX", "墨西哥", "A1AM78C64UM0Y8"),
    ("BR", "巴西",   "A2Q3Y263D00KWC"),
]


def load_local_env() -> None:
    """读取项目根目录 .env（不覆盖已存在的系统环境变量）"""
    env_path = Path(__file__).resolve().parent.parent / ".env"
    if not env_path.exists():
        return
    for raw in env_path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        os.environ.setdefault(k.strip(), v.strip().strip('"').strip("'"))


def main() -> None:
    load_local_env()
    brand = os.getenv("STORE_BRAND_PREFIX", "DemoBrand").strip() or "DemoBrand"

    conn = pymysql.connect(
        host=os.getenv("DB_HOST", "127.0.0.1"),
        port=int(os.getenv("DB_PORT", "3306")),
        user=os.getenv("DB_USER", "root"),
        password=os.getenv("DB_PASSWORD", ""),
        database=os.getenv("DB_NAME", "fba_dw"),
        charset="utf8mb4",
    )

    sql = """
        INSERT INTO dim_store (store_code, store_name, country_code, country_name, marketplace_id, is_active)
        VALUES (%s, %s, %s, %s, %s, 1)
        AS new_val
        ON DUPLICATE KEY UPDATE
            store_name     = new_val.store_name,
            country_name   = new_val.country_name,
            marketplace_id = new_val.marketplace_id,
            is_active      = 1
    """

    rows = [
        (f"{brand}-{code}", f"{brand}-{code}", code, country, mkt_id)
        for code, country, mkt_id in MARKETPLACES
    ]

    try:
        with conn.cursor() as cur:
            cur.executemany(sql, rows)
        conn.commit()
        print(f"[OK] dim_store 初始化完成，写入/更新 {len(rows)} 个站点（前缀: {brand[:2]}***）")
    finally:
        conn.close()


if __name__ == "__main__":
    main()