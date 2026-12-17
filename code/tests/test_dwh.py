"""
Автоматические тесты хранилища.
Проверки:
  1) наличие объектов схемы;
  2) результаты контроля качества (dq.CheckResults): CORRECTNESS/INTEGRITY без FAIL;
  3) сверка контрольных сумм источник ↔ ХД;
  4) SCD2: изменение атрибута клиента создаёт версию, старые заказы остаются на старой версии (выполняется в транзакции с откатом, данные не изменяются);
  5) идемпотентность DELTA-ETL (два последовательных запуска не меняют контрольные суммы);
  6) индексированные представления (6 штук) имеют уникальный кластерный индекс и совпадают с фактами.

Запуск: .venv\\Scripts\\python.exe code\\tests\\test_dwh.py
"""
import os
import sys
from datetime import date

import pyodbc

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
REPORT = os.path.join(ROOT, "docs", "test_report.txt")

CONN_STR = (
    "DRIVER={ODBC Driver 17 for SQL Server};SERVER=localhost;DATABASE=AtelierDWH;"
    "Trusted_Connection=yes;TrustServerCertificate=yes"
)

results = []


def check(name, condition, details=""):
    status = "PASS" if condition else "FAIL"
    results.append((status, name, details))
    print(f"[{status}] {name}" + (f" — {details}" if details else ""))
    return condition


def scalar(cur, sql, params=()):
    cur.execute(sql, params)
    r = cur.fetchone()
    return r[0] if r else None


def main():
    cn = pyodbc.connect(CONN_STR, autocommit=True)
    cur = cn.cursor()

    # 1. Объекты схемы
    expected_tables = ["dw.dim_Date", "dw.dim_Service", "dw.dim_Employee", "dw.dim_Client", "dw.dim_Status",
                       "dw.dim_ProblemReason", "dw.fact_Orders", "dw.fact_Tasks", "dw.fact_Reviews", "dw.fact_Problems",
                       "stg.Orders", "etl.Batch", "etl.LoadLog", "etl.Watermark", "dq.CheckResults",
                       "mart.dm_ServiceMonthly", "mart.dm_ExecutorWeekly", "mart.dm_ProblemWeekly"]
    missing = [t for t in expected_tables if scalar(cur, "SELECT OBJECT_ID(?, 'U')", (t,)) is None]
    check("Объекты схемы: все таблицы созданы", not missing, f"отсутствуют: {missing}" if missing else f"{len(expected_tables)} таблиц")

    expected_procs = ["etl.usp_RunETL", "etl.usp_Extract_Staging", "etl.usp_Load_Dimensions", "etl.usp_Load_Facts",
                      "etl.usp_Update_Watermarks", "etl.usp_RunDQChecks", "mart.usp_Refresh_Marts"]
    missing = [p for p in expected_procs if scalar(cur, "SELECT OBJECT_ID(?, 'P')", (p,)) is None]
    check("Объекты схемы: все процедуры созданы", not missing, f"отсутствуют: {missing}" if missing else f"{len(expected_procs)} процедур")

    # 2. Data Quality
    cur.execute("EXEC etl.usp_RunDQChecks")
    fails = cur.execute("SELECT check_name, expected, actual FROM dq.CheckResults WHERE severity = 'FAIL'").fetchall()
    check("DQ: нет проваленных проверок CORRECTNESS/INTEGRITY", len(fails) == 0, str(fails) if fails else "0 FAIL")
    cur.execute("SELECT check_group, severity, COUNT(*) FROM dq.CheckResults GROUP BY check_group, severity ORDER BY 1,2")
    dq_summary = cur.fetchall()
    check("DQ: корректность 6/6 PASS, целостность 4/4 PASS",
          all(any(r[0] == g and r[1] == "PASS" and r[2] == n for r in dq_summary) for g, n in [("CORRECTNESS", 6), ("INTEGRITY", 4)]),
          "; ".join(f"{r[0]}/{r[1]}={r[2]}" for r in dq_summary))

    # 3. Контрольные суммы
    pairs = [
        ("Заказы", "SELECT COUNT(*) FROM AtelierDB_Isis.dbo.[order]", "SELECT SUM(orders_accepted) FROM dw.fact_Orders"),
        ("Выручка", "SELECT SUM(total_cost) FROM AtelierDB_Isis.dbo.[order]", "SELECT SUM(revenue) FROM dw.fact_Orders"),
        ("Задания", "SELECT COUNT(*) FROM AtelierDB_Isis.dbo.task", "SELECT SUM(tasks_received) FROM dw.fact_Tasks"),
        ("Отзывы", "SELECT COUNT(*) FROM AtelierDB_Isis.dbo.review", "SELECT SUM(reviews_count) FROM dw.fact_Reviews"),
        ("Сумма оценок", "SELECT SUM(evaluation) FROM AtelierDB_Isis.dbo.review", "SELECT SUM(evaluation_sum) FROM dw.fact_Reviews"),
        ("Проблемы", "SELECT COUNT(*) FROM AtelierDB_Isis.dbo.problem", "SELECT SUM(problems_count) FROM dw.fact_Problems"),
    ]
    for name, src_sql, dwh_sql in pairs:
        s, d = scalar(cur, src_sql), scalar(cur, dwh_sql)
        check(f"Сверка «источник = ХД»: {name}", s == d, f"{s} = {d}")

    # 4. SCD2 в транзакции с откатом
    cn_tx = pyodbc.connect(CONN_STR, autocommit=False)
    tx = cn_tx.cursor()
    try:
        rec = tx.execute("""
            SELECT TOP (1) c.client_code, c.client_version_code, c.phone, c.valid_from,
                   (SELECT COUNT(*) FROM dw.fact_Orders f WHERE f.client_version_code = c.client_version_code) AS orders_cnt
            FROM dw.dim_Client c
            WHERE c.is_current = 1 AND c.valid_from < '2026-12-20'
              AND EXISTS (SELECT 1 FROM dw.fact_Orders f WHERE f.client_version_code = c.client_version_code)
            ORDER BY c.client_code
        """).fetchone()
        code, old_ver, old_phone, old_from, orders_cnt = rec
        new_phone = "79990000000" if old_phone != "79990000000" else "79990000001"
        tx.execute("UPDATE stg.Client SET phone = ?, client_name = client_name + N' (тест SCD2)' WHERE client_code = ?", (new_phone, code))
        tx.execute("DECLARE @r INT; EXEC etl.usp_Load_Dimensions @change_date = '2026-12-20', @rows = @r OUTPUT;")
        versions = tx.execute("SELECT client_version_code, phone, valid_from, valid_to, is_current FROM dw.dim_Client WHERE client_code = ? ORDER BY valid_from", (code,)).fetchall()
        old_row = [v for v in versions if v[0] == old_ver][0]
        cur_row = [v for v in versions if v[4] == 1]
        check("SCD2: создана новая версия клиента", len(versions) == 2 and len(cur_row) == 1 and cur_row[0][0] != old_ver,
              f"клиент {code}: версий {len(versions)}, текущая {cur_row[0][0] if cur_row else None}")
        check("SCD2: старая версия закрыта датой изменения", old_row[3] is not None and str(old_row[3])[:10] == "2026-12-20" and old_row[4] == 0,
              f"valid_to={old_row[3]}, is_current={old_row[4]}")
        check("SCD2: атрибут новой версии обновлён", cur_row and cur_row[0][1] == new_phone, f"phone={cur_row[0][1] if cur_row else None}")
        cnt_old = scalar(tx, "SELECT COUNT(*) FROM dw.fact_Orders WHERE client_version_code = ?", (old_ver,))
        check("SCD2: исторические заказы остались на старой версии", cnt_old == orders_cnt, f"заказов на {old_ver}: {cnt_old} (было {orders_cnt})")
        tx.connection.rollback()
        check("SCD2: тестовые изменения откатаны", scalar(cur, "SELECT COUNT(*) FROM dw.dim_Client WHERE client_code = ?", (code,)) == 1, "rollback выполнен")
    except Exception as e:
        cn_tx.rollback()
        check("SCD2: тест выполнен без исключений", False, repr(e))
    finally:
        cn_tx.close()

    # 5. Идемпотентность DELTA-ETL
    def checksums():
        cur.execute("""
            SELECT (SELECT COUNT(*) FROM dw.fact_Orders), (SELECT SUM(revenue) FROM dw.fact_Orders),
                   (SELECT COUNT(*) FROM dw.fact_Tasks), (SELECT SUM(tasks_received) FROM dw.fact_Tasks),
                   (SELECT COUNT(*) FROM dw.fact_Reviews), (SELECT SUM(evaluation_sum) FROM dw.fact_Reviews),
                   (SELECT COUNT(*) FROM dw.fact_Problems), (SELECT SUM(problems_count) FROM dw.fact_Problems),
                   (SELECT COUNT(*) FROM dw.dim_Client)
        """)
        return tuple(cur.fetchone())

    # для чистоты эксперимента staging заполним delta-выгрузкой через штатный ETL
    before = checksums()
    cur.execute("DECLARE @b INT; EXEC etl.usp_RunETL @mode = 'DELTA', @reload_days = 14, @batch_id = @b OUTPUT; SELECT @b")
    b1 = cur.fetchone()[0]
    mid = checksums()
    cur.execute("DECLARE @b INT; EXEC etl.usp_RunETL @mode = 'DELTA', @reload_days = 14, @batch_id = @b OUTPUT; SELECT @b")
    b2 = cur.fetchone()[0]
    after = checksums()
    check("Идемпотентность: DELTA-ETL №1 не изменил контрольные суммы", before == mid)
    check("Идемпотентность: DELTA-ETL №2 не изменил контрольные суммы", mid == after)
    stg_delta = scalar(cur, "SELECT COUNT(*) FROM stg.Orders")
    stg_full = 50005
    check("DELTA-ETL обрабатывает меньше строк, чем FULL", 0 < stg_delta < stg_full, f"stg.Orders={stg_delta} из {stg_full}")
    cur.execute("SELECT batch_id, mode, status, DATEDIFF(MILLISECOND, started_at, finished_at) FROM etl.Batch WHERE batch_id IN (?, ?) ORDER BY batch_id", (b1, b2))
    check("DELTA-ETL: оба запуска завершены со статусом OK", all(r[2] == "OK" for r in cur.fetchall()), f"batch_id={b1},{b2}")

    # 6. Индексированные представления
    cur.execute("""
        SELECT v.name, COUNT(i.index_id) AS clustered_idx
        FROM sys.views v
        JOIN sys.indexes i ON i.object_id = v.object_id AND i.index_id > 0 AND i.type = 1 AND i.is_unique = 1
        WHERE v.name IN ('vw_OrdersByServiceWeek','vw_OrdersByStatus','vw_TasksByExecutorWeek','vw_TasksByExecutor',
                         'vw_ReviewsByServiceWeek','vw_ProblemsByWeekCategory')
        GROUP BY v.name
    """)
    idx_views = cur.fetchall()
    check("Индексированные представления: 6 из 6 имеют уникальный кластерный индекс", len(idx_views) == 6, "; ".join(r[0] for r in idx_views))

    pairs_v = [
        ("vw_OrdersByServiceWeek", "SELECT SUM(orders_count) FROM dw.vw_OrdersByServiceWeek WITH (NOEXPAND)", "SELECT SUM(orders_accepted) FROM dw.fact_Orders"),
        ("vw_OrdersByStatus", "SELECT SUM(orders_count) FROM dw.vw_OrdersByStatus WITH (NOEXPAND)", "SELECT SUM(orders_accepted) FROM dw.fact_Orders"),
        ("vw_TasksByExecutorWeek", "SELECT SUM(tasks_received) FROM dw.vw_TasksByExecutorWeek WITH (NOEXPAND)", "SELECT SUM(tasks_received) FROM dw.fact_Tasks"),
        ("vw_TasksByExecutor", "SELECT SUM(tasks_received) FROM dw.vw_TasksByExecutor WITH (NOEXPAND)", "SELECT SUM(tasks_received) FROM dw.fact_Tasks"),
        ("vw_ReviewsByServiceWeek", "SELECT SUM(evaluation_sum) FROM dw.vw_ReviewsByServiceWeek WITH (NOEXPAND)", "SELECT SUM(evaluation_sum) FROM dw.fact_Reviews"),
        ("vw_ProblemsByWeekCategory", "SELECT SUM(problems_count) FROM dw.vw_ProblemsByWeekCategory WITH (NOEXPAND)", "SELECT SUM(problems_count) FROM dw.fact_Problems"),
    ]
    for name, v_sql, f_sql in pairs_v:
        a, b = scalar(cur, v_sql), scalar(cur, f_sql)
        check(f"Индексированное представление {name} = факт", a == b, f"{a} = {b}")

    cn.close()

    passed = sum(1 for r in results if r[0] == "PASS")
    failed = sum(1 for r in results if r[0] == "FAIL")
    print(f"\nИТОГО: {passed} PASS, {failed} FAIL")
    with open(REPORT, "w", encoding="utf-8") as f:
        f.write("InnoTech 2026 | AtelierDWH - протокол автоматических тестов\n")
        f.write("=" * 70 + "\n")
        for status, name, details in results:
            f.write(f"[{status}] {name}" + (f" — {details}" if details else "") + "\n")
        f.write("=" * 70 + f"\nИТОГО: {passed} PASS, {failed} FAIL\n")
    print("Протокол сохранён:", REPORT)
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
