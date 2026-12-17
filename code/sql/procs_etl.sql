/*
   03. ETL-процессы: извлечение в staging, загрузка измерений и фактов,
       SCD2 для клиентов, watermark, витрины, контроль качества данных.
*/
USE AtelierDWH;
GO

/* Календарь */
CREATE OR ALTER PROCEDURE etl.usp_Load_Dim_Date
    @start_date DATE = '2025-01-01',
    @end_date   DATE = '2026-12-31',
    @rows       INT OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET DATEFIRST 1;
    DECLARE @d DATE = @start_date;
    DECLARE @ins INT = 0;
    WHILE @d <= @end_date
    BEGIN
        IF NOT EXISTS (SELECT 1 FROM dw.dim_Date WHERE full_date = @d)
        BEGIN
            INSERT INTO dw.dim_Date (full_date, day_num, week_num, week_start, month_num,
                                     month_name, quarter_num, year_num, day_of_week, is_weekend)
            VALUES (@d, DAY(@d), DATEPART(ISO_WEEK, @d), DATEADD(DAY, 1 - DATEPART(WEEKDAY, @d), @d),
                    MONTH(@d), DATENAME(MONTH, @d), DATEPART(QUARTER, @d), YEAR(@d),
                    DATENAME(WEEKDAY, @d), CASE WHEN DATEPART(WEEKDAY, @d) IN (6, 7) THEN 1 ELSE 0 END);
            SET @ins += 1;
        END
        SET @d = DATEADD(DAY, 1, @d);
    END
    SET @rows = @ins;
END;
GO

/*
   Извлечение в staging.
   @mode = 'FULL'  - полная выгрузка;
   @mode = 'DELTA' - новые строки (id > watermark) + скользящее окно @reload_days
                     дней от максимальной даты в источнике (для изменений).
*/
CREATE OR ALTER PROCEDURE etl.usp_Extract_Staging
    @mode        VARCHAR(10) = 'FULL',
    @reload_days INT = 14,
    @rows        INT OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    SET DATEFIRST 1;

    DECLARE @last_order   INT = (SELECT last_id FROM etl.Watermark WHERE entity = 'Orders');
    DECLARE @last_task    INT = (SELECT last_id FROM etl.Watermark WHERE entity = 'Tasks');
    DECLARE @last_review  INT = (SELECT last_id FROM etl.Watermark WHERE entity = 'Reviews');
    DECLARE @last_problem INT = (SELECT last_id FROM etl.Watermark WHERE entity = 'Problems');

    DECLARE @since_order   DATE = DATEADD(DAY, -@reload_days, (SELECT MAX(order_date_only) FROM AtelierDB_Isis.dbo.[order]));
    DECLARE @since_task    DATE = DATEADD(DAY, -@reload_days, (SELECT MAX(assign_date)     FROM AtelierDB_Isis.dbo.task));
    DECLARE @since_review  DATE = DATEADD(DAY, -@reload_days, (SELECT MAX(review_date)     FROM AtelierDB_Isis.dbo.review));
    DECLARE @since_problem DATE = DATEADD(DAY, -@reload_days, (SELECT MAX(occurrence_date) FROM AtelierDB_Isis.dbo.problem));

    TRUNCATE TABLE stg.Service;
    TRUNCATE TABLE stg.Employee;
    TRUNCATE TABLE stg.Client;
    TRUNCATE TABLE stg.Status;
    TRUNCATE TABLE stg.Orders;
    TRUNCATE TABLE stg.Tasks;
    TRUNCATE TABLE stg.Reviews;
    TRUNCATE TABLE stg.Problems;

    /* Справочник услуг */
    INSERT INTO stg.Service (service_code, source_service_id, service_name, service_type_name, price, execution_days)
    SELECT N'SRV-' + CAST(s.id_service AS NVARCHAR(10)), s.id_service, s.name, st.name, s.price, s.execution_days
    FROM AtelierDB_Isis.dbo.service s
    LEFT JOIN AtelierDB_Isis.dbo.service_type st ON st.id_service_type = s.service_type_id;

    /* Сотрудники: менеджеры и исполнители */
    INSERT INTO stg.Employee (employee_code, employee_type, employee_name, personnel_number, position_name, qualification, rating)
    SELECT N'MGR-' + CAST(m.id_manager AS NVARCHAR(10)), N'Менеджер', u.full_name, m.personnel_number, N'Менеджер', NULL, NULL
    FROM AtelierDB_Isis.dbo.manager m
    JOIN AtelierDB_Isis.dbo.[user] u ON u.id_user = m.user_id;

    INSERT INTO stg.Employee (employee_code, employee_type, employee_name, personnel_number, position_name, qualification, rating)
    SELECT N'EXE-' + CAST(e.id_executor AS NVARCHAR(10)), N'Исполнитель', u.full_name, e.personnel_number, p.name, e.qualification, e.rating
    FROM AtelierDB_Isis.dbo.executor e
    JOIN AtelierDB_Isis.dbo.[user] u ON u.id_user = e.user_id
    LEFT JOIN AtelierDB_Isis.dbo.position p ON p.id_position = e.position_id;

    /* Клиенты (текущий срез; история версий ведётся в ХД) */
    INSERT INTO stg.Client (client_code, client_name, phone, email, rating)
    SELECT N'CLI-' + CAST(c.id_client AS NVARCHAR(10)), u.full_name, u.phone, u.email, c.rating
    FROM AtelierDB_Isis.dbo.client c
    JOIN AtelierDB_Isis.dbo.[user] u ON u.id_user = c.user_id;

    /* Статусы: справочники заказов и заданий + служебный статус */
    INSERT INTO stg.Status (status_code, status_entity, status_name) VALUES
        (N'ORD-0', N'Заказ',   N'Статус не установлен');
    INSERT INTO stg.Status (status_code, status_entity, status_name)
    SELECT N'ORD-' + CAST(id_status_type AS NVARCHAR(10)), N'Заказ', name FROM AtelierDB_Isis.dbo.status_type;
    INSERT INTO stg.Status (status_code, status_entity, status_name)
    SELECT N'TSK-' + CAST(id_task_status AS NVARCHAR(10)), N'Задание', name FROM AtelierDB_Isis.dbo.task_status;

    /* Последний статус каждого заказа (материализуем один раз) */
    CREATE TABLE #latest_status (
        order_id       INT NOT NULL PRIMARY KEY,
        status_type_id INT NULL,
        status_name    NVARCHAR(50) NULL
    );
    INSERT INTO #latest_status (order_id, status_type_id, status_name)
    SELECT x.order_id, x.status_type_id, st.name
    FROM (
        SELECT os.order_id, os.status_type_id,
               ROW_NUMBER() OVER (PARTITION BY os.order_id ORDER BY os.change_time DESC, os.id_order_status DESC) AS rn
        FROM AtelierDB_Isis.dbo.order_status os
    ) x
    LEFT JOIN AtelierDB_Isis.dbo.status_type st ON st.id_status_type = x.status_type_id
    WHERE x.rn = 1;

    IF @mode = 'FULL'
    BEGIN
        /* Заказы */
        INSERT INTO stg.Orders (order_id, order_date, service_code, client_code, manager_code, status_code, total_cost, is_completed)
        SELECT o.id_order, o.order_date_only,
               N'SRV-' + CAST(o.service_id AS NVARCHAR(10)),
               N'CLI-' + CAST(o.client_id AS NVARCHAR(10)),
               N'MGR-' + CAST(o.manager_id AS NVARCHAR(10)),
               CASE WHEN ls.status_name IS NULL THEN N'ORD-0' ELSE N'ORD-' + CAST(ls.status_type_id AS NVARCHAR(10)) END,
               o.total_cost,
               CASE WHEN ls.status_type_id = 4 THEN 1 ELSE 0 END
        FROM AtelierDB_Isis.dbo.[order] o
        LEFT JOIN #latest_status ls ON ls.order_id = o.id_order;

        /* Задания */
        INSERT INTO stg.Tasks (task_id, task_date, service_code, executor_code, status_code, planned_days)
        SELECT t.id_task, t.assign_date,
               N'SRV-' + CAST(o.service_id AS NVARCHAR(10)),
               N'EXE-' + CAST(t.executor_id AS NVARCHAR(10)),
               N'TSK-' + CAST(t.task_status_id AS NVARCHAR(10)),
               CASE WHEN DATEDIFF(DAY, t.assign_date, t.deadline) > 0 THEN DATEDIFF(DAY, t.assign_date, t.deadline) ELSE 0 END
        FROM AtelierDB_Isis.dbo.task t
        JOIN AtelierDB_Isis.dbo.[order] o ON o.id_order = t.order_id;

        /* Отзывы */
        INSERT INTO stg.Reviews (review_id, review_date, service_code, manager_code, evaluation)
        SELECT r.id_review, r.review_date,
               N'SRV-' + CAST(o.service_id AS NVARCHAR(10)),
               N'MGR-' + CAST(o.manager_id AS NVARCHAR(10)),
               r.evaluation
        FROM AtelierDB_Isis.dbo.review r
        JOIN AtelierDB_Isis.dbo.[order] o ON o.id_order = r.order_id;

        /* Проблемы */
        INSERT INTO stg.Problems (problem_id, problem_date, executor_code, problem_code, is_open, is_resolved)
        SELECT p.id_problem, p.occurrence_date,
               N'EXE-' + CAST(p.executor_id AS NVARCHAR(10)),
               CASE
                   WHEN p.description LIKE N'%материал%' OR p.description LIKE N'%ткан%' OR p.description LIKE N'%пуговиц%' THEN N'PRB-MAT'
                   WHEN p.description LIKE N'%станок%' OR p.description LIKE N'%станк%' OR p.description LIKE N'%оборудован%' OR p.description LIKE N'%машин%' THEN N'PRB-EQP'
                   ELSE N'PRB-OTH'
               END,
               CASE WHEN p.problem_status_id = 1 THEN 1 ELSE 0 END,
               CASE WHEN p.problem_status_id IN (2, 3) THEN 1 ELSE 0 END
        FROM AtelierDB_Isis.dbo.problem p;
    END
    ELSE
    BEGIN
        /* DELTA: выгружаем ВСЕ строки затронутых недель
           Затронутые недели = недели новых строк (id > watermark) и строк
           скользящего окна @reload_days. Это гарантирует, что MERGE пересчитает
           недельные агрегаты целиком, а не по фрагменту. */

        DECLARE @wo TABLE (week_start DATE NOT NULL PRIMARY KEY);
        INSERT INTO @wo (week_start)
        SELECT DISTINCT DATEADD(DAY, 1 - DATEPART(WEEKDAY, order_date_only), order_date_only)
        FROM AtelierDB_Isis.dbo.[order]
        WHERE order_date_only >= @since_order OR id_order > @last_order;

        INSERT INTO stg.Orders (order_id, order_date, service_code, client_code, manager_code, status_code, total_cost, is_completed)
        SELECT o.id_order, o.order_date_only,
               N'SRV-' + CAST(o.service_id AS NVARCHAR(10)),
               N'CLI-' + CAST(o.client_id AS NVARCHAR(10)),
               N'MGR-' + CAST(o.manager_id AS NVARCHAR(10)),
               CASE WHEN ls.status_name IS NULL THEN N'ORD-0' ELSE N'ORD-' + CAST(ls.status_type_id AS NVARCHAR(10)) END,
               o.total_cost,
               CASE WHEN ls.status_type_id = 4 THEN 1 ELSE 0 END
        FROM AtelierDB_Isis.dbo.[order] o
        JOIN @wo w ON w.week_start = DATEADD(DAY, 1 - DATEPART(WEEKDAY, o.order_date_only), o.order_date_only)
        LEFT JOIN #latest_status ls ON ls.order_id = o.id_order;

        DECLARE @wt TABLE (week_start DATE NOT NULL PRIMARY KEY);
        INSERT INTO @wt (week_start)
        SELECT DISTINCT DATEADD(DAY, 1 - DATEPART(WEEKDAY, assign_date), assign_date)
        FROM AtelierDB_Isis.dbo.task
        WHERE assign_date >= @since_task OR id_task > @last_task;

        INSERT INTO stg.Tasks (task_id, task_date, service_code, executor_code, status_code, planned_days)
        SELECT t.id_task, t.assign_date,
               N'SRV-' + CAST(o.service_id AS NVARCHAR(10)),
               N'EXE-' + CAST(t.executor_id AS NVARCHAR(10)),
               N'TSK-' + CAST(t.task_status_id AS NVARCHAR(10)),
               CASE WHEN DATEDIFF(DAY, t.assign_date, t.deadline) > 0 THEN DATEDIFF(DAY, t.assign_date, t.deadline) ELSE 0 END
        FROM AtelierDB_Isis.dbo.task t
        JOIN AtelierDB_Isis.dbo.[order] o ON o.id_order = t.order_id
        JOIN @wt w ON w.week_start = DATEADD(DAY, 1 - DATEPART(WEEKDAY, t.assign_date), t.assign_date);

        DECLARE @wr TABLE (week_start DATE NOT NULL PRIMARY KEY);
        INSERT INTO @wr (week_start)
        SELECT DISTINCT DATEADD(DAY, 1 - DATEPART(WEEKDAY, review_date), review_date)
        FROM AtelierDB_Isis.dbo.review
        WHERE review_date >= @since_review OR id_review > @last_review;

        INSERT INTO stg.Reviews (review_id, review_date, service_code, manager_code, evaluation)
        SELECT r.id_review, r.review_date,
               N'SRV-' + CAST(o.service_id AS NVARCHAR(10)),
               N'MGR-' + CAST(o.manager_id AS NVARCHAR(10)),
               r.evaluation
        FROM AtelierDB_Isis.dbo.review r
        JOIN AtelierDB_Isis.dbo.[order] o ON o.id_order = r.order_id
        JOIN @wr w ON w.week_start = DATEADD(DAY, 1 - DATEPART(WEEKDAY, r.review_date), r.review_date);

        DECLARE @wp TABLE (week_start DATE NOT NULL PRIMARY KEY);
        INSERT INTO @wp (week_start)
        SELECT DISTINCT DATEADD(DAY, 1 - DATEPART(WEEKDAY, occurrence_date), occurrence_date)
        FROM AtelierDB_Isis.dbo.problem
        WHERE occurrence_date >= @since_problem OR id_problem > @last_problem;

        INSERT INTO stg.Problems (problem_id, problem_date, executor_code, problem_code, is_open, is_resolved)
        SELECT p.id_problem, p.occurrence_date,
               N'EXE-' + CAST(p.executor_id AS NVARCHAR(10)),
               CASE
                   WHEN p.description LIKE N'%материал%' OR p.description LIKE N'%ткан%' OR p.description LIKE N'%пуговиц%' THEN N'PRB-MAT'
                   WHEN p.description LIKE N'%станок%' OR p.description LIKE N'%станк%' OR p.description LIKE N'%оборудован%' OR p.description LIKE N'%машин%' THEN N'PRB-EQP'
                   ELSE N'PRB-OTH'
               END,
               CASE WHEN p.problem_status_id = 1 THEN 1 ELSE 0 END,
               CASE WHEN p.problem_status_id IN (2, 3) THEN 1 ELSE 0 END
        FROM AtelierDB_Isis.dbo.problem p
        JOIN @wp w ON w.week_start = DATEADD(DAY, 1 - DATEPART(WEEKDAY, p.occurrence_date), p.occurrence_date);
    END

    DROP TABLE #latest_status;

    SET @rows = (SELECT COUNT(*) FROM stg.Service) + (SELECT COUNT(*) FROM stg.Employee)
              + (SELECT COUNT(*) FROM stg.Client)  + (SELECT COUNT(*) FROM stg.Status)
              + (SELECT COUNT(*) FROM stg.Orders)  + (SELECT COUNT(*) FROM stg.Tasks)
              + (SELECT COUNT(*) FROM stg.Reviews) + (SELECT COUNT(*) FROM stg.Problems);
END;
GO

/*
   Загрузка измерений: MERGE + SCD2 для клиентов.
   @change_date - дата, с которой вступают в силу изменения атрибутов клиента.
  */
CREATE OR ALTER PROCEDURE etl.usp_Load_Dimensions
    @change_date DATE = NULL,
    @rows        INT OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    IF @change_date IS NULL SET @change_date = CAST(GETDATE() AS DATE);

    DECLARE @date_rows INT;
    EXEC etl.usp_Load_Dim_Date @start_date = '2025-01-01', @end_date = '2026-12-31', @rows = @date_rows OUTPUT;

    /* Услуги */
    MERGE dw.dim_Service AS tgt
    USING stg.Service AS src ON tgt.service_code = src.service_code
    WHEN MATCHED AND (tgt.service_name <> src.service_name OR ISNULL(tgt.service_type_name, N'') <> ISNULL(src.service_type_name, N'')
                      OR ISNULL(tgt.price, -1) <> ISNULL(src.price, -1) OR ISNULL(tgt.execution_days, -1) <> ISNULL(src.execution_days, -1)) THEN
        UPDATE SET service_name = src.service_name, service_type_name = src.service_type_name,
                   price = src.price, execution_days = src.execution_days, source_service_id = src.source_service_id
    WHEN NOT MATCHED BY TARGET THEN
        INSERT (service_code, source_service_id, service_name, service_type_name, price, execution_days)
        VALUES (src.service_code, src.source_service_id, src.service_name, src.service_type_name, src.price, src.execution_days);

    /* Сотрудники */
    MERGE dw.dim_Employee AS tgt
    USING stg.Employee AS src ON tgt.employee_code = src.employee_code
    WHEN MATCHED AND (tgt.employee_name <> src.employee_name OR ISNULL(tgt.position_name, N'') <> ISNULL(src.position_name, N'')
                      OR ISNULL(tgt.qualification, N'') <> ISNULL(src.qualification, N'') OR ISNULL(tgt.rating, -1) <> ISNULL(src.rating, -1)
                      OR ISNULL(tgt.personnel_number, -1) <> ISNULL(src.personnel_number, -1)) THEN
        UPDATE SET employee_type = src.employee_type, employee_name = src.employee_name, personnel_number = src.personnel_number,
                   position_name = src.position_name, qualification = src.qualification, rating = src.rating
    WHEN NOT MATCHED BY TARGET THEN
        INSERT (employee_code, employee_type, employee_name, personnel_number, position_name, qualification, rating)
        VALUES (src.employee_code, src.employee_type, src.employee_name, src.personnel_number, src.position_name, src.qualification, src.rating);

    /* Статусы */
    MERGE dw.dim_Status AS tgt
    USING stg.Status AS src ON tgt.status_code = src.status_code
    WHEN MATCHED AND (tgt.status_entity <> src.status_entity OR tgt.status_name <> src.status_name) THEN
        UPDATE SET status_entity = src.status_entity, status_name = src.status_name
    WHEN NOT MATCHED BY TARGET THEN
        INSERT (status_code, status_entity, status_name) VALUES (src.status_code, src.status_entity, src.status_name);

    /* Категории проблем */
    MERGE dw.dim_ProblemReason AS tgt
    USING (VALUES
        (N'PRB-MAT', N'Материалы',    N'Нехватка и брак материалов'),
        (N'PRB-EQP', N'Оборудование', N'Неисправности оборудования'),
        (N'PRB-OTH', N'Прочие',       N'Неклассифицированные и прочие причины')
    ) AS src (problem_code, problem_category, reason_description)
        ON tgt.problem_code = src.problem_code
    WHEN MATCHED AND (tgt.problem_category <> src.problem_category OR tgt.reason_description <> src.reason_description) THEN
        UPDATE SET problem_category = src.problem_category, reason_description = src.reason_description
    WHEN NOT MATCHED BY TARGET THEN
        INSERT (problem_code, parent_problem_code, problem_category, reason_description)
        VALUES (src.problem_code, NULL, src.problem_category, src.reason_description);

    /* SCD2: клиенты */

    /* 1. Совершенно новые клиенты - первая версия */
    INSERT INTO dw.dim_Client (client_version_code, client_code, client_name, phone, email, rating, valid_from, valid_to, is_current)
    SELECT s.client_code + N'-V1', s.client_code, s.client_name, s.phone, s.email, s.rating, '2025-01-01', NULL, 1
    FROM stg.Client s
    WHERE NOT EXISTS (SELECT 1 FROM dw.dim_Client c WHERE c.client_code = s.client_code);

    /* 2. Изменения в пределах той же даты - правим текущую версию без создания новой */
    UPDATE c
       SET c.client_name = s.client_name, c.phone = s.phone, c.email = s.email, c.rating = s.rating
    FROM dw.dim_Client c
    JOIN stg.Client s ON s.client_code = c.client_code
    WHERE c.is_current = 1 AND c.valid_from >= @change_date
      AND (c.client_name <> s.client_name OR ISNULL(c.phone, '') <> ISNULL(s.phone, '')
           OR ISNULL(c.email, N'') <> ISNULL(s.email, N'') OR ISNULL(c.rating, -1) <> ISNULL(s.rating, -1));

    /* 3. Изменения со сменой версии: фиксируем множество изменённых клиентов,
          закрываем старую версию и открываем новую. Множество изменений
          сохраняется в #scd_changes до закрытия версий, иначе повторный JOIN
          по is_current = 1 уже не найдёт строки. */
    CREATE TABLE #scd_changes (
        client_code        NVARCHAR(20)  NOT NULL,
        client_name        NVARCHAR(200) NOT NULL,
        phone              VARCHAR(20)   NULL,
        email              NVARCHAR(200) NULL,
        rating             DECIMAL(5,2)  NULL,
        old_version_code   NVARCHAR(30)  NOT NULL,
        PRIMARY KEY (client_code)
    );

    INSERT INTO #scd_changes (client_code, client_name, phone, email, rating, old_version_code)
    SELECT s.client_code, s.client_name, s.phone, s.email, s.rating, c.client_version_code
    FROM stg.Client s
    JOIN dw.dim_Client c ON c.client_code = s.client_code AND c.is_current = 1
    WHERE c.valid_from < @change_date
      AND (c.client_name <> s.client_name OR ISNULL(c.phone, '') <> ISNULL(s.phone, '')
           OR ISNULL(c.email, N'') <> ISNULL(s.email, N'') OR ISNULL(c.rating, -1) <> ISNULL(s.rating, -1));

    UPDATE c
       SET c.valid_to = @change_date, c.is_current = 0
    FROM dw.dim_Client c
    JOIN #scd_changes chg ON chg.old_version_code = c.client_version_code;

    ;WITH cnt AS (
        SELECT client_code, COUNT(*) AS versions FROM dw.dim_Client GROUP BY client_code
    )
    INSERT INTO dw.dim_Client (client_version_code, client_code, client_name, phone, email, rating, valid_from, valid_to, is_current)
    SELECT chg.client_code + N'-V' + CAST(cnt.versions + 1 AS NVARCHAR(10)), chg.client_code, chg.client_name,
           chg.phone, chg.email, chg.rating, @change_date, NULL, 1
    FROM #scd_changes chg
    JOIN cnt ON cnt.client_code = chg.client_code;

    DROP TABLE #scd_changes;

    SET @rows = @date_rows
              + (SELECT COUNT(*) FROM dw.dim_Service) + (SELECT COUNT(*) FROM dw.dim_Employee)
              + (SELECT COUNT(*) FROM dw.dim_Status)  + (SELECT COUNT(*) FROM dw.dim_ProblemReason)
              + (SELECT COUNT(*) FROM dw.dim_Client);
END;
GO

/*
   Загрузка фактов (MERGE по ключу гранулярности).
 */
CREATE OR ALTER PROCEDURE etl.usp_Load_Facts
    @mode VARCHAR(10) = 'FULL',
    @rows INT OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    /* При полной загрузке очищаем факты, чтобы удалить устаревшие ключи гранулярности */
    IF @mode = 'FULL'
    BEGIN
        DELETE FROM dw.fact_Problems;
        DELETE FROM dw.fact_Reviews;
        DELETE FROM dw.fact_Tasks;
        DELETE FROM dw.fact_Orders;
    END

    /* fact_Orders: неделя × услуга × версия клиента × менеджер × статус */
    ;WITH src AS (
        SELECT dd.week_start AS week_start_date,
               o.service_code,
               c.client_version_code,
               o.manager_code AS employee_code,
               o.status_code,
               COUNT(*) AS orders_accepted,
               SUM(CAST(o.is_completed AS INT)) AS orders_completed,
               SUM(o.total_cost) AS revenue
        FROM stg.Orders o
        JOIN dw.dim_Date dd ON dd.full_date = o.order_date
        JOIN dw.dim_Client c ON c.client_code = o.client_code
             AND o.order_date >= c.valid_from
             AND (c.valid_to IS NULL OR o.order_date < c.valid_to)
        GROUP BY dd.week_start, o.service_code, c.client_version_code, o.manager_code, o.status_code
    )
    MERGE dw.fact_Orders AS tgt
    USING src ON tgt.week_start_date = src.week_start_date AND tgt.service_code = src.service_code
             AND tgt.client_version_code = src.client_version_code AND tgt.employee_code = src.employee_code
             AND tgt.status_code = src.status_code
    WHEN MATCHED AND (tgt.orders_accepted <> src.orders_accepted OR tgt.orders_completed <> src.orders_completed
                      OR tgt.revenue <> src.revenue) THEN
        UPDATE SET orders_accepted = src.orders_accepted, orders_completed = src.orders_completed, revenue = src.revenue
    WHEN NOT MATCHED BY TARGET THEN
        INSERT (week_start_date, service_code, client_version_code, employee_code, status_code,
                orders_accepted, orders_completed, revenue)
        VALUES (src.week_start_date, src.service_code, src.client_version_code, src.employee_code, src.status_code,
                src.orders_accepted, src.orders_completed, src.revenue);

    /* fact_Tasks: неделя × услуга × исполнитель × статус */
    ;WITH src AS (
        SELECT dd.week_start AS week_start_date,
               t.service_code,
               t.executor_code AS employee_code,
               t.status_code,
               COUNT(*) AS tasks_received,
               SUM(CASE WHEN t.status_code = N'TSK-3' THEN 1 ELSE 0 END) AS tasks_completed,
               SUM(CASE WHEN t.status_code = N'TSK-2' THEN 1 ELSE 0 END) AS tasks_in_progress,
               SUM(CASE WHEN t.status_code = N'TSK-1' THEN 1 ELSE 0 END) AS tasks_assigned,
               SUM(CASE WHEN t.status_code = N'TSK-5' THEN 1 ELSE 0 END) AS tasks_failed,
               SUM(t.planned_days) AS planned_days_sum
        FROM stg.Tasks t
        JOIN dw.dim_Date dd ON dd.full_date = t.task_date
        GROUP BY dd.week_start, t.service_code, t.executor_code, t.status_code
    )
    MERGE dw.fact_Tasks AS tgt
    USING src ON tgt.week_start_date = src.week_start_date AND tgt.service_code = src.service_code
             AND tgt.employee_code = src.employee_code AND tgt.status_code = src.status_code
    WHEN MATCHED AND (tgt.tasks_received <> src.tasks_received OR tgt.tasks_completed <> src.tasks_completed
                      OR tgt.tasks_in_progress <> src.tasks_in_progress OR tgt.tasks_assigned <> src.tasks_assigned
                      OR tgt.tasks_failed <> src.tasks_failed OR tgt.planned_days_sum <> src.planned_days_sum) THEN
        UPDATE SET tasks_received = src.tasks_received, tasks_completed = src.tasks_completed,
                   tasks_in_progress = src.tasks_in_progress, tasks_assigned = src.tasks_assigned,
                   tasks_failed = src.tasks_failed, planned_days_sum = src.planned_days_sum
    WHEN NOT MATCHED BY TARGET THEN
        INSERT (week_start_date, service_code, employee_code, status_code, tasks_received, tasks_completed,
                tasks_in_progress, tasks_assigned, tasks_failed, planned_days_sum)
        VALUES (src.week_start_date, src.service_code, src.employee_code, src.status_code, src.tasks_received,
                src.tasks_completed, src.tasks_in_progress, src.tasks_assigned, src.tasks_failed, src.planned_days_sum);

    /* fact_Reviews: неделя × услуга × менеджер */
    ;WITH src AS (
        SELECT dd.week_start AS week_start_date,
               r.service_code,
               r.manager_code AS employee_code,
               COUNT(*) AS reviews_count,
               SUM(r.evaluation) AS evaluation_sum,
               SUM(CASE WHEN r.evaluation >= 4 THEN 1 ELSE 0 END) AS positive_count,
               SUM(CASE WHEN r.evaluation <= 2 THEN 1 ELSE 0 END) AS negative_count
        FROM stg.Reviews r
        JOIN dw.dim_Date dd ON dd.full_date = r.review_date
        GROUP BY dd.week_start, r.service_code, r.manager_code
    )
    MERGE dw.fact_Reviews AS tgt
    USING src ON tgt.week_start_date = src.week_start_date AND tgt.service_code = src.service_code
             AND tgt.employee_code = src.employee_code
    WHEN MATCHED AND (tgt.reviews_count <> src.reviews_count OR tgt.evaluation_sum <> src.evaluation_sum
                      OR tgt.positive_count <> src.positive_count OR tgt.negative_count <> src.negative_count) THEN
        UPDATE SET reviews_count = src.reviews_count, evaluation_sum = src.evaluation_sum,
                   positive_count = src.positive_count, negative_count = src.negative_count
    WHEN NOT MATCHED BY TARGET THEN
        INSERT (week_start_date, service_code, employee_code, reviews_count, evaluation_sum, positive_count, negative_count)
        VALUES (src.week_start_date, src.service_code, src.employee_code, src.reviews_count, src.evaluation_sum,
                src.positive_count, src.negative_count);

    /* fact_Problems: неделя × исполнитель × категория проблемы */
    ;WITH src AS (
        SELECT dd.week_start AS week_start_date,
               p.executor_code AS employee_code,
               p.problem_code,
               COUNT(*) AS problems_count,
               SUM(CAST(p.is_open AS INT)) AS open_count,
               SUM(CAST(p.is_resolved AS INT)) AS resolved_count
        FROM stg.Problems p
        JOIN dw.dim_Date dd ON dd.full_date = p.problem_date
        GROUP BY dd.week_start, p.executor_code, p.problem_code
    )
    MERGE dw.fact_Problems AS tgt
    USING src ON tgt.week_start_date = src.week_start_date AND tgt.employee_code = src.employee_code
             AND tgt.problem_code = src.problem_code
    WHEN MATCHED AND (tgt.problems_count <> src.problems_count OR tgt.open_count <> src.open_count
                      OR tgt.resolved_count <> src.resolved_count) THEN
        UPDATE SET problems_count = src.problems_count, open_count = src.open_count, resolved_count = src.resolved_count
    WHEN NOT MATCHED BY TARGET THEN
        INSERT (week_start_date, employee_code, problem_code, problems_count, open_count, resolved_count)
        VALUES (src.week_start_date, src.employee_code, src.problem_code, src.problems_count, src.open_count, src.resolved_count);

    SET @rows = (SELECT COUNT(*) FROM stg.Orders) + (SELECT COUNT(*) FROM stg.Tasks)
              + (SELECT COUNT(*) FROM stg.Reviews) + (SELECT COUNT(*) FROM stg.Problems);
END;
GO

/*
   Обновление watermark по фактически обработанным строкам staging.
*/
CREATE OR ALTER PROCEDURE etl.usp_Update_Watermarks
AS
BEGIN
    SET NOCOUNT ON;
    UPDATE etl.Watermark
       SET last_id = COALESCE((SELECT MAX(order_id) FROM stg.Orders), last_id), updated_at = SYSDATETIME()
     WHERE entity = 'Orders';
    UPDATE etl.Watermark
       SET last_id = COALESCE((SELECT MAX(task_id) FROM stg.Tasks), last_id), updated_at = SYSDATETIME()
     WHERE entity = 'Tasks';
    UPDATE etl.Watermark
       SET last_id = COALESCE((SELECT MAX(review_id) FROM stg.Reviews), last_id), updated_at = SYSDATETIME()
     WHERE entity = 'Reviews';
    UPDATE etl.Watermark
       SET last_id = COALESCE((SELECT MAX(problem_id) FROM stg.Problems), last_id), updated_at = SYSDATETIME()
     WHERE entity = 'Problems';
END;
GO

/*
   Главная процедура ETL.
*/
CREATE OR ALTER PROCEDURE etl.usp_RunETL
    @mode        VARCHAR(10) = 'FULL',
    @reload_days INT = 14,
    @change_date DATE = NULL,
    @batch_id    INT OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;
    SET @mode = UPPER(@mode);
    IF @mode NOT IN ('FULL', 'DELTA') THROW 50001, N'Режим ETL должен быть FULL или DELTA.', 1;
    IF @change_date IS NULL SET @change_date = CAST(GETDATE() AS DATE);

    INSERT INTO etl.Batch (mode, reload_days) VALUES (@mode, @reload_days);
    SET @batch_id = SCOPE_IDENTITY();

    DECLARE @t DATETIME2(3), @rows INT, @total INT = 0, @step NVARCHAR(128), @err NVARCHAR(2000);

    BEGIN TRY
        BEGIN TRANSACTION;

        SET @t = SYSDATETIME(); SET @step = N'etl.usp_Extract_Staging';
        EXEC etl.usp_Extract_Staging @mode = @mode, @reload_days = @reload_days, @rows = @rows OUTPUT;
        INSERT INTO etl.LoadLog (batch_id, procedure_name, start_time, end_time, status, rows_affected)
        VALUES (@batch_id, @step, @t, SYSDATETIME(), 'OK', @rows);
        SET @total += @rows;

        SET @t = SYSDATETIME(); SET @step = N'etl.usp_Load_Dimensions';
        EXEC etl.usp_Load_Dimensions @change_date = @change_date, @rows = @rows OUTPUT;
        INSERT INTO etl.LoadLog (batch_id, procedure_name, start_time, end_time, status, rows_affected)
        VALUES (@batch_id, @step, @t, SYSDATETIME(), 'OK', @rows);
        SET @total += @rows;

        SET @t = SYSDATETIME(); SET @step = N'etl.usp_Load_Facts';
        EXEC etl.usp_Load_Facts @mode = @mode, @rows = @rows OUTPUT;
        INSERT INTO etl.LoadLog (batch_id, procedure_name, start_time, end_time, status, rows_affected)
        VALUES (@batch_id, @step, @t, SYSDATETIME(), 'OK', @rows);
        SET @total += @rows;

        SET @t = SYSDATETIME(); SET @step = N'etl.usp_Update_Watermarks';
        EXEC etl.usp_Update_Watermarks;
        INSERT INTO etl.LoadLog (batch_id, procedure_name, start_time, end_time, status, rows_affected)
        VALUES (@batch_id, @step, @t, SYSDATETIME(), 'OK', 4);

        SET @t = SYSDATETIME(); SET @step = N'mart.usp_Refresh_Marts';
        EXEC mart.usp_Refresh_Marts @rows = @rows OUTPUT;
        INSERT INTO etl.LoadLog (batch_id, procedure_name, start_time, end_time, status, rows_affected)
        VALUES (@batch_id, @step, @t, SYSDATETIME(), 'OK', @rows);
        SET @total += @rows;

        COMMIT TRANSACTION;

        UPDATE etl.Batch
           SET finished_at = SYSDATETIME(), status = 'OK',
               note = N'Обработано строк (суммарно по шагам): ' + CAST(@total AS NVARCHAR(20))
         WHERE batch_id = @batch_id;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        SET @err = ERROR_MESSAGE();
        INSERT INTO etl.LoadLog (batch_id, procedure_name, start_time, end_time, status, rows_affected, message)
        VALUES (@batch_id, @step, @t, SYSDATETIME(), 'ERROR', NULL, LEFT(@err, 2000));
        UPDATE etl.Batch SET finished_at = SYSDATETIME(), status = 'ERROR', note = LEFT(@err, 500) WHERE batch_id = @batch_id;
        THROW;
    END CATCH
END;
GO

/*
   Витрины данных (полное обновление, быстро на малых агрегатах).
*/
CREATE OR ALTER PROCEDURE mart.usp_Refresh_Marts
    @rows INT OUTPUT
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DELETE FROM mart.dm_ServiceMonthly;
    INSERT INTO mart.dm_ServiceMonthly (month_start, service_code, service_name, service_type_name,
                                        orders_count, completed_orders, revenue, avg_check, refreshed_at)
    SELECT DATEFROMPARTS(dd.year_num, dd.month_num, 1), s.service_code, s.service_name, s.service_type_name,
           SUM(f.orders_accepted), SUM(f.orders_completed), SUM(f.revenue),
           CAST(SUM(f.revenue) / NULLIF(SUM(f.orders_accepted), 0) AS DECIMAL(14,2)), SYSDATETIME()
    FROM dw.fact_Orders f
    JOIN dw.dim_Date dd ON dd.full_date = f.week_start_date
    JOIN dw.dim_Service s ON s.service_code = f.service_code
    GROUP BY dd.year_num, dd.month_num, s.service_code, s.service_name, s.service_type_name;

    DELETE FROM mart.dm_ExecutorWeekly;
    INSERT INTO mart.dm_ExecutorWeekly (week_start_date, employee_code, executor_name, position_name,
                                        tasks_received, tasks_completed, tasks_failed, tasks_in_progress, completion_rate, refreshed_at)
    SELECT f.week_start_date, e.employee_code, e.employee_name, e.position_name,
           SUM(f.tasks_received), SUM(f.tasks_completed), SUM(f.tasks_failed), SUM(f.tasks_in_progress),
           CAST(100.0 * SUM(f.tasks_completed) / NULLIF(SUM(f.tasks_received), 0) AS DECIMAL(5,2)), SYSDATETIME()
    FROM dw.fact_Tasks f
    JOIN dw.dim_Employee e ON e.employee_code = f.employee_code
    WHERE e.employee_type = N'Исполнитель'
    GROUP BY f.week_start_date, e.employee_code, e.employee_name, e.position_name;

    DELETE FROM mart.dm_ProblemWeekly;
    INSERT INTO mart.dm_ProblemWeekly (week_start_date, problem_code, problem_category, problems_count,
                                       open_count, resolved_count, refreshed_at)
    SELECT f.week_start_date, p.problem_code, p.problem_category, SUM(f.problems_count),
           SUM(f.open_count), SUM(f.resolved_count), SYSDATETIME()
    FROM dw.fact_Problems f
    JOIN dw.dim_ProblemReason p ON p.problem_code = f.problem_code
    GROUP BY f.week_start_date, p.problem_code, p.problem_category;

    SET @rows = (SELECT COUNT(*) FROM mart.dm_ServiceMonthly)
              + (SELECT COUNT(*) FROM mart.dm_ExecutorWeekly)
              + (SELECT COUNT(*) FROM mart.dm_ProblemWeekly);
END;
GO

/*
   Контроль качества данных: сверка ХД с источником, целостность, профиль ОБД.
*/
CREATE OR ALTER PROCEDURE etl.usp_RunDQChecks
AS
BEGIN
    SET NOCOUNT ON;
    DELETE FROM dq.CheckResults;

    /* 1. Корректность: источник ↔ ХД */
    ;WITH c AS (
        SELECT (SELECT COUNT(*) FROM AtelierDB_Isis.dbo.[order]) AS expected,
               (SELECT ISNULL(SUM(orders_accepted), 0) FROM dw.fact_Orders) AS actual
    )
    INSERT INTO dq.CheckResults (check_group, check_name, severity, expected, actual, details)
    SELECT N'CORRECTNESS', N'Число принятых заказов: источник = ХД', CASE WHEN expected = actual THEN 'PASS' ELSE 'FAIL' END,
           CAST(expected AS NVARCHAR(100)), CAST(actual AS NVARCHAR(100)), N'Сумма fact_Orders.orders_accepted'
    FROM c;

    ;WITH s AS (SELECT ISNULL(SUM(total_cost), 0) AS v FROM AtelierDB_Isis.dbo.[order]),
          d AS (SELECT ISNULL(SUM(revenue), 0) AS v FROM dw.fact_Orders)
    INSERT INTO dq.CheckResults (check_group, check_name, severity, expected, actual, details)
    SELECT N'CORRECTNESS', N'Выручка: источник = ХД', CASE WHEN s.v = d.v THEN 'PASS' ELSE 'FAIL' END,
           CAST(s.v AS NVARCHAR(100)), CAST(d.v AS NVARCHAR(100)), N'Сумма order.total_cost = SUM(fact_Orders.revenue)'
    FROM s CROSS JOIN d;

    ;WITH s AS (SELECT COUNT(*) AS v FROM AtelierDB_Isis.dbo.task),
          d AS (SELECT ISNULL(SUM(tasks_received), 0) AS v FROM dw.fact_Tasks)
    INSERT INTO dq.CheckResults (check_group, check_name, severity, expected, actual, details)
    SELECT N'CORRECTNESS', N'Число заданий: источник = ХД', CASE WHEN s.v = d.v THEN 'PASS' ELSE 'FAIL' END,
           CAST(s.v AS NVARCHAR(100)), CAST(d.v AS NVARCHAR(100)), N'Сумма fact_Tasks.tasks_received'
    FROM s CROSS JOIN d;

    ;WITH s AS (SELECT COUNT(*) AS cnt, ISNULL(SUM(evaluation), 0) AS sm FROM AtelierDB_Isis.dbo.review),
          d AS (SELECT ISNULL(SUM(reviews_count), 0) AS cnt, ISNULL(SUM(evaluation_sum), 0) AS sm FROM dw.fact_Reviews)
    INSERT INTO dq.CheckResults (check_group, check_name, severity, expected, actual, details)
    SELECT N'CORRECTNESS', N'Отзывы (количество и сумма оценок): источник = ХД',
           CASE WHEN s.cnt = d.cnt AND s.sm = d.sm THEN 'PASS' ELSE 'FAIL' END,
           CAST(s.cnt AS NVARCHAR(100)) + N' / ' + CAST(s.sm AS NVARCHAR(100)),
           CAST(d.cnt AS NVARCHAR(100)) + N' / ' + CAST(d.sm AS NVARCHAR(100)), N'review vs fact_Reviews'
    FROM s CROSS JOIN d;

    ;WITH s AS (SELECT COUNT(*) AS v FROM AtelierDB_Isis.dbo.problem),
          d AS (SELECT ISNULL(SUM(problems_count), 0) AS v FROM dw.fact_Problems)
    INSERT INTO dq.CheckResults (check_group, check_name, severity, expected, actual, details)
    SELECT N'CORRECTNESS', N'Число проблем: источник = ХД', CASE WHEN s.v = d.v THEN 'PASS' ELSE 'FAIL' END,
           CAST(s.v AS NVARCHAR(100)), CAST(d.v AS NVARCHAR(100)), N'Сумма fact_Problems.problems_count'
    FROM s CROSS JOIN d;

    ;WITH ls AS (
        SELECT os.order_id, os.status_type_id,
               ROW_NUMBER() OVER (PARTITION BY os.order_id ORDER BY os.change_time DESC, os.id_order_status DESC) AS rn
        FROM AtelierDB_Isis.dbo.order_status os
    ), s AS (
        SELECT COUNT(*) AS v FROM AtelierDB_Isis.dbo.[order] o
        LEFT JOIN (SELECT order_id, status_type_id FROM ls WHERE rn = 1) x ON x.order_id = o.id_order
        WHERE x.status_type_id = 4
    ), d AS (SELECT ISNULL(SUM(orders_completed), 0) AS v FROM dw.fact_Orders)
    INSERT INTO dq.CheckResults (check_group, check_name, severity, expected, actual, details)
    SELECT N'CORRECTNESS', N'Выполненные (выданные) заказы: источник = ХД', CASE WHEN s.v = d.v THEN 'PASS' ELSE 'FAIL' END,
           CAST(s.v AS NVARCHAR(100)), CAST(d.v AS NVARCHAR(100)), N'Последний статус заказа = «Выдан»'
    FROM s CROSS JOIN d;

    /* 2. Ссылочная целостность и инварианты */
    ;WITH c AS (
        SELECT (SELECT COUNT(*) FROM dw.fact_Orders f
                LEFT JOIN dw.dim_Service s ON s.service_code = f.service_code
                LEFT JOIN dw.dim_Client c ON c.client_version_code = f.client_version_code
                LEFT JOIN dw.dim_Employee e ON e.employee_code = f.employee_code
                LEFT JOIN dw.dim_Status st ON st.status_code = f.status_code
                LEFT JOIN dw.dim_Date d ON d.full_date = f.week_start_date
                WHERE s.service_code IS NULL OR c.client_version_code IS NULL OR e.employee_code IS NULL
                   OR st.status_code IS NULL OR d.full_date IS NULL) AS v
    )
    INSERT INTO dq.CheckResults (check_group, check_name, severity, expected, actual, details)
    SELECT N'INTEGRITY', N'Ссылочная целостность fact_Orders', CASE WHEN v = 0 THEN 'PASS' ELSE 'FAIL' END,
           N'0', CAST(v AS NVARCHAR(100)), N'Факты без ссылки на измерение'
    FROM c;

    ;WITH c AS (
        SELECT (SELECT COUNT(*) FROM dw.fact_Tasks f
                LEFT JOIN dw.dim_Service s ON s.service_code = f.service_code
                LEFT JOIN dw.dim_Employee e ON e.employee_code = f.employee_code
                LEFT JOIN dw.dim_Status st ON st.status_code = f.status_code
                LEFT JOIN dw.dim_Date d ON d.full_date = f.week_start_date
                WHERE s.service_code IS NULL OR e.employee_code IS NULL OR st.status_code IS NULL OR d.full_date IS NULL) AS v
    )
    INSERT INTO dq.CheckResults (check_group, check_name, severity, expected, actual, details)
    SELECT N'INTEGRITY', N'Ссылочная целостность fact_Tasks', CASE WHEN v = 0 THEN 'PASS' ELSE 'FAIL' END,
           N'0', CAST(v AS NVARCHAR(100)), N'Факты без ссылки на измерение'
    FROM c;

    ;WITH c AS (
        SELECT COUNT(*) AS v FROM (
            SELECT client_code FROM dw.dim_Client WHERE is_current = 1 GROUP BY client_code HAVING COUNT(*) > 1
        ) x
    )
    INSERT INTO dq.CheckResults (check_group, check_name, severity, expected, actual, details)
    SELECT N'INTEGRITY', N'SCD2: ровно одна текущая версия клиента', CASE WHEN v = 0 THEN 'PASS' ELSE 'FAIL' END,
           N'0', CAST(v AS NVARCHAR(100)), N'Клиенты с несколькими is_current = 1'
    FROM c;

    ;WITH c AS (
        SELECT COUNT(*) AS v FROM dw.dim_Client WHERE valid_to IS NOT NULL AND valid_to <= valid_from
    )
    INSERT INTO dq.CheckResults (check_group, check_name, severity, expected, actual, details)
    SELECT N'INTEGRITY', N'SCD2: корректность интервалов valid_from/valid_to', CASE WHEN v = 0 THEN 'PASS' ELSE 'FAIL' END,
           N'0', CAST(v AS NVARCHAR(100)), N'Закрытые версии с неположительным интервалом'
    FROM c;

    /* 3. Профиль качества исходной ОБД (информационно) */
    ;WITH ls AS (
        SELECT os.order_id, os.status_type_id,
               ROW_NUMBER() OVER (PARTITION BY os.order_id ORDER BY os.change_time DESC, os.id_order_status DESC) AS rn
        FROM AtelierDB_Isis.dbo.order_status os
    ), c AS (
        SELECT COUNT(*) AS v FROM AtelierDB_Isis.dbo.[order] o
        LEFT JOIN (SELECT order_id, status_type_id FROM ls WHERE rn = 1) x ON x.order_id = o.id_order
        WHERE x.status_type_id IS NULL OR x.status_type_id NOT IN (SELECT id_status_type FROM AtelierDB_Isis.dbo.status_type)
    )
    INSERT INTO dq.CheckResults (check_group, check_name, severity, expected, actual, details)
    SELECT N'SOURCE_PROFILE', N'Заказы без определимого статуса', 'WARN', N'0', CAST(v AS NVARCHAR(100)),
           N'Нет записи в order_status или статус отсутствует в справочнике status_type; в ХД отнесены к ORD-0'
    FROM c;

    ;WITH c AS (SELECT COUNT(*) AS v FROM AtelierDB_Isis.dbo.[order] WHERE total_cost = 0)
    INSERT INTO dq.CheckResults (check_group, check_name, severity, expected, actual, details)
    SELECT N'SOURCE_PROFILE', N'Заказы с нулевой стоимостью', 'WARN', N'0', CAST(v AS NVARCHAR(100)),
           N'Нулевая выручка в исходной ОБД; загружены без изменений'
    FROM c;

    ;WITH c AS (SELECT COUNT(*) AS v FROM AtelierDB_Isis.dbo.problem p
               WHERE NOT EXISTS (SELECT 1 FROM AtelierDB_Isis.dbo.step s WHERE s.id_step = p.step_id))
    INSERT INTO dq.CheckResults (check_group, check_name, severity, expected, actual, details)
    SELECT N'SOURCE_PROFILE', N'Проблемы со ссылкой на несуществующий этап', 'WARN', N'0', CAST(v AS NVARCHAR(100)),
           N'Нарушение ссылочной целостности в учебной ОБД; в ETL проблемы загружаются напрямую по executor_id и дате'
    FROM c;

    ;WITH c AS (
        SELECT (SELECT ISNULL(SUM(amount), 0) FROM AtelierDB_Isis.dbo.payment) AS pay_sum,
               (SELECT ISNULL(SUM(total_cost), 0) FROM AtelierDB_Isis.dbo.[order]) AS ord_sum
    )
    INSERT INTO dq.CheckResults (check_group, check_name, severity, expected, actual, details)
    SELECT N'SOURCE_PROFILE', N'Сумма платежей отличается от суммы заказов', 'WARN',
           CAST(ord_sum AS NVARCHAR(100)), CAST(pay_sum AS NVARCHAR(100)),
           N'Платежи не входят в контур фактов; расхождение требует бизнес-правил сверки'
    FROM c;

    ;WITH c AS (
        SELECT COUNT(*) AS v FROM (
            SELECT order_id, change_time FROM AtelierDB_Isis.dbo.order_status GROUP BY order_id, change_time HAVING COUNT(*) > 1
        ) x
    )
    INSERT INTO dq.CheckResults (check_group, check_name, severity, expected, actual, details)
    SELECT N'SOURCE_PROFILE', N'Дубли отметок времени смены статуса заказа', 'INFO', N'0', CAST(v AS NVARCHAR(100)),
           N'Разрешаются детерминированно: при равном change_time выбирается максимальный id_order_status'
    FROM c;

    ;WITH c AS (
        SELECT (SELECT COUNT(*) FROM AtelierDB_Isis.dbo.[user]) AS users_cnt,
               (SELECT COUNT(*) FROM AtelierDB_Isis.dbo.client) + (SELECT COUNT(*) FROM AtelierDB_Isis.dbo.executor)
               + (SELECT COUNT(*) FROM AtelierDB_Isis.dbo.manager) AS roles_cnt
    )
    INSERT INTO dq.CheckResults (check_group, check_name, severity, expected, actual, details)
    SELECT N'SOURCE_PROFILE', N'Баланс пользователей и ролей', CASE WHEN users_cnt = roles_cnt THEN 'PASS' ELSE 'WARN' END,
           CAST(roles_cnt AS NVARCHAR(100)), CAST(users_cnt AS NVARCHAR(100)), N'user = client + executor + manager'
    FROM c;
END;
GO

PRINT N'Процедуры ETL, витрин и DQ созданы.';
GO
