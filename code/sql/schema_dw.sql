/* 
   01. Схема хранилища данных: измерения и факты (схема «созвездие»).
   Гранулярность фактов: календарная неделя (понедельник).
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

/* Удаление в порядке зависимостей (для воспроизводимой пересборки) */
IF OBJECT_ID(N'dw.fact_Problems', 'U') IS NOT NULL DROP TABLE dw.fact_Problems;
IF OBJECT_ID(N'dw.fact_Reviews', 'U') IS NOT NULL DROP TABLE dw.fact_Reviews;
IF OBJECT_ID(N'dw.fact_Tasks', 'U') IS NOT NULL DROP TABLE dw.fact_Tasks;
IF OBJECT_ID(N'dw.fact_Orders', 'U') IS NOT NULL DROP TABLE dw.fact_Orders;
IF OBJECT_ID(N'dw.dim_ProblemReason', 'U') IS NOT NULL DROP TABLE dw.dim_ProblemReason;
IF OBJECT_ID(N'dw.dim_Status', 'U') IS NOT NULL DROP TABLE dw.dim_Status;
IF OBJECT_ID(N'dw.dim_Employee', 'U') IS NOT NULL DROP TABLE dw.dim_Employee;
IF OBJECT_ID(N'dw.dim_Client', 'U') IS NOT NULL DROP TABLE dw.dim_Client;
IF OBJECT_ID(N'dw.dim_Service', 'U') IS NOT NULL DROP TABLE dw.dim_Service;
IF OBJECT_ID(N'dw.dim_Date', 'U') IS NOT NULL DROP TABLE dw.dim_Date;
GO

/* ИЗМЕРЕНИЯ */

CREATE TABLE dw.dim_Date (
    full_date     DATE         NOT NULL,
    day_num       TINYINT      NOT NULL,
    week_num      TINYINT      NOT NULL,
    week_start    DATE         NOT NULL,
    month_num     TINYINT      NOT NULL,
    month_name    NVARCHAR(20) NOT NULL,
    quarter_num   TINYINT      NOT NULL,
    year_num      SMALLINT     NOT NULL,
    day_of_week   NVARCHAR(20) NOT NULL,
    is_weekend    BIT          NOT NULL,
    CONSTRAINT PK_dim_Date PRIMARY KEY CLUSTERED (full_date)
);
GO

CREATE TABLE dw.dim_Service (
    service_code      NVARCHAR(20)  NOT NULL,
    source_service_id INT           NULL,
    service_name      NVARCHAR(200) NOT NULL,
    service_type_name NVARCHAR(50)  NULL,
    price             DECIMAL(10,2) NULL,
    execution_days    INT           NULL,
    CONSTRAINT PK_dim_Service PRIMARY KEY CLUSTERED (service_code)
);
GO

CREATE TABLE dw.dim_Employee (
    employee_code    NVARCHAR(20)  NOT NULL,
    employee_type    NVARCHAR(20)  NOT NULL,
    employee_name    NVARCHAR(200) NOT NULL,
    personnel_number INT           NULL,
    position_name    NVARCHAR(50)  NULL,
    qualification    NVARCHAR(200) NULL,
    rating           DECIMAL(5,2)  NULL,
    CONSTRAINT PK_dim_Employee PRIMARY KEY CLUSTERED (employee_code)
);
GO

CREATE TABLE dw.dim_Client (
    client_version_code NVARCHAR(30)  NOT NULL,
    client_code         NVARCHAR(20)  NOT NULL,
    client_name         NVARCHAR(200) NOT NULL,
    phone               VARCHAR(20)   NULL,
    email               NVARCHAR(200) NULL,
    rating              DECIMAL(5,2)  NULL,
    valid_from          DATE          NOT NULL,
    valid_to            DATE          NULL,
    is_current          BIT           NOT NULL DEFAULT (1),
    CONSTRAINT PK_dim_Client PRIMARY KEY CLUSTERED (client_version_code),
    CONSTRAINT UQ_dim_Client UNIQUE (client_code, valid_from)
);
GO
CREATE INDEX IX_dim_Client_current ON dw.dim_Client (client_code, is_current) INCLUDE (client_name, phone, email, rating);
GO

CREATE TABLE dw.dim_Status (
    status_code   NVARCHAR(20) NOT NULL,
    status_entity NVARCHAR(20) NOT NULL,
    status_name   NVARCHAR(50) NOT NULL,
    CONSTRAINT PK_dim_Status PRIMARY KEY CLUSTERED (status_code)
);
GO

CREATE TABLE dw.dim_ProblemReason (
    problem_code        NVARCHAR(30)  NOT NULL,
    parent_problem_code NVARCHAR(30)  NULL,
    problem_category    NVARCHAR(100) NOT NULL,
    reason_description  NVARCHAR(255) NULL,
    CONSTRAINT PK_dim_ProblemReason PRIMARY KEY CLUSTERED (problem_code),
    CONSTRAINT FK_dim_ProblemReason_Parent FOREIGN KEY (parent_problem_code)
        REFERENCES dw.dim_ProblemReason (problem_code)
);
GO

/* ФАКТЫ */

CREATE TABLE dw.fact_Orders (
    week_start_date     DATE          NOT NULL,
    service_code        NVARCHAR(20)  NOT NULL,
    client_version_code NVARCHAR(30)  NOT NULL,
    employee_code       NVARCHAR(20)  NOT NULL,   -- менеджер заказа
    status_code         NVARCHAR(20)  NOT NULL,
    orders_accepted     INT           NOT NULL,
    orders_completed    INT           NOT NULL,
    revenue             DECIMAL(14,2) NOT NULL,
    CONSTRAINT PK_fact_Orders PRIMARY KEY CLUSTERED
        (week_start_date, service_code, client_version_code, employee_code, status_code),
    CONSTRAINT FK_fact_Orders_Date     FOREIGN KEY (week_start_date)     REFERENCES dw.dim_Date (full_date),
    CONSTRAINT FK_fact_Orders_Service  FOREIGN KEY (service_code)        REFERENCES dw.dim_Service (service_code),
    CONSTRAINT FK_fact_Orders_Client   FOREIGN KEY (client_version_code) REFERENCES dw.dim_Client (client_version_code),
    CONSTRAINT FK_fact_Orders_Employee FOREIGN KEY (employee_code)       REFERENCES dw.dim_Employee (employee_code),
    CONSTRAINT FK_fact_Orders_Status   FOREIGN KEY (status_code)         REFERENCES dw.dim_Status (status_code)
);
GO
CREATE INDEX IX_fact_Orders_Service ON dw.fact_Orders (service_code, week_start_date) INCLUDE (orders_accepted, orders_completed, revenue);
CREATE INDEX IX_fact_Orders_Employee ON dw.fact_Orders (employee_code, week_start_date) INCLUDE (orders_accepted, orders_completed, revenue);
GO

CREATE TABLE dw.fact_Tasks (
    week_start_date     DATE          NOT NULL,
    service_code        NVARCHAR(20)  NOT NULL,
    employee_code       NVARCHAR(20)  NOT NULL,   -- исполнитель задания
    status_code         NVARCHAR(20)  NOT NULL,   -- статус задания
    tasks_received      INT           NOT NULL,
    tasks_completed     INT           NOT NULL,
    tasks_in_progress   INT           NOT NULL,
    tasks_assigned      INT           NOT NULL,
    tasks_failed        INT           NOT NULL,
    planned_days_sum    INT           NOT NULL,
    CONSTRAINT PK_fact_Tasks PRIMARY KEY CLUSTERED
        (week_start_date, service_code, employee_code, status_code),
    CONSTRAINT FK_fact_Tasks_Date     FOREIGN KEY (week_start_date) REFERENCES dw.dim_Date (full_date),
    CONSTRAINT FK_fact_Tasks_Service  FOREIGN KEY (service_code)    REFERENCES dw.dim_Service (service_code),
    CONSTRAINT FK_fact_Tasks_Employee FOREIGN KEY (employee_code)   REFERENCES dw.dim_Employee (employee_code),
    CONSTRAINT FK_fact_Tasks_Status   FOREIGN KEY (status_code)     REFERENCES dw.dim_Status (status_code)
);
GO
CREATE INDEX IX_fact_Tasks_Employee ON dw.fact_Tasks (employee_code, week_start_date) INCLUDE (tasks_received, tasks_completed, tasks_failed);
CREATE INDEX IX_fact_Tasks_Service  ON dw.fact_Tasks (service_code, week_start_date) INCLUDE (tasks_received, tasks_completed, tasks_failed);
GO

CREATE TABLE dw.fact_Reviews (
    week_start_date     DATE         NOT NULL,
    service_code        NVARCHAR(20) NOT NULL,
    employee_code       NVARCHAR(20) NOT NULL,   -- менеджер заказа
    reviews_count       INT          NOT NULL,
    evaluation_sum      INT          NOT NULL,
    positive_count      INT          NOT NULL,   -- оценка >= 4
    negative_count      INT          NOT NULL,   -- оценка <= 2
    CONSTRAINT PK_fact_Reviews PRIMARY KEY CLUSTERED (week_start_date, service_code, employee_code),
    CONSTRAINT FK_fact_Reviews_Date     FOREIGN KEY (week_start_date) REFERENCES dw.dim_Date (full_date),
    CONSTRAINT FK_fact_Reviews_Service  FOREIGN KEY (service_code)    REFERENCES dw.dim_Service (service_code),
    CONSTRAINT FK_fact_Reviews_Employee FOREIGN KEY (employee_code)   REFERENCES dw.dim_Employee (employee_code)
);
GO
CREATE INDEX IX_fact_Reviews_Service  ON dw.fact_Reviews (service_code, week_start_date) INCLUDE (reviews_count, evaluation_sum);
CREATE INDEX IX_fact_Reviews_Employee ON dw.fact_Reviews (employee_code, week_start_date) INCLUDE (reviews_count, evaluation_sum);
GO

CREATE TABLE dw.fact_Problems (
    week_start_date DATE         NOT NULL,
    employee_code   NVARCHAR(20) NOT NULL,   -- исполнитель, у которого зафиксирована проблема
    problem_code    NVARCHAR(30) NOT NULL,   -- категория проблемы
    problems_count  INT          NOT NULL,
    open_count      INT          NOT NULL,
    resolved_count  INT          NOT NULL,
    CONSTRAINT PK_fact_Problems PRIMARY KEY CLUSTERED (week_start_date, employee_code, problem_code),
    CONSTRAINT FK_fact_Problems_Date     FOREIGN KEY (week_start_date) REFERENCES dw.dim_Date (full_date),
    CONSTRAINT FK_fact_Problems_Employee FOREIGN KEY (employee_code)   REFERENCES dw.dim_Employee (employee_code),
    CONSTRAINT FK_fact_Problems_Reason   FOREIGN KEY (problem_code)    REFERENCES dw.dim_ProblemReason (problem_code)
);
GO
CREATE INDEX IX_fact_Problems_Reason ON dw.fact_Problems (problem_code, week_start_date) INCLUDE (problems_count, open_count, resolved_count);
GO

PRINT N'Схема dw создана: 6 измерений, 4 таблицы фактов.';
GO
