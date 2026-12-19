"""B2-01: 计算三级时效SLA基线 (MAD去极值 + 指数时间衰减 P50/P75) 并幂等写入 ads_logistics_sla_baseline"""
import math
import os
import statistics
from collections import defaultdict
from datetime import date
from pathlib import Path
import pymysql

HALF_LIFE_DAYS = 180.0
DECAY_LAMBDA = math.log(2.0) / HALF_LIFE_DAYS
STAGES = [
    ("ship_dep", "ship_to_dep_days"),
    ("dep_arr",  "dep_to_arr_days"),
    ("arr_del",  "arr_to_del_days"),
]
MIN_SAMPLES = {"warehouse": 3, "channel": 3, "country": 1}


def load_local_env() -> None:
    env_path = Path(__file__).resolve().parents[2] / ".env"
    if not env_path.exists():
        return
    for raw in env_path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        os.environ.setdefault(k.strip(), v.strip().strip('"').strip("'"))


def mad_filter(samples: list[tuple[int, date | None]]) -> list[tuple[int, date | None]]:
    """样本 >= 5 时用修正 Z-score (3 * 1.4826 * MAD) 剔除极端异常时效"""
    if len(samples) < 5:
        return samples
    vals = [v for v, _ in samples]
    med = statistics.median(vals)
    mad = statistics.median([abs(v - med) for v in vals])
    if mad == 0:
        return samples
    threshold = 3.0 * 1.4826 * mad
    cleaned = [s for s in samples if abs(s[0] - med) <= threshold]
    return cleaned if len(cleaned) >= 3 else samples


def weighted_quantile(pairs: list[tuple[int, float]], q: float) -> float:
    """按耗时升序计算指数衰减加权分位数"""
    pairs.sort(key=lambda x: x[0])
    total_w = sum(w for _, w in pairs)
    if total_w <= 0:
        return float(pairs[0][0])
    cum_w = 0.0
    for val, w in pairs:
        cum_w += w
        if cum_w / total_w >= q:
            return float(val)
    return float(pairs[-1][0])


def summarize(samples: list[tuple[int, date | None]], calc_dt: date) -> tuple:
    cleaned = mad_filter(samples)
    weighted = []
    for val, aw_dt in cleaned:
        age = max(0, (calc_dt - aw_dt).days) if aw_dt else 365
        weighted.append((val, math.exp(-DECAY_LAMBDA * age)))
    w_mean = sum(v * w for v, w in weighted) / sum(w for _, w in weighted)
    vals = [v for v, _ in cleaned]
    return (
        round(weighted_quantile(weighted, 0.50), 2),
        round(weighted_quantile(weighted, 0.75), 2),
        round(w_mean, 2),
        min(vals),
        max(vals),
        len(cleaned),
    )


def build_rows(records: list[dict], calc_dt: date) -> list[tuple]:
    buckets: dict[tuple, list[tuple[int, date | None]]] = defaultdict(list)
    for r in records:
        ct = (r["country_name"] or "").strip()
        ch = (r["channel_name"] or "").strip()
        wh = (r["warehouse_code"] or "").strip()
        if not ct:
            continue
        for stage_metric, col in STAGES:
            val = r[col]
            if val is None or val <= 0:
                continue
            item = (int(val), r["aw_date"])
            buckets[("country", ct, "", "", stage_metric)].append(item)
            if ch:
                buckets[("channel", ct, ch, "", stage_metric)].append(item)
            if ch and wh:
                buckets[("warehouse", ct, ch, wh, stage_metric)].append(item)

    rows = []
    for (lvl, ct, ch, wh, stage), samples in buckets.items():
        if len(samples) < MIN_SAMPLES[lvl]:
            continue
        p50, p75, mean_d, min_d, max_d, cnt = summarize(samples, calc_dt)
        rows.append((calc_dt, lvl, ct, ch, wh, stage, p50, p75, mean_d, min_d, max_d, cnt))
    return rows


def main() -> None:
    load_local_env()
    calc_dt = date.today()
    conn = pymysql.connect(
        host=os.getenv("DB_HOST", "127.0.0.1"),
        port=int(os.getenv("DB_PORT", "3306")),
        user=os.getenv("DB_USER", "root"),
        password=os.getenv("DB_PASSWORD", ""),
        database=os.getenv("DB_NAME", "fba_dw"),
        charset="utf8mb4",
        cursorclass=pymysql.cursors.DictCursor,
    )
    fetch_sql = """
        SELECT country_name, channel_name, warehouse_code, aw_date,
               ship_to_dep_days, dep_to_arr_days, arr_to_del_days
        FROM fba_dw.dws_shipment_current
        WHERE country_name IS NOT NULL
    """
    upsert_sql = """
        INSERT INTO fba_dw.ads_logistics_sla_baseline (
            calc_date, baseline_level, country_name, channel_name, warehouse_code,
            stage_metric, p50_days, p75_days, mean_days, min_days, max_days, sample_cnt
        ) VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s)
        AS new_val
        ON DUPLICATE KEY UPDATE
            p50_days = new_val.p50_days, p75_days = new_val.p75_days,
            mean_days = new_val.mean_days, min_days = new_val.min_days,
            max_days = new_val.max_days, sample_cnt = new_val.sample_cnt
    """
    try:
        with conn.cursor() as cur:
            cur.execute(fetch_sql)
            rows = build_rows(cur.fetchall(), calc_dt)
            if rows:
                cur.executemany(upsert_sql, rows)
        conn.commit()
        print(f"[OK] ads_logistics_sla_baseline 更新完成 (calc_date={calc_dt}, 共 {len(rows)} 条基线)")
    finally:
        conn.close()


if __name__ == "__main__":
    main()