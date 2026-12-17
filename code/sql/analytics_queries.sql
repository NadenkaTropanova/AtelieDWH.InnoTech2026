/*
   05. Многомерные аналитические запросы (ROLLUP, CUBE, GROUPING SETS,
       PIVOT/UNPIVOT) и оконные функции к хранилищу AtelierDWH.
*/
USE AtelierDWH;
GO

/* ЧАСТЬ 1. МНОГОМЕРНЫЕ ИТОГИ */

-- 1.1. ROLLUP: выручка по услугам и годам с промежуточными и общим итогом
SELECT
    s.service_name                      AS [Услуга],
    d.year_num                          AS [Год],
    SUM(f.revenue)                      AS [Выручка],
    GROUPING(s.service_name)            AS grouping_service,
    GROUPING(d.year_num)                AS grouping_year
FROM dw.fact_Orders f
JOIN dw.dim_Service s ON s.service_code = f.service_code
JOIN dw.dim_Date    d ON d.full_date    = f.week_start_date
GROUP BY ROLLUP (s.service_name, d.year_num)
ORDER BY s.service_name, d.year_num;
GO

-- 1.2. CUBE: выручка по типу услуги и году (все комбинации итогов)
SELECT
    s.service_type_name                 AS [Тип услуги],
    d.year_num                          AS [Год],
    SUM(f.orders_accepted)              AS [Заказов],
    SUM(f.revenue)                      AS [Выручка],
    GROUPING(s.service_type_name)       AS grouping_type,
    GROUPING(d.year_num)                AS grouping_year
FROM dw.fact_Orders f
JOIN dw.dim_Service s ON s.service_code = f.service_code
JOIN dw.dim_Date    d ON d.full_date    = f.week_start_date
GROUP BY CUBE (s.service_type_name, d.year_num)
ORDER BY grouping_type, grouping_year, s.service_type_name, d.year_num;
GO

-- 1.3. GROUPING SETS: два независимых разреза в одном запросе
SELECT
    s.service_name                      AS [Услуга],
    d.year_num                          AS [Год],
    SUM(f.revenue)                      AS [Выручка]
FROM dw.fact_Orders f
JOIN dw.dim_Service s ON s.service_code = f.service_code
JOIN dw.dim_Date    d ON d.full_date    = f.week_start_date
GROUP BY GROUPING SETS (s.service_name, d.year_num)
ORDER BY s.service_name, d.year_num;
GO

-- 1.4. GROUPING: понятные подписи для итогов
SELECT
    s.service_name                      AS [Услуга],
    CASE WHEN GROUPING(d.year_num) = 1 AND GROUPING(s.service_name) = 0 THEN N'Итого по услуге'
         WHEN GROUPING(s.service_name) = 1 AND GROUPING(d.year_num) = 0 THEN N'Итого за год'
         WHEN GROUPING(s.service_name) = 1 AND GROUPING(d.year_num) = 1 THEN N'Общий итог'
         ELSE CAST(d.year_num AS NVARCHAR(10)) END AS [Год / итог],
    SUM(f.revenue)                      AS [Выручка],
    GROUPING(s.service_name)            AS grouping_service,
    GROUPING(d.year_num)                AS grouping_year
FROM dw.fact_Orders f
JOIN dw.dim_Service s ON s.service_code = f.service_code
JOIN dw.dim_Date    d ON d.full_date    = f.week_start_date
GROUP BY ROLLUP (s.service_name, d.year_num)
ORDER BY grouping_service, s.service_name, grouping_year, d.year_num;
GO

-- 1.5. Кросс-таблица SELECT ... CASE: выручка услуг по годам
SELECT
    s.service_name AS [Услуга],
    SUM(CASE WHEN d.year_num = 2025 THEN f.revenue ELSE 0 END) AS [2025],
    SUM(CASE WHEN d.year_num = 2026 THEN f.revenue ELSE 0 END) AS [2026],
    SUM(f.revenue) AS [Итого]
FROM dw.fact_Orders f
JOIN dw.dim_Service s ON s.service_code = f.service_code
JOIN dw.dim_Date    d ON d.full_date    = f.week_start_date
GROUP BY s.service_name
ORDER BY [Итого] DESC;
GO

-- 1.6. PIVOT: выручка по типам услуг и годам
WITH src AS (
    SELECT s.service_type_name, d.year_num, f.revenue
    FROM dw.fact_Orders f
    JOIN dw.dim_Service s ON s.service_code = f.service_code
    JOIN dw.dim_Date    d ON d.full_date    = f.week_start_date
)
SELECT [Тип услуги], [2025], [2026]
FROM (SELECT service_type_name AS [Тип услуги], year_num, revenue FROM src) q
PIVOT (SUM(revenue) FOR year_num IN ([2025], [2026])) AS pvt
ORDER BY [Тип услуги];
GO

-- 1.7. UNPIVOT: обратное преобразование широкой таблицы в длинную
WITH wide AS (
    SELECT [Тип услуги], [2025], [2026]
    FROM (
        SELECT s.service_type_name AS [Тип услуги], d.year_num, f.revenue
        FROM dw.fact_Orders f
        JOIN dw.dim_Service s ON s.service_code = f.service_code
        JOIN dw.dim_Date    d ON d.full_date    = f.week_start_date
    ) q
    PIVOT (SUM(revenue) FOR year_num IN ([2025], [2026])) AS pvt
)
SELECT [Тип услуги], [Год], [Выручка]
FROM wide
UNPIVOT ([Выручка] FOR [Год] IN ([2025], [2026])) AS unpvt
ORDER BY [Тип услуги], [Год];
GO

-- 1.8. Иерархия проблем: ROLLUP по категориям
SELECT
    p.problem_category                  AS [Категория],
    SUM(f.problems_count)               AS [Проблем],
    SUM(f.resolved_count)               AS [Решено],
    SUM(f.open_count)                   AS [Открыто]
FROM dw.fact_Problems f
JOIN dw.dim_ProblemReason p ON p.problem_code = f.problem_code
GROUP BY ROLLUP (p.problem_category)
ORDER BY GROUPING(p.problem_category), [Проблем] DESC;
GO

/* ЧАСТЬ 2. ОКОНЧЕННЫЕ ФУНКЦИИ */

-- 2.1. Кумулятивная выручка по неделям с начала года
SELECT
    d.year_num                          AS [Год],
    d.week_num                          AS [Неделя],
    f.week_start_date                   AS [Начало недели],
    SUM(f.revenue)                      AS [Выручка за неделю],
    SUM(SUM(f.revenue)) OVER (
        PARTITION BY d.year_num
        ORDER BY f.week_start_date
        ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW
    )                                   AS [Кумулятивная выручка]
FROM dw.fact_Orders f
JOIN dw.dim_Date d ON d.full_date = f.week_start_date
GROUP BY d.year_num, d.week_num, f.week_start_date
ORDER BY d.year_num, f.week_start_date;
GO

-- 2.2. Вклад услуги в общую выручку: SUM() OVER() без самосоединения
SELECT
    s.service_name                      AS [Услуга],
    SUM(f.revenue)                      AS [Выручка],
    CAST(SUM(f.revenue) * 100.0 / NULLIF(SUM(SUM(f.revenue)) OVER (), 0) AS DECIMAL(5,2)) AS [Доля, %]
FROM dw.fact_Orders f
JOIN dw.dim_Service s ON s.service_code = f.service_code
GROUP BY s.service_name
ORDER BY [Выручка] DESC;
GO

-- 2.3. Ранжирование исполнителей по числу завершённых заданий (ROW_NUMBER / RANK / DENSE_RANK)
SELECT
    e.employee_name                     AS [Исполнитель],
    SUM(f.tasks_completed)              AS [Завершено заданий],
    ROW_NUMBER() OVER (ORDER BY SUM(f.tasks_completed) DESC, e.employee_code) AS [Row_Number],
    RANK()       OVER (ORDER BY SUM(f.tasks_completed) DESC)                  AS [Rank],
    DENSE_RANK() OVER (ORDER BY SUM(f.tasks_completed) DESC)                  AS [Dense_Rank]
FROM dw.fact_Tasks f
JOIN dw.dim_Employee e ON e.employee_code = f.employee_code
WHERE e.employee_type = N'Исполнитель'
GROUP BY e.employee_code, e.employee_name
ORDER BY [Завершено заданий] DESC, e.employee_code
OFFSET 0 ROWS FETCH NEXT 20 ROWS ONLY;
GO

-- 2.4. NTILE: разбиение услуг на группы по выручке
SELECT
    s.service_name                      AS [Услуга],
    SUM(f.revenue)                      AS [Выручка],
    NTILE(3) OVER (ORDER BY SUM(f.revenue) DESC) AS [Группа]
FROM dw.fact_Orders f
JOIN dw.dim_Service s ON s.service_code = f.service_code
GROUP BY s.service_name
ORDER BY [Выручка] DESC;
GO

-- 2.5. LAG / LEAD: динамика недельной выручки в 2026 году
WITH weekly AS (
    SELECT f.week_start_date, SUM(f.revenue) AS revenue
    FROM dw.fact_Orders f
    JOIN dw.dim_Date d ON d.full_date = f.week_start_date
    WHERE d.year_num = 2026
    GROUP BY f.week_start_date
)
SELECT
    week_start_date                     AS [Начало недели],
    revenue                             AS [Выручка],
    LAG(revenue, 1, 0) OVER (ORDER BY week_start_date)   AS [Выручка прошлой недели],
    revenue - LAG(revenue, 1, 0) OVER (ORDER BY week_start_date) AS [Динамика],
    LEAD(revenue, 1, 0) OVER (ORDER BY week_start_date)  AS [Выручка следующей недели]
FROM weekly
ORDER BY week_start_date;
GO

-- 2.6. Центрированное скользящее среднее за 3 недели (без разрыва на границе года)
WITH weekly AS (
    SELECT f.week_start_date, SUM(f.revenue) AS revenue
    FROM dw.fact_Orders f
    GROUP BY f.week_start_date
)
SELECT
    week_start_date                     AS [Начало недели],
    revenue                             AS [Выручка],
    CAST(AVG(revenue) OVER (
        ORDER BY week_start_date
        ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING
    ) AS DECIMAL(14,2))                 AS [Скользящее среднее (3 недели)]
FROM weekly
ORDER BY week_start_date;
GO

-- 2.7. Сравнение OVER() и коррелированного подзапроса
SELECT
    s.service_name                      AS [Услуга],
    SUM(f.revenue)                      AS [Выручка],
    CAST(SUM(f.revenue) * 100.0 / NULLIF(SUM(SUM(f.revenue)) OVER (), 0) AS DECIMAL(5,2)) AS [Доля через OVER, %],
    CAST(SUM(f.revenue) * 100.0 / NULLIF((SELECT SUM(revenue) FROM dw.fact_Orders), 0) AS DECIMAL(5,2)) AS [Доля через подзапрос, %]
FROM dw.fact_Orders f
JOIN dw.dim_Service s ON s.service_code = f.service_code
GROUP BY s.service_name
ORDER BY [Выручка] DESC;
GO

-- 2.8. Качество услуг: рейтинг и доля позитивных отзывов по услугам
SELECT
    service_name                        AS [Услуга],
    reviews_count                       AS [Отзывов],
    avg_rating                          AS [Средний рейтинг],
    positive_share_pct                  AS [Позитив, %],
    task_completion_rate_pct            AS [Выполнение заданий, %]
FROM rpt.v_ServiceQuality
ORDER BY avg_rating DESC;
GO
