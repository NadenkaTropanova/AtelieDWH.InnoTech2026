"""
Стенд сравнительного бенчмарка: ОБД (OLTP) -> ХД (базовая модель) -> материализованные
представления/витрины.

Методика:
  * для каждого бизнес-вопроса выполняются три эквивалентных SQL-запроса,
    возвращающих одинаковый результат (проверяется контрольной суммой);
  * по 2 выполнения на запрос;
  * «горячий» режим: 15 выполнений, фиксируются медиана, p95, минимум;
  * «холодный» режим: 3 выполнения после DBCC DROPCLEANBUFFERS;
  * логические чтения берутся из SET STATISTICS IO ON (сумма по таблицам);
  * время - настенные часы (time.perf_counter), мс.

Запуск: .venv\\Scripts\\python.exe code\\benchmark\\run_benchmark.py
"""
import os
import re
import sys
import json
import time
import math
import statistics
from datetime import date, datetime
from decimal import Decimal

import pyodbc
import pandas as pd

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
OUT_DIR = os.path.join(ROOT, "docs", "benchmark")
os.makedirs(OUT_DIR, exist_ok=True)

CONN_STR = (
    "DRIVER={ODBC Driver 17 for SQL Server};"
    "SERVER=localhost;DATABASE=AtelierDWH;"
    "Trusted_Connection=yes;TrustServerCertificate=yes"
)
WARM_RUNS = 15
COLD_RUNS = 3
WARMUP_RUNS = 2

# Запросы. Для каждого бизнес-вопроса — три уровня детализации.
QUERIES = {
    "Q1_weekly_revenue": {
        "title": "Недельная динамика выручки (28 недель)",
        "oltp": """
            SELECT DATEADD(DAY, 1 - DATEPART(WEEKDAY, o.order_date_only), o.order_date_only) AS week_start,
                   COUNT_BIG(*) AS orders_count,
                   SUM(o.total_cost) AS revenue
            FROM AtelierDB_Isis.dbo.[order] o
            WHERE o.order_date_only IS NOT NULL
            GROUP BY DATEADD(DAY, 1 - DATEPART(WEEKDAY, o.order_date_only), o.order_date_only)
            ORDER BY week_start
        """,
        "dwh": """
            SELECT f.week_start_date AS week_start,
                   SUM(f.orders_accepted) AS orders_count,
                   SUM(f.revenue) AS revenue
            FROM AtelierDWH.dw.fact_Orders f
            GROUP BY f.week_start_date
            ORDER BY week_start
            OPTION (EXPAND VIEWS)
        """,
        "mart": """
            SELECT v.week_start_date AS week_start,
                   SUM(v.orders_count) AS orders_count,
                   SUM(v.revenue) AS revenue
            FROM AtelierDWH.dw.vw_OrdersByServiceWeek v WITH (NOEXPAND)
            GROUP BY v.week_start_date
            ORDER BY week_start
        """,
    },
    "Q2_revenue_by_service": {
        "title": "Выручка и число заказов по услугам (5 услуг)",
        "oltp": """
            SELECT s.name AS service_name,
                   COUNT_BIG(*) AS orders_count,
                   SUM(o.total_cost) AS revenue
            FROM AtelierDB_Isis.dbo.[order] o
            JOIN AtelierDB_Isis.dbo.service s ON s.id_service = o.service_id
            GROUP BY s.name
            ORDER BY revenue DESC
        """,
        "dwh": """
            SELECT s.service_name,
                   SUM(f.orders_accepted) AS orders_count,
                   SUM(f.revenue) AS revenue
            FROM AtelierDWH.dw.fact_Orders f
            JOIN AtelierDWH.dw.dim_Service s ON s.service_code = f.service_code
            GROUP BY s.service_name
            ORDER BY revenue DESC
            OPTION (EXPAND VIEWS)
        """,
        "mart": """
            SELECT s.service_name,
                   SUM(v.orders_count) AS orders_count,
                   SUM(v.revenue) AS revenue
            FROM AtelierDWH.dw.vw_OrdersByServiceWeek v WITH (NOEXPAND)
            JOIN AtelierDWH.dw.dim_Service s ON s.service_code = v.service_code
            GROUP BY s.service_name
            ORDER BY revenue DESC
        """,
    },
    "Q3_status_distribution": {
        "title": "Распределение заказов по текущему статусу (5 статусов)",
        "oltp": """
            SELECT COALESCE(st.name, N'Статус не установлен') AS status_name,
                   COUNT_BIG(*) AS orders_count
            FROM AtelierDB_Isis.dbo.[order] o
            OUTER APPLY (
                SELECT TOP (1) os.status_type_id
                FROM AtelierDB_Isis.dbo.order_status os
                WHERE os.order_id = o.id_order
                ORDER BY os.change_time DESC, os.id_order_status DESC
            ) x
            LEFT JOIN AtelierDB_Isis.dbo.status_type st ON st.id_status_type = x.status_type_id
            GROUP BY COALESCE(st.name, N'Статус не установлен')
            ORDER BY status_name
        """,
        "dwh": """
            SELECT st.status_name,
                   SUM(f.orders_accepted) AS orders_count
            FROM AtelierDWH.dw.fact_Orders f
            JOIN AtelierDWH.dw.dim_Status st ON st.status_code = f.status_code
            GROUP BY st.status_name
            ORDER BY status_name
            OPTION (EXPAND VIEWS)
        """,
        "mart": """
            SELECT st.status_name,
                   SUM(v.orders_count) AS orders_count
            FROM AtelierDWH.dw.vw_OrdersByStatus v WITH (NOEXPAND)
            JOIN AtelierDWH.dw.dim_Status st ON st.status_code = v.status_code
            GROUP BY st.status_name
            ORDER BY status_name
        """,
    },
    "Q4_executor_efficiency": {
        "title": "Эффективность исполнителей: получено / завершено / провалено (3000 исполнителей)",
        "oltp": """
            SELECT t.executor_id,
                   COUNT_BIG(*) AS tasks_received,
                   SUM(CASE WHEN t.task_status_id = 3 THEN 1 ELSE 0 END) AS tasks_completed,
                   SUM(CASE WHEN t.task_status_id = 5 THEN 1 ELSE 0 END) AS tasks_failed
            FROM AtelierDB_Isis.dbo.task t
            GROUP BY t.executor_id
            ORDER BY t.executor_id
        """,
        "dwh": """
            SELECT CAST(REPLACE(f.employee_code, N'EXE-', N'') AS INT) AS executor_id,
                   SUM(f.tasks_received) AS tasks_received,
                   SUM(f.tasks_completed) AS tasks_completed,
                   SUM(f.tasks_failed) AS tasks_failed
            FROM AtelierDWH.dw.fact_Tasks f
            GROUP BY f.employee_code
            ORDER BY executor_id
            OPTION (EXPAND VIEWS)
        """,
        "mart": """
            SELECT CAST(REPLACE(v.employee_code, N'EXE-', N'') AS INT) AS executor_id,
                   v.tasks_received, v.tasks_completed, v.tasks_failed
            FROM AtelierDWH.dw.vw_TasksByExecutor v WITH (NOEXPAND)
            ORDER BY executor_id
        """,
    },
    "Q5_rating_by_service": {
        "title": "Средний рейтинг и число отзывов по услугам (5 услуг)",
        "oltp": """
            SELECT o.service_id,
                   COUNT_BIG(*) AS reviews_count,
                   CAST(AVG(CAST(r.evaluation AS DECIMAL(6,4))) AS DECIMAL(6,2)) AS avg_rating
            FROM AtelierDB_Isis.dbo.review r
            JOIN AtelierDB_Isis.dbo.[order] o ON o.id_order = r.order_id
            GROUP BY o.service_id
            ORDER BY o.service_id
        """,
        "dwh": """
            SELECT CAST(REPLACE(f.service_code, N'SRV-', N'') AS INT) AS service_id,
                   SUM(f.reviews_count) AS reviews_count,
                   CAST(SUM(f.evaluation_sum) * 1.0 / NULLIF(SUM(f.reviews_count), 0) AS DECIMAL(6,2)) AS avg_rating
            FROM AtelierDWH.dw.fact_Reviews f
            GROUP BY f.service_code
            ORDER BY service_id
            OPTION (EXPAND VIEWS)
        """,
        "mart": """
            SELECT CAST(REPLACE(v.service_code, N'SRV-', N'') AS INT) AS service_id,
                   SUM(v.reviews_count) AS reviews_count,
                   CAST(SUM(v.evaluation_sum) * 1.0 / NULLIF(SUM(v.reviews_count), 0) AS DECIMAL(6,2)) AS avg_rating
            FROM AtelierDWH.dw.vw_ReviewsByServiceWeek v WITH (NOEXPAND)
            GROUP BY v.service_code
            ORDER BY service_id
        """,
    },
    "Q6_monthly_revenue": {
        "title": "Месячная динамика выручки (7 месяцев)",
        "oltp": """
            SELECT FORMAT(DATEADD(DAY, 1 - DATEPART(WEEKDAY, o.order_date_only), o.order_date_only), 'yyyy-MM') AS month,
                   COUNT_BIG(*) AS orders_count,
                   SUM(o.total_cost) AS revenue
            FROM AtelierDB_Isis.dbo.[order] o
            WHERE o.order_date_only IS NOT NULL
            GROUP BY FORMAT(DATEADD(DAY, 1 - DATEPART(WEEKDAY, o.order_date_only), o.order_date_only), 'yyyy-MM')
            ORDER BY month
        """,
        "dwh": """
            SELECT FORMAT(d.full_date, 'yyyy-MM') AS month,
                   SUM(f.orders_accepted) AS orders_count,
                   SUM(f.revenue) AS revenue
            FROM AtelierDWH.dw.fact_Orders f
            JOIN AtelierDWH.dw.dim_Date d ON d.full_date = f.week_start_date
            GROUP BY FORMAT(d.full_date, 'yyyy-MM')
            ORDER BY month
            OPTION (EXPAND VIEWS)
        """,
        "mart": """
            SELECT FORMAT(m.month_start, 'yyyy-MM') AS month,
                   SUM(m.orders_count) AS orders_count,
                   SUM(m.revenue) AS revenue
            FROM AtelierDWH.mart.dm_ServiceMonthly m
            GROUP BY FORMAT(m.month_start, 'yyyy-MM')
            ORDER BY month
        """,
    },
    "Q7_kpi_summary": {
        "title": "Сводные KPI: заказы, выручка, средний чек (1 строка)",
        "oltp": """
            SELECT COUNT_BIG(*) AS orders_count,
                   SUM(o.total_cost) AS revenue,
                   CAST(AVG(o.total_cost) AS DECIMAL(14,2)) AS avg_check
            FROM AtelierDB_Isis.dbo.[order] o
        """,
        "dwh": """
            SELECT SUM(f.orders_accepted) AS orders_count,
                   SUM(f.revenue) AS revenue,
                   CAST(SUM(f.revenue) / NULLIF(SUM(f.orders_accepted), 0) AS DECIMAL(14,2)) AS avg_check
            FROM AtelierDWH.dw.fact_Orders f
            OPTION (EXPAND VIEWS)
        """,
        "mart": """
            SELECT SUM(v.orders_count) AS orders_count,
                   SUM(v.revenue) AS revenue,
                   CAST(SUM(v.revenue) / NULLIF(SUM(v.orders_count), 0) AS DECIMAL(14,2)) AS avg_check
            FROM AtelierDWH.dw.vw_OrdersByServiceWeek v WITH (NOEXPAND)
        """,
    },
}

TIER_LABEL = {"oltp": "OLTP (ОБД)", "dwh": "DWH (базовые факты)", "mart": "DWH (индекс. представление / витрина)"}


def connect():
    return pyodbc.connect(CONN_STR, autocommit=True)


def canonical(rows):
    """Нормализация результата для сравнения уровней."""
    out = []
    for r in rows:
        vals = []
        for v in r:
            if isinstance(v, Decimal):
                vals.append(round(float(v), 2))
            elif isinstance(v, float):
                vals.append(round(v, 2))
            elif isinstance(v, (date, datetime)):
                vals.append(v.strftime("%Y-%m-%d"))
            else:
                vals.append(v)
        out.append(tuple(vals))
    return out


NUM_RE = re.compile(r"логических операций чтения\s+(\d+)")
CPU_RE = re.compile(r"Время ЦП\s*=\s*(\d+)\s*мс,\s*затраченное время\s*=\s*(\d+)\s*мс")


def parse_io(messages):
    reads = None
    for msg in messages or []:
        text = str(msg[1]) if isinstance(msg, (tuple, list)) and len(msg) > 1 else str(msg)
        if "логических операций чтения" in text or "logical reads" in text:
            found = NUM_RE.findall(text)
            if not found:
                found = re.findall(r"logical reads\s+(\d+)", text)
            if found:
                reads = (reads or 0) + sum(int(x) for x in found)
    return reads


def run_once(cur, sql, drop_cache=False):
    if drop_cache:
        cur.execute("DBCC DROPCLEANBUFFERS WITH NO_INFOMSGS")
    cur.execute("SET STATISTICS IO ON")
    t0 = time.perf_counter()
    cur.execute(sql)
    rows = cur.fetchall()
    elapsed_ms = (time.perf_counter() - t0) * 1000.0
    messages = []
    try:
        messages.extend(list(cur.messages or []))
        cur.messages.clear()
    except Exception:
        pass
    # сообщения STATISTICS IO приходят на следующих результатах (nextset)
    try:
        while cur.nextset():
            try:
                messages.extend(list(cur.messages or []))
                cur.messages.clear()
            except Exception:
                pass
        try:
            messages.extend(list(cur.messages or []))
            cur.messages.clear()
        except Exception:
            pass
    except pyodbc.Error:
        pass
    cur.execute("SET STATISTICS IO OFF")
    reads = parse_io(messages)
    return rows, elapsed_ms, reads


def p95(values):
    s = sorted(values)
    if not s:
        return float("nan")
    k = max(0, math.ceil(0.95 * len(s)) - 1)
    return s[k]


def main():
    cn = connect()
    cur = cn.cursor()
    cur.execute("SET DATEFIRST 1")
    cur.execute("SET NOCOUNT ON")

    server_info = {}
    cur.execute("SELECT CAST(SERVERPROPERTY('ProductVersion') AS VARCHAR(50)), CAST(SERVERPROPERTY('Edition') AS VARCHAR(100)), @@VERSION")
    row = cur.fetchone()
    server_info["product_version"] = row[0]
    server_info["edition"] = row[1]
    server_info["version_string"] = str(row[2]).split("\n")[0].strip()
    cur.execute("SELECT cpu_count, physical_memory_kb/1024 FROM sys.dm_os_sys_info")
    r = cur.fetchone()
    server_info["cpu_count"] = int(r[0])
    server_info["memory_mb"] = int(r[1])
    cur.execute("SELECT name, SUM(size)*8/1024 FROM sys.master_files WHERE database_id IN (DB_ID('AtelierDB_Isis'), DB_ID('AtelierDWH')) GROUP BY name")
    server_info["db_sizes_mb"] = {k: int(v) for k, v in cur.fetchall()}
    print("Server:", server_info)

    raw_records = []
    equality_report = {}
    warm = {}
    cold = {}

    for qid, q in QUERIES.items():
        print("\n===", qid, "-", q["title"])
        tier_results = {}
        for tier in ("oltp", "dwh", "mart"):
            sql = q[tier]
            # прогреваем план и буферный кэш
            for _ in range(WARMUP_RUNS):
                run_once(cur, sql)
            # проверка результата
            rows, _, _ = run_once(cur, sql)
            tier_results[tier] = canonical(rows)
            # горячие прогоны
            times, reads_list = [], []
            for i in range(WARM_RUNS):
                _, ms, reads = run_once(cur, sql)
                times.append(ms)
                if reads is not None:
                    reads_list.append(reads)
                raw_records.append(dict(query_id=qid, query_title=q["title"], tier=TIER_LABEL[tier], tier_key=tier,
                                        mode="warm", run_no=i + 1, elapsed_ms=round(ms, 3), logical_reads=reads))
            warm[(qid, tier)] = (statistics.median(times), p95(times), min(times), statistics.mean(times),
                                 statistics.median(reads_list) if reads_list else None, len(rows))
            # холодные прогоны
            cold_times, cold_reads = [], []
            for i in range(COLD_RUNS):
                try:
                    _, ms, reads = run_once(cur, sql, drop_cache=True)
                except pyodbc.Error as e:
                    print("  cold run skipped:", e)
                    break
                cold_times.append(ms)
                if reads is not None:
                    cold_reads.append(reads)
                raw_records.append(dict(query_id=qid, query_title=q["title"], tier=TIER_LABEL[tier], tier_key=tier,
                                        mode="cold", run_no=i + 1, elapsed_ms=round(ms, 3), logical_reads=reads))
            if cold_times:
                cold[(qid, tier)] = (statistics.median(cold_times), statistics.median(cold_reads) if cold_reads else None)
            med, p, mn, mean, lr, nrows = warm[(qid, tier)]
            cmed = statistics.median(cold_times) if cold_times else float("nan")
            print(f"  {tier:4s}: warm median={med:9.3f} ms  p95={p:9.3f}  min={mn:9.3f}  reads={lr}  rows={nrows}  cold median={cmed:9.3f} ms")

        same_od = tier_results["oltp"] == tier_results["dwh"]
        same_dm = tier_results["dwh"] == tier_results["mart"]
        equality_report[qid] = {"oltp_equals_dwh": same_od, "dwh_equals_mart": same_dm,
                                "rows": {k: len(v) for k, v in tier_results.items()}}
        print("  equality: OLTP==DWH:", same_od, "| DWH==IndexedView/Mart:", same_dm)
        if not same_od:
            print("   OLTP:", tier_results["oltp"][:3])
            print("   DWH :", tier_results["dwh"][:3])

    raw = pd.DataFrame(raw_records)
    raw.to_csv(os.path.join(OUT_DIR, "benchmark_raw.csv"), index=False, encoding="utf-8-sig")

    summary_rows = []
    for qid, q in QUERIES.items():
        oltp_med = warm[(qid, "oltp")][0]
        oltp_cold = cold[(qid, "oltp")][0]
        for tier in ("oltp", "dwh", "mart"):
            med, p, mn, mean, lr, nrows = warm[(qid, tier)]
            cmed, clr = cold[(qid, tier)]
            summary_rows.append(dict(
                query_id=qid, query_title=q["title"], tier_key=tier, tier=TIER_LABEL[tier], rows_returned=nrows,
                warm_median_ms=round(med, 3), warm_p95_ms=round(p, 3), warm_min_ms=round(mn, 3), warm_mean_ms=round(mean, 3),
                warm_logical_reads=lr, cold_median_ms=round(cmed, 3), cold_logical_reads=clr,
                speedup_warm_vs_oltp=round(oltp_med / med, 2) if med > 0 else None,
                speedup_cold_vs_oltp=round(oltp_cold / cmed, 2) if cmed and cmed > 0 else None,
                runs_warm=WARM_RUNS, runs_cold=COLD_RUNS,
            ))
    summary = pd.DataFrame(summary_rows)
    summary.to_csv(os.path.join(OUT_DIR, "benchmark_summary.csv"), index=False, encoding="utf-8-sig")

    # ETL-история
    cur.execute("""
        SELECT batch_id, mode, reload_days, started_at, finished_at, status,
               DATEDIFF(MILLISECOND, started_at, finished_at) AS duration_ms, note
        FROM etl.Batch WHERE status = 'OK' ORDER BY batch_id
    """)
    etl_batches = [dict(zip([c[0] for c in cur.description], [str(v) if isinstance(v, (datetime,)) else v for v in row])) for row in cur.fetchall()]
    with open(os.path.join(OUT_DIR, "benchmark_meta.json"), "w", encoding="utf-8") as f:
        json.dump({"server": server_info, "warm_runs": WARM_RUNS, "cold_runs": COLD_RUNS,
                   "equality": equality_report, "etl_batches": etl_batches}, f, ensure_ascii=False, indent=2, default=str)
    cn.close()

    print("\n SUMMARY (warm median, ms) ")
    piv = summary.pivot(index="query_id", columns="tier_key", values="warm_median_ms").loc[list(QUERIES.keys())]
    print(piv.to_string())
    print("\n SPEEDUP vs OLTP (warm) ")
    piv2 = summary.pivot(index="query_id", columns="tier_key", values="speedup_warm_vs_oltp").loc[list(QUERIES.keys())]
    print(piv2.to_string())
    print("\nSaved to", OUT_DIR)
    print("\nSaved to", OUT_DIR)


if __name__ == "__main__":
    main()
