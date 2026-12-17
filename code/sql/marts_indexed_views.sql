/*
   04. Материализованные (индексированные) представления и аналитические
   представления слоя rpt для дашборда.
   Запуск обязательно с ключом sqlcmd -I (QUOTED_IDENTIFIER ON).
 */
USE AtelierDWH;
GO
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
SET ANSI_PADDING ON;
SET ANSI_WARNINGS ON;
SET ARITHABORT ON;
SET CONCAT_NULL_YIELDS_NULL ON;
SET NUMERIC_ROUNDABORT OFF;
GO

/* Индексированные представления */
DROP VIEW IF EXISTS dw.vw_ProblemsByWeekCategory;
DROP VIEW IF EXISTS dw.vw_ReviewsByServiceWeek;
DROP VIEW IF EXISTS dw.vw_TasksByExecutor;
DROP VIEW IF EXISTS dw.vw_TasksByExecutorWeek;
DROP VIEW IF EXISTS dw.vw_OrdersByStatus;
DROP VIEW IF EXISTS dw.vw_OrdersByServiceWeek;
GO

CREATE VIEW dw.vw_TasksByExecutor WITH SCHEMABINDING AS
SELECT f.employee_code,
       SUM(f.tasks_received)    AS tasks_received,
       SUM(f.tasks_completed)   AS tasks_completed,
       SUM(f.tasks_in_progress) AS tasks_in_progress,
       SUM(f.tasks_assigned)    AS tasks_assigned,
       SUM(f.tasks_failed)      AS tasks_failed,
       SUM(f.planned_days_sum)  AS planned_days_sum,
       COUNT_BIG(*)             AS fact_rows
FROM dw.fact_Tasks f
GROUP BY f.employee_code;
GO
CREATE UNIQUE CLUSTERED INDEX IX_vw_TasksByExecutor ON dw.vw_TasksByExecutor (employee_code);
GO

CREATE VIEW dw.vw_OrdersByStatus WITH SCHEMABINDING AS
SELECT f.status_code,
       SUM(f.orders_accepted)  AS orders_count,
       SUM(f.orders_completed) AS completed_orders,
       SUM(f.revenue)          AS revenue,
       COUNT_BIG(*)            AS fact_rows
FROM dw.fact_Orders f
GROUP BY f.status_code;
GO
CREATE UNIQUE CLUSTERED INDEX IX_vw_OrdersByStatus ON dw.vw_OrdersByStatus (status_code);
GO

CREATE VIEW dw.vw_OrdersByServiceWeek WITH SCHEMABINDING AS
SELECT f.week_start_date,
       f.service_code,
       SUM(f.orders_accepted)  AS orders_count,
       SUM(f.orders_completed) AS completed_orders,
       SUM(f.revenue)          AS revenue,
       COUNT_BIG(*)            AS fact_rows
FROM dw.fact_Orders f
GROUP BY f.week_start_date, f.service_code;
GO
CREATE UNIQUE CLUSTERED INDEX IX_vw_OrdersByServiceWeek ON dw.vw_OrdersByServiceWeek (week_start_date, service_code);
GO

CREATE VIEW dw.vw_TasksByExecutorWeek WITH SCHEMABINDING AS
SELECT f.week_start_date,
       f.employee_code,
       SUM(f.tasks_received)    AS tasks_received,
       SUM(f.tasks_completed)   AS tasks_completed,
       SUM(f.tasks_in_progress) AS tasks_in_progress,
       SUM(f.tasks_assigned)    AS tasks_assigned,
       SUM(f.tasks_failed)      AS tasks_failed,
       SUM(f.planned_days_sum)  AS planned_days_sum,
       COUNT_BIG(*)             AS fact_rows
FROM dw.fact_Tasks f
GROUP BY f.week_start_date, f.employee_code;
GO
CREATE UNIQUE CLUSTERED INDEX IX_vw_TasksByExecutorWeek ON dw.vw_TasksByExecutorWeek (week_start_date, employee_code);
GO

CREATE VIEW dw.vw_ReviewsByServiceWeek WITH SCHEMABINDING AS
SELECT f.week_start_date,
       f.service_code,
       SUM(f.reviews_count)  AS reviews_count,
       SUM(f.evaluation_sum) AS evaluation_sum,
       SUM(f.positive_count) AS positive_count,
       SUM(f.negative_count) AS negative_count,
       COUNT_BIG(*)          AS fact_rows
FROM dw.fact_Reviews f
GROUP BY f.week_start_date, f.service_code;
GO
CREATE UNIQUE CLUSTERED INDEX IX_vw_ReviewsByServiceWeek ON dw.vw_ReviewsByServiceWeek (week_start_date, service_code);
GO

CREATE VIEW dw.vw_ProblemsByWeekCategory WITH SCHEMABINDING AS
SELECT f.week_start_date,
       f.problem_code,
       SUM(f.problems_count) AS problems_count,
       SUM(f.open_count)     AS open_count,
       SUM(f.resolved_count) AS resolved_count,
       COUNT_BIG(*)          AS fact_rows
FROM dw.fact_Problems f
GROUP BY f.week_start_date, f.problem_code;
GO
CREATE UNIQUE CLUSTERED INDEX IX_vw_ProblemsByWeekCategory ON dw.vw_ProblemsByWeekCategory (week_start_date, problem_code);
GO

/* Аналитические представления rpt */
DROP VIEW IF EXISTS rpt.v_ETL_LastBatches;
DROP VIEW IF EXISTS rpt.v_DQ_Summary;
DROP VIEW IF EXISTS rpt.v_ProblemSummary;
DROP VIEW IF EXISTS rpt.v_ServiceQuality;
DROP VIEW IF EXISTS rpt.v_ExecutorPerformance;
DROP VIEW IF EXISTS rpt.v_ManagerPerformance;
DROP VIEW IF EXISTS rpt.v_ServiceRevenue;
DROP VIEW IF EXISTS rpt.v_MonthlyRevenue;
DROP VIEW IF EXISTS rpt.v_WeeklyRevenue;
GO

CREATE VIEW rpt.v_WeeklyRevenue AS
SELECT f.week_start_date,
       d.year_num,
       d.week_num,
       SUM(f.orders_accepted)  AS orders_count,
       SUM(f.orders_completed) AS completed_orders,
       SUM(f.revenue)          AS revenue,
       CAST(SUM(f.revenue) / NULLIF(SUM(f.orders_accepted), 0) AS DECIMAL(14,2)) AS avg_check
FROM dw.fact_Orders f
JOIN dw.dim_Date d ON d.full_date = f.week_start_date
GROUP BY f.week_start_date, d.year_num, d.week_num;
GO

CREATE VIEW rpt.v_MonthlyRevenue AS
SELECT DATEFROMPARTS(d.year_num, d.month_num, 1) AS month_start,
       SUM(f.orders_accepted)  AS orders_count,
       SUM(f.orders_completed) AS completed_orders,
       SUM(f.revenue)          AS revenue,
       CAST(SUM(f.revenue) / NULLIF(SUM(f.orders_accepted), 0) AS DECIMAL(14,2)) AS avg_check
FROM dw.fact_Orders f
JOIN dw.dim_Date d ON d.full_date = f.week_start_date
GROUP BY d.year_num, d.month_num;
GO

CREATE VIEW rpt.v_ServiceRevenue AS
WITH s AS (
    SELECT f.service_code,
           SUM(f.orders_accepted)  AS orders_count,
           SUM(f.orders_completed) AS completed_orders,
           SUM(f.revenue)          AS revenue
    FROM dw.fact_Orders f
    GROUP BY f.service_code
)
SELECT s.service_code, d.service_name, d.service_type_name, d.price,
       s.orders_count, s.completed_orders, s.revenue,
       CAST(s.revenue / NULLIF(s.orders_count, 0) AS DECIMAL(14,2)) AS avg_check,
       CAST(100.0 * s.revenue / NULLIF(SUM(s.revenue) OVER (), 0) AS DECIMAL(6,2)) AS revenue_share_pct
FROM s
JOIN dw.dim_Service d ON d.service_code = s.service_code;
GO

CREATE VIEW rpt.v_ManagerPerformance AS
WITH o AS (
    SELECT f.employee_code,
           SUM(f.orders_accepted)  AS orders_count,
           SUM(f.orders_completed) AS completed_orders,
           SUM(f.revenue)          AS revenue
    FROM dw.fact_Orders f
    GROUP BY f.employee_code
), r AS (
    SELECT f.employee_code,
           SUM(f.reviews_count)  AS reviews_count,
           SUM(f.evaluation_sum) AS evaluation_sum
    FROM dw.fact_Reviews f
    GROUP BY f.employee_code
)
SELECT e.employee_code, e.employee_name, o.orders_count, o.completed_orders, o.revenue,
       CAST(o.revenue / NULLIF(o.orders_count, 0) AS DECIMAL(14,2)) AS avg_check,
       CAST(100.0 * o.completed_orders / NULLIF(o.orders_count, 0) AS DECIMAL(6,2)) AS completion_rate_pct,
       ISNULL(r.reviews_count, 0) AS reviews_count,
       CAST(ISNULL(r.evaluation_sum, 0) * 1.0 / NULLIF(r.reviews_count, 0) AS DECIMAL(4,2)) AS avg_rating
FROM o
JOIN dw.dim_Employee e ON e.employee_code = o.employee_code
LEFT JOIN r ON r.employee_code = o.employee_code;
GO

CREATE VIEW rpt.v_ExecutorPerformance AS
WITH t AS (
    SELECT f.employee_code,
           SUM(f.tasks_received)    AS tasks_received,
           SUM(f.tasks_completed)   AS tasks_completed,
           SUM(f.tasks_in_progress) AS tasks_in_progress,
           SUM(f.tasks_assigned)    AS tasks_assigned,
           SUM(f.tasks_failed)      AS tasks_failed,
           SUM(f.planned_days_sum)  AS planned_days_sum
    FROM dw.fact_Tasks f
    GROUP BY f.employee_code
), p AS (
    SELECT f.employee_code,
           SUM(f.problems_count) AS problems_count,
           SUM(f.open_count)     AS open_problems,
           SUM(f.resolved_count) AS resolved_problems
    FROM dw.fact_Problems f
    GROUP BY f.employee_code
)
SELECT e.employee_code, e.employee_name, e.position_name, e.qualification, e.rating AS hr_rating,
       t.tasks_received, t.tasks_completed, t.tasks_in_progress, t.tasks_assigned, t.tasks_failed,
       CAST(100.0 * t.tasks_completed / NULLIF(t.tasks_received, 0) AS DECIMAL(6,2)) AS completion_rate_pct,
       CAST(1.0 * t.planned_days_sum / NULLIF(t.tasks_received, 0) AS DECIMAL(6,2)) AS avg_planned_days,
       ISNULL(p.problems_count, 0) AS problems_count,
       ISNULL(p.open_problems, 0) AS open_problems,
       ISNULL(p.resolved_problems, 0) AS resolved_problems
FROM t
JOIN dw.dim_Employee e ON e.employee_code = t.employee_code
LEFT JOIN p ON p.employee_code = t.employee_code
WHERE e.employee_type = N'Исполнитель';
GO

CREATE VIEW rpt.v_ServiceQuality AS
WITH r AS (
    SELECT f.service_code,
           SUM(f.reviews_count)  AS reviews_count,
           SUM(f.evaluation_sum) AS evaluation_sum,
           SUM(f.positive_count) AS positive_count,
           SUM(f.negative_count) AS negative_count
    FROM dw.fact_Reviews f
    GROUP BY f.service_code
), t AS (
    SELECT f.service_code,
           SUM(f.tasks_received)  AS tasks_received,
           SUM(f.tasks_completed) AS tasks_completed,
           SUM(f.tasks_failed)    AS tasks_failed
    FROM dw.fact_Tasks f
    GROUP BY f.service_code
), o AS (
    SELECT f.service_code,
           SUM(f.orders_accepted)  AS orders_count,
           SUM(f.orders_completed) AS completed_orders,
           SUM(f.revenue)          AS revenue
    FROM dw.fact_Orders f
    GROUP BY f.service_code
)
SELECT s.service_code, s.service_name, s.service_type_name,
       ISNULL(o.orders_count, 0) AS orders_count, ISNULL(o.completed_orders, 0) AS completed_orders,
       ISNULL(o.revenue, 0) AS revenue,
       ISNULL(r.reviews_count, 0) AS reviews_count,
       CAST(ISNULL(r.evaluation_sum, 0) * 1.0 / NULLIF(r.reviews_count, 0) AS DECIMAL(4,2)) AS avg_rating,
       CAST(100.0 * ISNULL(r.positive_count, 0) / NULLIF(r.reviews_count, 0) AS DECIMAL(6,2)) AS positive_share_pct,
       ISNULL(t.tasks_received, 0) AS tasks_received, ISNULL(t.tasks_completed, 0) AS tasks_completed,
       ISNULL(t.tasks_failed, 0) AS tasks_failed,
       CAST(100.0 * ISNULL(t.tasks_completed, 0) / NULLIF(t.tasks_received, 0) AS DECIMAL(6,2)) AS task_completion_rate_pct
FROM dw.dim_Service s
LEFT JOIN r ON r.service_code = s.service_code
LEFT JOIN t ON t.service_code = s.service_code
LEFT JOIN o ON o.service_code = s.service_code;
GO

CREATE VIEW rpt.v_ProblemSummary AS
SELECT p.problem_code, p.problem_category, p.reason_description,
       SUM(f.problems_count) AS problems_count,
       SUM(f.open_count)     AS open_count,
       SUM(f.resolved_count) AS resolved_count,
       CAST(100.0 * SUM(f.resolved_count) / NULLIF(SUM(f.problems_count), 0) AS DECIMAL(6,2)) AS resolved_share_pct
FROM dw.fact_Problems f
JOIN dw.dim_ProblemReason p ON p.problem_code = f.problem_code
GROUP BY p.problem_code, p.problem_category, p.reason_description;
GO

CREATE VIEW rpt.v_DQ_Summary AS
SELECT check_group, severity, COUNT(*) AS checks_count
FROM dq.CheckResults
GROUP BY check_group, severity;
GO

CREATE VIEW rpt.v_ETL_LastBatches AS
SELECT TOP (20) b.batch_id, b.mode, b.reload_days, b.started_at, b.finished_at, b.status, b.note,
       DATEDIFF(MILLISECOND, b.started_at, b.finished_at) AS duration_ms
FROM etl.Batch b
ORDER BY b.batch_id DESC;
GO

PRINT N'Индексированные представления (6) и аналитические представления rpt (9) созданы.';
GO
