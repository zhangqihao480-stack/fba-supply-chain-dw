-- A3-01: 初始化日期维表 dim_date (2023-01-01 ~ 2030-12-31, 共 2,922 天)
-- 幂等机制: INSERT IGNORE，可重复执行
USE fba_dw;

-- MySQL 8.0 默认递归上限为 1000，8 年需调高当前会话上限
SET SESSION cte_max_recursion_depth = 5000;

INSERT IGNORE INTO dim_date (
    date_id,
    year_num,
    quarter_num,
    month_num,
    month_str,
    week_of_year,
    day_of_week,
    is_weekend,
    is_peak_season
)
WITH RECURSIVE seq_dates AS (
    SELECT DATE('2023-01-01') AS dt
    UNION ALL
    SELECT DATE_ADD(dt, INTERVAL 1 DAY)
    FROM seq_dates
    WHERE dt < DATE('2030-12-31')
)
SELECT
    dt                                                    AS date_id,
    YEAR(dt)                                              AS year_num,
    QUARTER(dt)                                           AS quarter_num,
    MONTH(dt)                                             AS month_num,
    DATE_FORMAT(dt, '%Y-%m')                              AS month_str,
    WEEKOFYEAR(dt)                                        AS week_of_year,
    WEEKDAY(dt) + 1                                       AS day_of_week,
    CASE WHEN WEEKDAY(dt) >= 5 THEN 1 ELSE 0 END          AS is_weekend,
    CASE WHEN MONTH(dt) IN (10, 11, 12) THEN 1 ELSE 0 END AS is_peak_season
FROM seq_dates;
