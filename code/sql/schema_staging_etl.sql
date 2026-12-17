/*
   02. Схема слоёв: staging, управление ETL, качество данных, витрины.
 */
USE AtelierDWH;
GO

/* STAGING */
IF OBJECT_ID(N'stg.Service', 'U')  IS NOT NULL DROP TABLE stg.Service;
IF OBJECT_ID(N'stg.Employee', 'U') IS NOT NULL DROP TABLE stg.Employee;
IF OBJECT_ID(N'stg.Client', 'U')   IS NOT NULL DROP TABLE stg.Client;
IF OBJECT_ID(N'stg.Status', 'U')   IS NOT NULL DROP TABLE stg.Status;
IF OBJECT_ID(N'stg.Orders', 'U')   IS NOT NULL DROP TABLE stg.Orders;
IF OBJECT_ID(N'stg.Tasks', 'U')    IS NOT NULL DROP TABLE stg.Tasks;
IF OBJECT_ID(N'stg.Reviews', 'U')  IS NOT NULL DROP TABLE stg.Reviews;
IF OBJECT_ID(N'stg.Problems', 'U') IS NOT NULL DROP TABLE stg.Problems;
GO

CREATE TABLE stg.Service (
    service_code      NVARCHAR(20)  NOT NULL,
    source_service_id INT           NULL,
    service_name      NVARCHAR(200) NOT NULL,
    service_type_name NVARCHAR(50)  NULL,
    price             DECIMAL(10,2) NULL,
    execution_days    INT           NULL
);
CREATE TABLE stg.Employee (
    employee_code    NVARCHAR(20)  NOT NULL,
    employee_type    NVARCHAR(20)  NOT NULL,
    employee_name    NVARCHAR(200) NOT NULL,
    personnel_number INT           NULL,
    position_name    NVARCHAR(50)  NULL,
    qualification    NVARCHAR(200) NULL,
    rating           DECIMAL(5,2)  NULL
);
CREATE TABLE stg.Client (
    client_code NVARCHAR(20)  NOT NULL,
    client_name NVARCHAR(200) NOT NULL,
    phone       VARCHAR(20)   NULL,
    email       NVARCHAR(200) NULL,
    rating      DECIMAL(5,2)  NULL
);
CREATE TABLE stg.Status (
    status_code   NVARCHAR(20) NOT NULL,
    status_entity NVARCHAR(20) NOT NULL,
    status_name   NVARCHAR(50) NOT NULL
);
CREATE TABLE stg.Orders (
    order_id     INT           NOT NULL,
    order_date   DATE          NOT NULL,
    service_code NVARCHAR(20)  NOT NULL,
    client_code  NVARCHAR(20)  NOT NULL,
    manager_code NVARCHAR(20)  NOT NULL,
    status_code  NVARCHAR(20)  NOT NULL,
    total_cost   DECIMAL(14,2) NOT NULL,
    is_completed BIT           NOT NULL
);
CREATE TABLE stg.Tasks (
    task_id       INT          NOT NULL,
    task_date     DATE         NOT NULL,
    service_code  NVARCHAR(20) NOT NULL,
    executor_code NVARCHAR(20) NOT NULL,
    status_code   NVARCHAR(20) NOT NULL,
    planned_days  INT          NOT NULL
);
CREATE TABLE stg.Reviews (
    review_id    INT          NOT NULL,
    review_date  DATE         NOT NULL,
    service_code NVARCHAR(20) NOT NULL,
    manager_code NVARCHAR(20) NOT NULL,
    evaluation   INT          NOT NULL
);
CREATE TABLE stg.Problems (
    problem_id   INT          NOT NULL,
    problem_date DATE         NOT NULL,
    executor_code NVARCHAR(20) NOT NULL,
    problem_code NVARCHAR(30) NOT NULL,
    is_open      BIT          NOT NULL,
    is_resolved  BIT          NOT NULL
);
GO

/* УПРАВЛЕНИЕ ETL */
IF OBJECT_ID(N'etl.LoadLog', 'U')  IS NOT NULL DROP TABLE etl.LoadLog;
IF OBJECT_ID(N'etl.Batch', 'U')    IS NOT NULL DROP TABLE etl.Batch;
IF OBJECT_ID(N'etl.Watermark', 'U') IS NOT NULL DROP TABLE etl.Watermark;
GO

CREATE TABLE etl.Batch (
    batch_id    INT IDENTITY(1,1) NOT NULL PRIMARY KEY,
    mode        VARCHAR(10)   NOT NULL,          -- FULL / DELTA
    reload_days INT           NULL,
    started_at  DATETIME2(3)  NOT NULL DEFAULT (SYSDATETIME()),
    finished_at DATETIME2(3)  NULL,
    status      VARCHAR(10)   NOT NULL DEFAULT ('RUNNING'),
    note        NVARCHAR(500) NULL
);
CREATE TABLE etl.LoadLog (
    log_id         INT IDENTITY(1,1) NOT NULL PRIMARY KEY,
    batch_id       INT           NOT NULL,
    procedure_name NVARCHAR(128) NOT NULL,
    start_time     DATETIME2(3)  NOT NULL,
    end_time       DATETIME2(3)  NULL,
    status         VARCHAR(10)   NOT NULL,
    rows_affected  INT           NULL,
    message        NVARCHAR(2000) NULL,
    CONSTRAINT FK_LoadLog_Batch FOREIGN KEY (batch_id) REFERENCES etl.Batch (batch_id)
);
CREATE INDEX IX_LoadLog_Batch ON etl.LoadLog (batch_id);
CREATE TABLE etl.Watermark (
    entity      VARCHAR(30)  NOT NULL PRIMARY KEY,
    last_id     INT          NOT NULL,
    updated_at  DATETIME2(3) NOT NULL
);
GO
INSERT INTO etl.Watermark (entity, last_id, updated_at) VALUES
    ('Orders', 0, '1900-01-01'), ('Tasks', 0, '1900-01-01'),
    ('Reviews', 0, '1900-01-01'), ('Problems', 0, '1900-01-01');
GO

/* КАЧЕСТВО ДАННЫХ (DQ) */
IF OBJECT_ID(N'dq.CheckResults', 'U') IS NOT NULL DROP TABLE dq.CheckResults;
GO
CREATE TABLE dq.CheckResults (
    check_id    INT IDENTITY(1,1) NOT NULL PRIMARY KEY,
    check_group NVARCHAR(50)  NOT NULL,   -- CORRECTNESS / INTEGRITY / SOURCE_PROFILE
    check_name  NVARCHAR(200) NOT NULL,
    severity    VARCHAR(10)   NOT NULL,   -- PASS / FAIL / WARN / INFO
    expected    NVARCHAR(100) NULL,
    actual      NVARCHAR(100) NULL,
    details     NVARCHAR(500) NULL,
    checked_at  DATETIME2(3)  NOT NULL DEFAULT (SYSDATETIME())
);
GO

/* ВИТРИНЫ */
IF OBJECT_ID(N'mart.dm_ServiceMonthly', 'U')  IS NOT NULL DROP TABLE mart.dm_ServiceMonthly;
IF OBJECT_ID(N'mart.dm_ExecutorWeekly', 'U')  IS NOT NULL DROP TABLE mart.dm_ExecutorWeekly;
IF OBJECT_ID(N'mart.dm_ProblemWeekly', 'U')   IS NOT NULL DROP TABLE mart.dm_ProblemWeekly;
GO
CREATE TABLE mart.dm_ServiceMonthly (
    month_start      DATE          NOT NULL,
    service_code     NVARCHAR(20)  NOT NULL,
    service_name     NVARCHAR(200) NOT NULL,
    service_type_name NVARCHAR(50) NULL,
    orders_count     INT           NOT NULL,
    completed_orders INT           NOT NULL,
    revenue          DECIMAL(14,2) NOT NULL,
    avg_check        DECIMAL(14,2) NOT NULL,
    refreshed_at     DATETIME2(3)  NOT NULL DEFAULT (SYSDATETIME()),
    CONSTRAINT PK_dm_ServiceMonthly PRIMARY KEY CLUSTERED (month_start, service_code)
);
CREATE TABLE mart.dm_ExecutorWeekly (
    week_start_date  DATE          NOT NULL,
    employee_code    NVARCHAR(20)  NOT NULL,
    executor_name    NVARCHAR(200) NOT NULL,
    position_name    NVARCHAR(50)  NULL,
    tasks_received   INT           NOT NULL,
    tasks_completed  INT           NOT NULL,
    tasks_failed     INT           NOT NULL,
    tasks_in_progress INT          NOT NULL,
    completion_rate  DECIMAL(5,2)  NULL,
    refreshed_at     DATETIME2(3)  NOT NULL DEFAULT (SYSDATETIME()),
    CONSTRAINT PK_dm_ExecutorWeekly PRIMARY KEY CLUSTERED (week_start_date, employee_code)
);
CREATE TABLE mart.dm_ProblemWeekly (
    week_start_date DATE          NOT NULL,
    problem_code    NVARCHAR(30)  NOT NULL,
    problem_category NVARCHAR(100) NOT NULL,
    problems_count  INT           NOT NULL,
    open_count      INT           NOT NULL,
    resolved_count  INT           NOT NULL,
    refreshed_at    DATETIME2(3)  NOT NULL DEFAULT (SYSDATETIME()),
    CONSTRAINT PK_dm_ProblemWeekly PRIMARY KEY CLUSTERED (week_start_date, problem_code)
);
GO

PRINT N'Слои staging, etl, dq, mart созданы.';
GO
