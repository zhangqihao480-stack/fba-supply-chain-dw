-- A2-06: META 数据治理与审计层（3张表）
USE fba_dw;

-- 1. ETL 作业执行日志
CREATE TABLE IF NOT EXISTS meta_etl_job_log (
    id              BIGINT        AUTO_INCREMENT PRIMARY KEY,
    sync_batch      VARCHAR(32)   NOT NULL,
    biz_date        DATE          NOT NULL,
    step_name       VARCHAR(64)   NOT NULL COMMENT '步骤名，如 extract_mingzhi / load_dws',
    status          VARCHAR(16)   NOT NULL COMMENT 'running / success / failed',
    rows_affected   INT           NULL,
    started_at      DATETIME      NOT NULL,
    finished_at     DATETIME      NULL,
    duration_sec    DECIMAL(10,2) NULL,
    error_msg       TEXT          NULL,
    KEY idx_batch_step (sync_batch, step_name),
    KEY idx_biz_date (biz_date)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci COMMENT='META-ETL任务执行日志';

-- 2. 数据质量（DQ）校验日志
CREATE TABLE IF NOT EXISTS meta_dq_check_log (
    id              BIGINT       AUTO_INCREMENT PRIMARY KEY,
    sync_batch      VARCHAR(32)  NOT NULL,
    biz_date        DATE         NOT NULL,
    rule_code       VARCHAR(32)  NOT NULL,
    rule_name       VARCHAR(128) NOT NULL,
    severity        VARCHAR(16)  NOT NULL COMMENT 'ERROR / WARN / INFO',
    failed_count    INT          NOT NULL DEFAULT 0,
    sample_keys     JSON         NULL COMMENT '抽样异常主键列表',
    checked_at      DATETIME     NOT NULL DEFAULT CURRENT_TIMESTAMP,
    KEY idx_batch_rule (sync_batch, rule_code),
    KEY idx_biz_date (biz_date)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci COMMENT='META-数据质量校验日志';

-- 3. 操作台修改审计日志（未来上登录鉴权直接绑定operator_name）
CREATE TABLE IF NOT EXISTS sys_audit_log (
    id              BIGINT       AUTO_INCREMENT PRIMARY KEY,
    table_name      VARCHAR(64)  NOT NULL,
    record_key      VARCHAR(128) NOT NULL,
    action_type     VARCHAR(16)  NOT NULL COMMENT 'INSERT / UPDATE / DELETE',
    operator_name   VARCHAR(32)  NOT NULL,
    before_json     JSON         NULL,
    after_json      JSON         NULL,
    operated_at     DATETIME     NOT NULL DEFAULT CURRENT_TIMESTAMP,
    KEY idx_table_key (table_name, record_key),
    KEY idx_operated_at (operated_at)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci COMMENT='SYS-人工操作审计日志';
