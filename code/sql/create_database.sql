/* 
   00. Создание базы данных аналитического контура и схем.
   Запуск: sqlcmd -S localhost -E -C -f 65001 -i create_database.sql
   Исходная ОБД AtelierDB_Isis не изменяется.
 */
SET NOCOUNT ON;
GO

IF DB_ID(N'AtelierDWH') IS NULL
BEGIN
    CREATE DATABASE AtelierDWH;
    PRINT N'База данных AtelierDWH создана.';
END
ELSE
    PRINT N'База данных AtelierDWH уже существует.';
GO

USE AtelierDWH;
GO

IF NOT EXISTS (SELECT 1 FROM sys.schemas WHERE name = N'stg') EXEC(N'CREATE SCHEMA stg AUTHORIZATION dbo;');
IF NOT EXISTS (SELECT 1 FROM sys.schemas WHERE name = N'dw')  EXEC(N'CREATE SCHEMA dw  AUTHORIZATION dbo;');
IF NOT EXISTS (SELECT 1 FROM sys.schemas WHERE name = N'mart') EXEC(N'CREATE SCHEMA mart AUTHORIZATION dbo;');
IF NOT EXISTS (SELECT 1 FROM sys.schemas WHERE name = N'etl') EXEC(N'CREATE SCHEMA etl AUTHORIZATION dbo;');
IF NOT EXISTS (SELECT 1 FROM sys.schemas WHERE name = N'dq')  EXEC(N'CREATE SCHEMA dq  AUTHORIZATION dbo;');
IF NOT EXISTS (SELECT 1 FROM sys.schemas WHERE name = N'rpt') EXEC(N'CREATE SCHEMA rpt AUTHORIZATION dbo;');
GO

PRINT N'Схемы stg, dw, mart, etl, dq, rpt готовы.';
GO
