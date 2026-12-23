"""D1-01: FBA 供应链数仓运营操作台与数据质量监控面板 (Streamlit)
功能：
1. 在途滞留预警总览 (ads_shipment_anomaly_monitor)
2. 人工台账补录与防锁死修正 (直写 dwd_shipment_manual_ext + 同步写入 sys_audit_log)
3. 数仓健康监控、一键库内重算与人工变更审计 (meta_dq_check_log + meta_etl_job_log + sys_audit_log)
"""
from __future__ import annotations

import json
import os
import subprocess
import sys
from datetime import date, datetime
from decimal import Decimal
from pathlib import Path
from typing import Any

import pandas as pd
import streamlit as st

PROJECT_ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(PROJECT_ROOT))
from pipelines.adapters.base import get_db_conn

DB_NAME = os.getenv("DB_NAME", "fba_dw")

st.set_page_config(
    page_title="FBA 供应链数仓运营台",
    page_icon="🚢",
    layout="wide",
)

# 统一中文列名映射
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
    "stage_start_date": "当前阶段开始日期",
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
    "eta_confidence": "ETA置信度",
    "is_stalled_anomaly": "是否滞留异常",
    "anomaly_type": "异常类型",
    "anomaly_reason": "异常说明",
    "created_at": "创建时间",
    "updated_at": "更新时间",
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
    # 人工变更审计日志表
    "table_name": "变更表名",
    "record_key": "货件编号",
    "action_type": "操作类型",
    "operator_name": "操作人",
    "before_json": "变更前",
    "after_json": "变更后",
    "operated_at": "操作时间",
}

VALUE_LABELS: dict[str, dict[str, str]] = {
    "current_stage": {
        "PENDING_SHIP": "待出货",
        "WAIT_DEP": "待开船",
        "SHIPPED": "已出货",
        "SAILING": "海运在途",
        "ARRIVED_WAIT_DEL": "已到港待派送",
        "DELIVERED": "已送达",
        "SHELVED": "已上架",
        "DELIVERED_WAIT_SHELF": "已送达待上架",
    },
    "eta_confidence": {
        "high": "高",
        "medium": "中",
        "low": "低",
    },
    "severity": {
        "ERROR": "阻断",
        "WARN": "预警",
        "INFO": "提示",
    },
    "status": {
        "success": "成功",
        "partial": "部分成功",
        "failed": "失败",
        "running": "运行中",
        "skipped": "已跳过",
    },
    "action_type": {
        "INSERT": "新增",
        "UPDATE": "修改",
        "DELETE": "删除",
    },
    "step_name": {
        "ods_mingzhi_sync": "ODS-铭志轨迹同步",
        "ods_sync_mingzhi": "ODS-铭志轨迹同步",
        "ods_sync_lezhong": "ODS-乐众轨迹同步",
        "ods_import_batch_excel": "ODS-批次Excel导入",
        "ods_import_manual_excel": "ODS-台账Excel导入",
        "legacy_dws_sync": "历史库-DWS数据迁移",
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
    },
}


def _json_default(obj: Any) -> Any:
    if isinstance(obj, (datetime, date)):
        return obj.isoformat()
    if isinstance(obj, Decimal):
        return float(obj)
    return str(obj)


def _to_date(val: Any) -> date | None:
    if val is None or (isinstance(val, float) and pd.isna(val)) or pd.isna(val):
        return None
    if isinstance(val, datetime):
        return val.date()
    if isinstance(val, date):
        return val
    try:
        return pd.to_datetime(val).date()
    except Exception:
        return None


def _to_float(val: Any) -> float:
    if val is None or pd.isna(val):
        return 0.0
    return float(val)


def query_df(sql: str, params: tuple[Any, ...] = ()) -> pd.DataFrame:
    conn = get_db_conn()
    try:
        with conn.cursor() as cur:
            cur.execute(sql, params)
            rows = cur.fetchall()
        return pd.DataFrame(rows)
    finally:
        conn.close()


def to_cn_columns(df: pd.DataFrame) -> pd.DataFrame:
    out = df.copy()
    for col, mapping in VALUE_LABELS.items():
        if col in out.columns:
            out[col] = out[col].replace(mapping)
    return out.rename(columns={c: COLUMN_LABELS[c] for c in out.columns if c in COLUMN_LABELS})


def upsert_manual_ext(
    order_num: str,
    fields: dict[str, Any],
    operator_name: str = "streamlit_ops",
) -> tuple[str, list[str]]:
    """写入 dwd_shipment_manual_ext（严格对齐真实列），并同事务记录 sys_audit_log"""
    order_key = order_num.strip()
    operator = operator_name.strip() or "streamlit_ops"
    conn = get_db_conn()
    try:
        with conn.cursor() as cur:
            cur.execute(f"SHOW COLUMNS FROM `{DB_NAME}`.`dwd_shipment_manual_ext`")
            table_cols = {r["Field"] for r in cur.fetchall()}

            # 1. 查询变更前快照
            cur.execute(
                f"SELECT * FROM `{DB_NAME}`.`dwd_shipment_manual_ext` WHERE order_num = %s",
                (order_key,),
            )
            before_row = cur.fetchone()
            action_type = "UPDATE" if before_row else "INSERT"

            # 2. 组装合法字段并校验，严禁静默丢弃未知键
            unknown_keys = [k for k in fields if k not in table_cols]
            if unknown_keys:
                raise ValueError(f"写入字段不在 dwd_shipment_manual_ext 表结构中: {unknown_keys}")

            payload: dict[str, Any] = {"order_num": order_key}
            payload.update(fields)
            if "updated_by" in table_cols:
                payload["updated_by"] = operator
            if "updated_at" in table_cols:
                payload["updated_at"] = datetime.now()

            cols = list(payload.keys())
            col_sql = ", ".join(f"`{c}`" for c in cols)
            val_sql = ", ".join(["%s"] * len(cols))
            upd_sql = ", ".join(f"`{c}` = new_val.`{c}`" for c in cols if c != "order_num")

            cur.execute(
                f"""
                INSERT INTO `{DB_NAME}`.`dwd_shipment_manual_ext` ({col_sql})
                VALUES ({val_sql}) AS new_val
                ON DUPLICATE KEY UPDATE {upd_sql}
                """,
                tuple(payload[c] for c in cols),
            )

            # 3. 查询变更后快照并写入 sys_audit_log
            cur.execute(
                f"SELECT * FROM `{DB_NAME}`.`dwd_shipment_manual_ext` WHERE order_num = %s",
                (order_key,),
            )
            after_row = cur.fetchone()

            cur.execute(
                f"""
                INSERT INTO `{DB_NAME}`.`sys_audit_log` (
                    table_name, record_key, action_type, operator_name,
                    before_json, after_json, operated_at
                ) VALUES (%s, %s, %s, %s, %s, %s, %s)
                """,
                (
                    "dwd_shipment_manual_ext",
                    order_key,
                    action_type,
                    operator,
                    json.dumps(before_row, ensure_ascii=False, default=_json_default) if before_row else None,
                    json.dumps(after_row, ensure_ascii=False, default=_json_default) if after_row else None,
                    datetime.now(),
                ),
            )

        conn.commit()
        return action_type, [c for c in cols if c not in ("order_num", "updated_by", "updated_at")]
    except Exception:
        conn.rollback()
        raise
    finally:
        conn.close()


def render_tab_anomaly() -> None:
    st.subheader("在途货件滞留预警")
    df = query_df(
        f"""
        SELECT *
        FROM `{DB_NAME}`.`ads_shipment_anomaly_monitor`
        WHERE snapshot_date = (SELECT MAX(snapshot_date) FROM `{DB_NAME}`.`ads_shipment_anomaly_monitor`)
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
    st.subheader("人工台账补录（人工优先，防 API 覆盖，全量审计）")

    dq_df = query_df(
        f"""
        SELECT rule_code, sample_keys
        FROM `{DB_NAME}`.`meta_dq_check_log`
        WHERE biz_date = (SELECT MAX(biz_date) FROM `{DB_NAME}`.`meta_dq_check_log`)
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
        f"SELECT * FROM `{DB_NAME}`.`dws_shipment_current` WHERE order_num = %s",
        (order_num,),
    )
    if cur_df.empty:
        st.warning(f"未在货件宽表中找到单号：{order_num}")
        return
    dws_rec = cur_df.iloc[0].to_dict()

    man_df = query_df(
        f"SELECT * FROM `{DB_NAME}`.`dwd_shipment_manual_ext` WHERE order_num = %s",
        (order_num,),
    )
    man_rec = man_df.iloc[0].to_dict() if not man_df.empty else {}

    st.info(
        f"**当前生效宽表（DWS）** | 物流商：{dws_rec.get('carrier_name', '-')} | "
        f"状态：{dws_rec.get('latest_status', '-')} | "
        f"出货：{dws_rec.get('aw_date') or '-'} | 开船：{dws_rec.get('dep_date') or '-'} | "
        f"到港：{dws_rec.get('arr_date') or '-'} | 送达：{dws_rec.get('del_date') or '-'} | "
        f"计费重：{dws_rec.get('weight_kg') or '-'} kg | 现总费：{dws_rec.get('total_cost') or '-'}"
    )
    st.caption("下方表单回显人工修正表（dwd_shipment_manual_ext）真实值；日期或状态留空时自动跟随 API 轨迹，填值则人工优先锁定。")

    with st.form("manual_backfill_form"):
        f1, f2, f3, f4 = st.columns(4)
        aw_val = f1.date_input("人工出货日期", value=_to_date(man_rec.get("manual_aw_date")))
        dep_val = f2.date_input("人工开船日期", value=_to_date(man_rec.get("manual_dep_date")))
        arr_val = f3.date_input("人工到港日期", value=_to_date(man_rec.get("manual_arr_date")))
        del_val = f4.date_input("人工送达日期", value=_to_date(man_rec.get("manual_del_date")))

        c1, c2, c3, c4 = st.columns(4)
        unit_price = c1.number_input(
            "公斤单价 (元/kg)",
            min_value=0.0,
            value=_to_float(man_rec.get("unit_price")),
            step=0.1,
        )
        legacy_total_cost = c2.number_input(
            "兜底总费用 (元)",
            min_value=0.0,
            value=_to_float(man_rec.get("legacy_total_cost")),
            step=10.0,
        )
        status_options = ["", "在途", "上架", "索赔成功"]
        cur_man_st = man_rec.get("manual_status") if man_rec.get("manual_status") in status_options else ""
        manual_status = c3.selectbox("人工锁定状态 (留空跟API)", status_options, index=status_options.index(cur_man_st))
        operator_name = c4.text_input("操作人", value="streamlit_ops")

        with st.expander("费用拆项与备注（选填：若填写拆项，DWS 将优先按拆项汇总总费）"):
            e1, e2, e3, e4 = st.columns(4)
            only_freight = e1.number_input("仅运费 (元)", min_value=0.0, value=_to_float(man_rec.get("only_freight")), step=10.0)
            misc_fee = e2.number_input("杂费 (元)", min_value=0.0, value=_to_float(man_rec.get("misc_fee")), step=10.0)
            customs_fee = e3.number_input("报关费 (元)", min_value=0.0, value=_to_float(man_rec.get("customs_fee")), step=10.0)
            warehouse_fee = e4.number_input("送仓费 (元)", min_value=0.0, value=_to_float(man_rec.get("warehouse_fee")), step=10.0)
            remark = st.text_input("备注", value=str(man_rec.get("remark") or ""))

        submitted = st.form_submit_button("保存到人工台账并记录审计日志", type="primary")
        if submitted:
            fields: dict[str, Any] = {
                "manual_aw_date": aw_val,
                "manual_dep_date": dep_val,
                "manual_arr_date": arr_val,
                "manual_del_date": del_val,
                "manual_status": manual_status or None,
                "unit_price": unit_price if unit_price > 0 else None,
                "legacy_total_cost": legacy_total_cost if legacy_total_cost > 0 else None,
                "only_freight": only_freight if only_freight > 0 else None,
                "misc_fee": misc_fee if misc_fee > 0 else None,
                "customs_fee": customs_fee if customs_fee > 0 else None,
                "warehouse_fee": warehouse_fee if warehouse_fee > 0 else None,
                "remark": remark.strip() or None,
            }
            # 若原先在 manual_ext 无记录，顺带补齐基础维度列
            if not man_rec:
                for dim_col in ("warehouse_code", "country_name", "channel_name", "carrier_code", "carrier_name", "weight_kg"):
                    if dws_rec.get(dim_col) is not None and not pd.isna(dws_rec.get(dim_col)):
                        fields[dim_col] = dws_rec[dim_col]

            action_type, saved_cols = upsert_manual_ext(
                order_num=order_num,
                fields=fields,
                operator_name=operator_name,
            )
            st.success(
                f"已{VALUE_LABELS['action_type'].get(action_type, action_type)} {order_num} 的人工台账"
                f"（写入 {len(saved_cols)} 列）并记录至审计日志！切到「数仓健康与调度」页点击一键重算即可生效。"
            )


def render_tab_dq_ops() -> None:
    st.subheader("数仓质量门禁、调度审计与人工变更记录")

    if DB_NAME != "fba_dw":
        st.info(f"当前连接演示库 `{DB_NAME}`，已禁用全链路重算按钮以防污染演示数据。")
    else:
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
        FROM `{DB_NAME}`.`meta_dq_check_log`
        WHERE biz_date = (SELECT MAX(biz_date) FROM `{DB_NAME}`.`meta_dq_check_log`)
        ORDER BY rule_code
        """
    )
    st.dataframe(to_cn_columns(dq_df), use_container_width=True, hide_index=True)

    st.markdown("**最近 15 条 ELT 作业审计日志**")
    job_df = query_df(
        f"""
        SELECT sync_batch, step_name, status, rows_affected, duration_sec, finished_at, error_msg
        FROM `{DB_NAME}`.`meta_etl_job_log`
        ORDER BY id DESC
        LIMIT 15
        """
    )
    st.dataframe(to_cn_columns(job_df), use_container_width=True, hide_index=True)

    st.markdown("**最近 15 条人工台账变更审计日志**")
    audit_df = query_df(
        f"""
        SELECT operated_at, record_key, action_type, operator_name, table_name, before_json, after_json
        FROM `{DB_NAME}`.`sys_audit_log`
        ORDER BY id DESC
        LIMIT 15
        """
    )
    if audit_df.empty:
        st.caption("暂无人工台账变更记录。")
    else:
        st.dataframe(to_cn_columns(audit_df), use_container_width=True, hide_index=True)


def main() -> None:
    st.title("FBA 供应链数仓运营与质量监控台")
    if DB_NAME != "fba_dw":
        st.caption(f"当前数据源：`{DB_NAME}`（脱敏演示模式）")
    tab1, tab2, tab3 = st.tabs(["在途滞留预警", "人工台账补录", "数仓健康与调度"])
    with tab1:
        render_tab_anomaly()
    with tab2:
        render_tab_manual()
    with tab3:
        render_tab_dq_ops()


if __name__ == "__main__":
    main()