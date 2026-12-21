"""D1-01: FBA 供应链数仓运营操作台与数据质量监控面板 (Streamlit)
功能：
1. 在途滞留预警总览 (ads_shipment_anomaly_monitor)
2. 人工台账补录与防锁死修正 (直写 dwd_shipment_manual_ext，自动提取 DQ04/DQ05 预警单号)
3. 数仓健康监控与一键库内重算 (meta_dq_check_log + meta_etl_job_log + run_daily_etl.py)
"""
from __future__ import annotations

import json
import subprocess
import sys
from datetime import datetime
from pathlib import Path
from typing import Any

import pandas as pd
import streamlit as st

import os

DB_NAME = os.getenv("DB_NAME", "fba_dw")

PROJECT_ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(PROJECT_ROOT))
from pipelines.adapters.base import get_db_conn

st.set_page_config(
    page_title="FBA 供应链数仓运营台",
    page_icon="🚢",
    layout="wide",
)

# 统一中文列名映射（涵盖 ADS 滞留监控、DQ 质检日志、ETL 作业日志）
COLUMN_LABELS: dict[str, str] = {
    # 在途滞留预警表
    "snapshot_date": "快照日期",
    "order_num": "货件编号",
    "batch_no": "发货批次",
    "carrier_code": "物流商代码",
    "carrier_name": "物流商",
    "channel_name": "渠道",
    "country_code": "国家代码",
    "country_name": "目的国",
    "warehouse_code": "FBA仓库",
    "current_stage": "当前阶段",
    "latest_status": "最新状态",
    "latest_event_time": "最新轨迹时间",
    "latest_event_desc": "最新轨迹描述",
    "aw_date": "出货日期",
    "ship_date": "出货日期",
    "dep_date": "开船日期",
    "arr_date": "到港日期",
    "del_date": "送达日期",
    "transit_days": "已在途天数",
    "stalled_days": "当前滞留天数",
    "baseline_level": "基线层级",
    "baseline_p50": "历史中位时效(P50)",
    "baseline_p75": "历史高分位时效(P75)",
    "predicted_eta": "预计送达(ETA)",
    "is_stalled_anomaly": "是否滞留异常",
    "anomaly_type": "异常类型",
    "anomaly_reason": "异常说明",
    "created_at": "创建时间",
    "updated_at": "更新时间",
    "stage_start_date": "当前阶段开始日期",
    "eta_confidence": "ETA置信度",
    # DQ 质检报告表
    "biz_date": "业务日期",
    "rule_code": "规则编码",
    "severity": "严重级别",
    "failed_count": "异常数",
    "rule_name": "规则名称",
    "sample_keys": "异常抽样单号",
    "checked_at": "巡检时间",
    # ELT 作业审计日志表
    "sync_batch": "调度批次",
    "step_name": "步骤名称",
    "status": "执行状态",
    "rows_affected": "影响行数",
    "duration_sec": "耗时(秒)",
    "finished_at": "完成时间",
    "error_msg": "错误信息",
}


def query_df(sql: str, params: tuple[Any, ...] = ()) -> pd.DataFrame:
    conn = get_db_conn()
    try:
        with conn.cursor() as cur:
            cur.execute(sql, params)
            rows = cur.fetchall()
        return pd.DataFrame(rows)
    finally:
        conn.close()


VALUE_LABELS: dict[str, dict[str, str]] = {
    # 第 1 页：在途滞留预警
    "current_stage": {
        "SHIPPED": "已出货",
        "SAILING": "海运在途",
        "ARRIVED_WAIT_DEL": "已到港待派送",
        "DELIVERED": "已送达",
        "SHELVED": "已上架",
        "WAIT_DEP": "待开船",
    },
    "eta_confidence": {
        "high": "高",
        "medium": "中",
        "low": "低",
    },
    # 第 3 页：DQ 质检报告
    "severity": {
        "ERROR": "阻断",
        "WARN": "预警",
        "INFO": "提示",
    },
    # 第 3 页：ELT 作业审计日志
    "status": {
        "success": "成功",
        "failed": "失败",
        "running": "运行中",
        "skipped": "已跳过",
    },
    "step_name": {
        "ods_mingzhi_sync": "ODS-铭志轨迹同步",
        "dwd_track_event": "DWD-轨迹明细展开",
        "dwd_item_detail": "DWD-装箱明细清洗",
        "dws_shipment_current": "DWS-货件宽表合成",
        "dws_batch_summary": "DWS-批次汇总宽表",
        "ads_sla_baseline": "ADS-SLA动态基线计算",
        "ads_monthly_scorecard": "ADS-月度成本时效评分卡",
        "ads_anomaly_monitor": "ADS-在途滞留监控",
        "ads_export_view": "ADS-23列导出视图",
        "dq_checks": "DQ-质量门禁巡检",
        "export_excel_23col": "导出-23列货件时效表",
        "batch_excel_import": "ODS-批次Excel导入",
        "ods_sync_mingzhi": "ODS-铭志轨迹同步",
        "legacy_dws_sync": "历史库-DWS数据迁移",
    },
}


def to_cn_columns(df: pd.DataFrame) -> pd.DataFrame:
    out = df.copy()
    for col, mapping in VALUE_LABELS.items():
        if col in out.columns:
            out[col] = out[col].replace(mapping)
    return out.rename(columns={c: COLUMN_LABELS[c] for c in out.columns if c in COLUMN_LABELS})


def upsert_manual_ext(order_num: str, fields: dict[str, Any]) -> None:
    """动态对齐 dwd_shipment_manual_ext 真实列并执行幂等写入"""
    conn = get_db_conn()
    try:
        with conn.cursor() as cur:
            cur.execute(f"SHOW COLUMNS FROM {DB_NAME}.dwd_shipment_manual_ext")
            table_cols = {r["Field"] for r in cur.fetchall()}

            payload = {"order_num": order_num.strip()}
            for k, v in fields.items():
                if k in table_cols:
                    payload[k] = v
            if "updated_at" in table_cols:
                payload["updated_at"] = datetime.now()

            cols = list(payload.keys())
            col_sql = ", ".join(cols)
            val_sql = ", ".join(["%s"] * len(cols))
            upd_sql = ", ".join(f"{c} = VALUES({c})" for c in cols if c != "order_num")

            sql = f"""
                INSERT INTO {DB_NAME}.dwd_shipment_manual_ext ({col_sql})
                VALUES ({val_sql})
                ON DUPLICATE KEY UPDATE {upd_sql}
            """
            cur.execute(sql, tuple(payload[c] for c in cols))
        conn.commit()
    finally:
        conn.close()


def render_tab_anomaly() -> None:
    st.subheader("在途货件滞留预警")
    df = query_df(
        f"""
        SELECT *
        FROM {DB_NAME}.ads_shipment_anomaly_monitor
        WHERE snapshot_date = (SELECT MAX(snapshot_date) FROM {DB_NAME}.ads_shipment_anomaly_monitor)
        """
    )
    if df.empty:
        st.info("暂无在途监控数据，请先运行每日 ELT 管道。")
        return

    sort_cols = [c for c in ["is_stalled_anomaly", "stalled_days"] if c in df.columns]
    if sort_cols:
        df = df.sort_values(by=sort_cols, ascending=[False] * len(sort_cols))

    total_cnt = len(df)
    stalled_cnt = int((df["is_stalled_anomaly"] == 1).sum()) if "is_stalled_anomaly" in df.columns else 0
    max_stalled = int(df["stalled_days"].fillna(0).max()) if "stalled_days" in df.columns else 0

    c1, c2, c3 = st.columns(3)
    c1.metric("当前在途总票数", f"{total_cnt} 票")
    c2.metric(
        "滞留异常预警",
        f"{stalled_cnt} 票",
        delta="需优先催柜" if stalled_cnt > 0 else "全绿",
        delta_color="inverse",
    )
    c3.metric("当前最长滞留", f"{max_stalled} 天")

    only_anomaly = st.checkbox("仅看滞留异常货件", value=False)
    view_df = df[df["is_stalled_anomaly"] == 1] if (only_anomaly and "is_stalled_anomaly" in df.columns) else df
    st.dataframe(to_cn_columns(view_df), use_container_width=True, hide_index=True)


def render_tab_manual() -> None:
    st.subheader("人工台账补录（人工优先，防 API 覆盖）")

    dq_df = query_df(
        f"""
        SELECT rule_code, sample_keys
        FROM {DB_NAME}.meta_dq_check_log
        WHERE biz_date = (SELECT MAX(biz_date) FROM {DB_NAME}.meta_dq_check_log)
          AND rule_code IN ('DQ04_TERMINAL_MISSING_DEL', 'DQ05_COST_OUTLIER')
          AND failed_count > 0
        """
    )
    flagged_orders: list[str] = []
    for _, row in dq_df.iterrows():
        raw_keys = row["sample_keys"]
        if isinstance(raw_keys, str):
            try:
                flagged_orders.extend(json.loads(raw_keys))
            except Exception:
                pass
        elif isinstance(raw_keys, list):
            flagged_orders.extend(raw_keys)
    flagged_orders = sorted(set(flagged_orders))

    col_left, col_right = st.columns([1, 2])
    with col_left:
        if flagged_orders:
            selected_flag = st.selectbox("快捷选择质检预警单号（缺日期/漏费用）", ["(手动输入)"] + flagged_orders)
        else:
            selected_flag = "(手动输入)"
    with col_right:
        default_order = "" if selected_flag == "(手动输入)" else selected_flag
        order_num = st.text_input("输入或确认货件编号", value=default_order).strip()

    if not order_num:
        st.caption("请输入货件编号，或从左侧下拉框选择质检预警单号进行补录。")
        return

    cur_df = query_df(
        f"SELECT * FROM {DB_NAME}.dws_shipment_current WHERE order_num = %s",
        (order_num,),
    )
    if cur_df.empty:
        st.warning(f"未在货件宽表中找到单号：{order_num}")
        return

    rec = cur_df.iloc[0].to_dict()
    st.info(
        f"当前状态：{rec.get('latest_status', '-')} | "
        f"计费重：{rec.get('weight_kg', '-')} kg | "
        f"现总费：{rec.get('total_cost', '-')}"
    )

    with st.form("manual_backfill_form"):
        f1, f2, f3, f4 = st.columns(4)
        aw_val = f1.date_input("出货日期", value=rec.get("aw_date") if pd.notna(rec.get("aw_date")) else None)
        dep_val = f2.date_input("开船日期", value=rec.get("dep_date") if pd.notna(rec.get("dep_date")) else None)
        arr_val = f3.date_input("到港日期", value=rec.get("arr_date") if pd.notna(rec.get("arr_date")) else None)
        del_val = f4.date_input("送达日期", value=rec.get("del_date") if pd.notna(rec.get("del_date")) else None)

        c1, c2, c3 = st.columns(3)
        unit_price = c1.number_input(
            "公斤单价 (元/kg)",
            min_value=0.0,
            value=float(rec["unit_price"]) if pd.notna(rec.get("unit_price")) else 0.0,
            step=0.1,
        )
        total_cost = c2.number_input(
            "头程总费用 (元)",
            min_value=0.0,
            value=float(rec["total_cost"]) if pd.notna(rec.get("total_cost")) else 0.0,
            step=10.0,
        )
        status_options = ["", "在途", "已送达", "上架", "异常"]
        cur_st = rec.get("latest_status") if rec.get("latest_status") in status_options else ""
        manual_status = c3.selectbox("人工锁定状态 (可选)", status_options, index=status_options.index(cur_st))

        submitted = st.form_submit_button("保存到人工台账", type="primary")
        if submitted:
            upsert_manual_ext(
                order_num=order_num,
                fields={
                    "aw_date": aw_val,
                    "dep_date": dep_val,
                    "arr_date": arr_val,
                    "del_date": del_val,
                    "unit_price": unit_price if unit_price > 0 else None,
                    "total_cost": total_cost if total_cost > 0 else None,
                    "manual_status": manual_status or None,
                    "latest_status": manual_status or None,
                },
            )
            st.success(f"已保存 {order_num} 的补录记录！切到「数仓健康与调度」页点击一键重算即可生效。")


def render_tab_dq_ops() -> None:
    st.subheader("数仓质量门禁与调度审计")

    if st.button("一键执行库内全链路重算", type="primary"):
        with st.spinner("正在执行 DWD -> DWS -> ADS -> DQ 巡检..."):
            res = subprocess.run(
                [sys.executable, str(PROJECT_ROOT / "pipelines" / "run_daily_etl.py"), "--skip-api"],
                cwd=str(PROJECT_ROOT),
                capture_output=True,
                text=True,
            )
        if res.returncode == 0:
            st.success("全链路重算完成且 DQ 阻断门禁全绿！")
        else:
            st.error(f"执行异常或触发 DQ 门禁 (退出码 {res.returncode})")
        output_text = res.stdout + ("\n" + res.stderr if res.stderr else "")
        st.code(output_text, language="text")

    st.markdown("**最新 7 条数据质量巡检结果**")
    dq_df = query_df(
        f"""
        SELECT biz_date, rule_code, severity, failed_count, rule_name, sample_keys, checked_at
        FROM {DB_NAME}.meta_dq_check_log
        WHERE biz_date = (SELECT MAX(biz_date) FROM {DB_NAME}.meta_dq_check_log)
        ORDER BY rule_code
        """
    )
    st.dataframe(to_cn_columns(dq_df), use_container_width=True, hide_index=True)

    st.markdown("**最近 15 条 ELT 作业审计日志**")
    job_df = query_df(
        f"""
        SELECT sync_batch, step_name, status, rows_affected, duration_sec, finished_at, error_msg
        FROM {DB_NAME}.meta_etl_job_log
        ORDER BY id DESC
        LIMIT 15
        """
    )
    st.dataframe(to_cn_columns(job_df), use_container_width=True, hide_index=True)


def main() -> None:
    st.title("FBA 供应链数仓运营与质量监控台")
    tab1, tab2, tab3 = st.tabs(["在途滞留预警", "人工台账补录", "数仓健康与调度"])
    with tab1:
        render_tab_anomaly()
    with tab2:
        render_tab_manual()
    with tab3:
        render_tab_dq_ops()


if __name__ == "__main__":
    main()