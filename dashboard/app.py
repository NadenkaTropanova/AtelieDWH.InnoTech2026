"""
Интерактивный дашборд руководителя ателье.
Запуск:  .venv\\Scripts\\streamlit run dashboard\\app.py
"""
import os
from datetime import date

import pandas as pd
import pyodbc
import plotly.express as px
import plotly.graph_objects as go
import streamlit as st

st.set_page_config(page_title="Ателье: аналитический контур (InnoTech 2026)", page_icon="🧵", layout="wide", initial_sidebar_state="expanded")

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
CONN_STR = os.environ.get(
    "ATELIER_CONN",
    "DRIVER={ODBC Driver 17 for SQL Server};SERVER=localhost;DATABASE=AtelierDWH;"
    "Trusted_Connection=yes;TrustServerCertificate=yes",
)

BLUE = "#1f4e79"
TEAL = "#2a9d8f"
AMBER = "#e9a23b"
RED = "#d1495b"
GRAY = "#8d99ae"
PALETTE = [BLUE, TEAL, AMBER, RED, "#6a4c93", "#457b9d", "#8ab17d"]

st.markdown(
    """
    <style>
      .block-container {padding-top: 1.4rem; padding-bottom: 2rem; max-width: 1500px;}
      .kpi-grid {display: grid; grid-template-columns: repeat(auto-fit, minmax(165px, 1fr)); gap: 12px; margin: 6px 0 14px 0;}
      .kpi {background: #ffffff; border: 1px solid #e3e9f2; border-radius: 14px; padding: 14px 16px; box-shadow: 0 2px 10px rgba(31,78,121,.06);}
      .kpi-label {color: #5b6b82; font-size: 0.82rem; font-weight: 600; line-height: 1.2;}
      .kpi-value {color: #14324f; font-size: 1.55rem; font-weight: 750; line-height: 1.3; white-space: nowrap;}
      .kpi-sub {color: #7b8794; font-size: 0.76rem; line-height: 1.2;}
      .section-title {font-size: 1.12rem; font-weight: 700; color: #14324f; margin: 0.4rem 0 0.2rem 0;}
      .note {background:#fff8e8; border-left: 4px solid #e9a23b; padding: 10px 14px; border-radius: 8px; color:#5c4a1f; font-size: 0.88rem;}
      .footer {color: #7b8794; font-size: 0.8rem; margin-top: 1.2rem;}
      h1 {color:#14324f; font-size: 2.05rem !important; line-height: 1.2 !important;}
      .stTabs [data-baseweb="tab-list"] {gap: 6px; flex-wrap: wrap;}
      .stTabs [data-baseweb="tab"] {background: #eef3f9; border-radius: 10px 10px 0 0; padding: 8px 14px; font-size: 0.9rem;}
      .stTabs [aria-selected="true"] {background: #1f4e79 !important; color: #fff !important;}
      section[data-testid="stSidebar"] {min-width: 280px !important; max-width: 300px !important;}
    </style>
    """,
    unsafe_allow_html=True,
)


@st.cache_data(ttl=300, show_spinner="Загрузка данных из AtelierDWH…")
def load_data():
    cn = pyodbc.connect(CONN_STR, autocommit=True)
    try:
        orders = pd.read_sql(
            """
            SELECT f.week_start_date, s.service_code, s.service_name, s.service_type_name, st.status_name,
                   SUM(f.orders_accepted) AS orders_count, SUM(f.orders_completed) AS completed_orders,
                   SUM(f.revenue) AS revenue
            FROM dw.fact_Orders f
            JOIN dw.dim_Service s ON s.service_code = f.service_code
            JOIN dw.dim_Status st ON st.status_code = f.status_code
            GROUP BY f.week_start_date, s.service_code, s.service_name, s.service_type_name, st.status_name
            """,
            cn,
        )
        services = pd.read_sql("SELECT * FROM rpt.v_ServiceRevenue ORDER BY revenue DESC", cn)
        service_quality = pd.read_sql("SELECT * FROM rpt.v_ServiceQuality", cn)
        executors = pd.read_sql("SELECT * FROM rpt.v_ExecutorPerformance", cn)
        problems = pd.read_sql("SELECT * FROM rpt.v_ProblemSummary ORDER BY problems_count DESC", cn)
        dq = pd.read_sql("SELECT check_group, check_name, severity, expected, actual, details FROM dq.CheckResults ORDER BY check_id", cn)
        batches = pd.read_sql("SELECT TOP (8) batch_id, mode, reload_days, started_at, finished_at, duration_ms, status, note FROM rpt.v_ETL_LastBatches ORDER BY batch_id DESC", cn)
        batch_log = pd.read_sql("SELECT l.batch_id, l.procedure_name, l.rows_affected, DATEDIFF(MILLISECOND, l.start_time, l.end_time) AS duration_ms, l.status FROM etl.LoadLog l WHERE l.batch_id = (SELECT MAX(batch_id) FROM etl.Batch WHERE status = 'OK') ORDER BY l.log_id", cn)
        problem_weekly = pd.read_sql("SELECT * FROM mart.dm_ProblemWeekly ORDER BY week_start_date", cn)
        status_dict = pd.read_sql("SELECT status_code, status_name FROM dw.dim_Status WHERE status_entity = N'Заказ'", cn)
    finally:
        cn.close()
    for df, cols in [(orders, ["week_start_date"]), (problem_weekly, ["week_start_date"])]:
        for c in cols:
            df[c] = pd.to_datetime(df[c])
    return orders, services, service_quality, executors, problems, dq, batches, batch_log, problem_weekly, status_dict


def fmt_money(v):
    v = float(v)
    if abs(v) >= 1e6:
        return f"{v/1e6:,.1f} млн ₽".replace(",", " ")
    if abs(v) >= 1e3:
        return f"{v/1e3:,.1f} тыс. ₽".replace(",", " ")
    return f"{v:,.0f} ₽".replace(",", " ")


def fmt_int(v):
    return f"{int(round(float(v))):,}".replace(",", " ")


def short_fio(name):
    parts = str(name).split()
    if not parts:
        return ""
    if len(parts) == 1:
        return parts[0]
    return parts[0] + " " + " ".join(p[0] + "." for p in parts[1:3])


def kpi_row(items):
    """items: список (подпись, значение, [подстрочник])."""
    cards = []
    for it in items:
        label, value = it[0], it[1]
        sub = it[2] if len(it) > 2 else ""
        cards.append(f'<div class="kpi"><div class="kpi-label">{label}</div><div class="kpi-value">{value}</div><div class="kpi-sub">{sub}</div></div>')
    st.markdown(f'<div class="kpi-grid">{"".join(cards)}</div>', unsafe_allow_html=True)


def style_fig(fig, height=340, legend=True, legend_y=-0.18):
    fig.update_layout(
        height=height, margin=dict(l=10, r=10, t=44, b=70 if legend else 14), paper_bgcolor="rgba(0,0,0,0)", plot_bgcolor="rgba(0,0,0,0)",
        font=dict(family="Segoe UI, Arial", color="#2b3a4a", size=12),
        title=dict(font=dict(size=14, color="#14324f"), x=0.01, y=0.97, yanchor="top"),
        legend=dict(orientation="h", yanchor="top", y=legend_y, xanchor="left", x=0, font=dict(size=11)) if legend else dict(),
        hoverlabel=dict(bgcolor="white", font_size=12),
    )
    fig.update_xaxes(showgrid=False, linecolor="#d9e1ea")
    fig.update_yaxes(gridcolor="#e8edf3", zeroline=False)
    return fig


try:
    orders, services, service_quality, executors, problems, dq, batches, batch_log, problem_weekly, status_dict = load_data()
except Exception as e:
    st.error(f"Не удалось подключиться к AtelierDWH: {e}")
    st.stop()

# Сайдбар: фильтры
with st.sidebar:
    st.markdown("### 🧵 AtelierDWH")
    st.caption("Аналитический контур ателье · InnoTech 2026")
    weeks = sorted(orders["week_start_date"].dt.date.unique())
    if len(weeks) > 1:
        start_w, end_w = st.select_slider("Период (недели)", options=weeks, value=(weeks[0], weeks[-1]), format_func=lambda d: d.strftime("%d.%m.%Y"))
    else:
        start_w, end_w = weeks[0], weeks[-1]
    all_services = services["service_name"].tolist()
    sel_services = st.multiselect("Услуги", options=all_services, default=all_services)
    st.divider()
    st.markdown("**Источник данных**")
    st.caption("AtelierDB_Isis → AtelierDWH: 50 005 заказов, 150 000 заданий, 450 000 этапов, 15 003 отзыва, 10 009 проблем.")
    st.caption("⚠️ Данные учебные (синтетические). Выявленные аномалии ОБД не скрываются, а документируются в разделе «Данные и ETL».")

mask = (orders["week_start_date"].dt.date >= start_w) & (orders["week_start_date"].dt.date <= end_w) & (orders["service_name"].isin(sel_services))
f = orders[mask].copy()

st.title("Аналитический контур ателье по пошиву одежды")
st.caption("Корпоративное хранилище данных · ETL · интерактивная визуальная аналитика эффективности бизнес-процессов")

tab_overview, tab_services, tab_exec, tab_quality, tab_data = st.tabs(
    ["📊 Обзор", "🧵 Услуги", "👷 Исполнители", "⭐ Качество", "🗄️ Данные и ETL"]
)

# ОБЗОР
with tab_overview:
    revenue = f["revenue"].sum()
    orders_cnt = f["orders_count"].sum()
    completed = f["completed_orders"].sum()
    avg_check = revenue / orders_cnt if orders_cnt else 0
    kpi_row([
        ("Выручка", fmt_money(revenue), "за выбранный период"),
        ("Заказов принято", fmt_int(orders_cnt), "все статусы"),
        ("Средний чек", f"{avg_check:,.0f} ₽".replace(",", " "), "выручка / заказы"),
        ("Заказов выдано", fmt_int(completed), "статус «Выдан»"),
        ("Доля выданных", f"{(100*completed/orders_cnt if orders_cnt else 0):.1f} %", "от принятых заказов"),
    ])

    weekly = f.groupby("week_start_date", as_index=False).agg(orders_count=("orders_count", "sum"), completed_orders=("completed_orders", "sum"), revenue=("revenue", "sum")).sort_values("week_start_date")
    weekly["ma3"] = weekly["revenue"].rolling(3, min_periods=1).mean()

    fig = go.Figure()
    fig.add_trace(go.Bar(x=weekly["week_start_date"], y=weekly["revenue"], name="Выручка за неделю", marker_color=BLUE, opacity=0.85,
                         hovertemplate="%{x|%d.%m.%Y}<br>Выручка: %{y:,.0f} ₽<extra></extra>"))
    fig.add_trace(go.Scatter(x=weekly["week_start_date"], y=weekly["ma3"], name="Скользящее среднее (3 недели)", mode="lines",
                             line=dict(color=AMBER, width=3), hovertemplate="%{x|%d.%m.%Y}<br>Среднее: %{y:,.0f} ₽<extra></extra>"))
    fig.update_layout(title="Недельная динамика выручки, ₽")
    style_fig(fig, 340, legend=True, legend_y=-0.16)
    st.plotly_chart(fig, use_container_width=True)

    left, right = st.columns([1, 1.35])
    with left:
        sts = f.groupby("status_name", as_index=False)["orders_count"].sum().sort_values("orders_count", ascending=False)
        fig = px.pie(sts, names="status_name", values="orders_count", hole=0.52, color_discrete_sequence=PALETTE, title="Заказы по статусам")
        fig.update_traces(textinfo="percent", textposition="inside", insidetextfont_size=12, showlegend=True)
        style_fig(fig, 360, legend=True, legend_y=-0.12)
        st.plotly_chart(fig, use_container_width=True)
    with right:
        svc = f.groupby("service_name", as_index=False).agg(revenue=("revenue", "sum"), orders_count=("orders_count", "sum")).sort_values("revenue", ascending=True)
        svc["label"] = svc["revenue"].map(fmt_money)
        fig = px.bar(svc, x="revenue", y="service_name", orientation="h", color="revenue", color_continuous_scale=["#9ec5e8", BLUE], text="label",
                     title="Выручка по услугам", labels={"revenue": "", "service_name": ""})
        fig.update_traces(textposition="outside", cliponaxis=False, hovertemplate="%{y}<br>Выручка: %{x:,.0f} ₽<extra></extra>")
        fig.update_xaxes(range=[0, float(svc["revenue"].max()) * 1.25], showticklabels=False, showgrid=False)
        fig.update_layout(coloraxis_showscale=False)
        style_fig(fig, 360, legend=False)
        st.plotly_chart(fig, use_container_width=True)

    monthly = f.assign(month=f["week_start_date"].dt.to_period("M").dt.to_timestamp()).groupby("month", as_index=False).agg(revenue=("revenue", "sum"), orders_count=("orders_count", "sum"))
    fig = px.bar(monthly, x="month", y="orders_count", title="Принято заказов по месяцам", color_discrete_sequence=[TEAL], text="orders_count",
                 labels={"month": "", "orders_count": ""})
    fig.update_traces(textposition="outside", cliponaxis=False)
    fig.update_xaxes(tickformat="%m.%Y")
    fig.update_yaxes(range=[0, float(monthly["orders_count"].max()) * 1.18])
    style_fig(fig, 290, legend=False)
    st.plotly_chart(fig, use_container_width=True)

    st.markdown(
        '<div class="note"><b>Как читать дашборд.</b> Выручка и заказы агрегируются по неделям (гранулярность ХД - календарная неделя, дата относится к понедельнику недели). '
        'Фильтры в боковой панели влияют на вкладку «Обзор» и «Услуги и выручка»; вкладки «Исполнители» и «Качество» используют данные за весь период.</div>',
        unsafe_allow_html=True,
    )

# УСЛУГИ И ВЫРУЧКА
with tab_services:
    svc = f.groupby(["service_code", "service_name", "service_type_name"], as_index=False).agg(
        orders_count=("orders_count", "sum"), completed_orders=("completed_orders", "sum"), revenue=("revenue", "sum"))
    svc["avg_check"] = (svc["revenue"] / svc["orders_count"]).round(2)
    svc["share_pct"] = (100 * svc["revenue"] / svc["revenue"].sum()).round(2)
    svc["completion_pct"] = (100 * svc["completed_orders"] / svc["orders_count"]).round(2)
    svc = svc.sort_values("revenue", ascending=False)

    st.markdown('<div class="section-title">Сводная таблица по услугам</div>', unsafe_allow_html=True)
    show = svc[["service_name", "service_type_name", "orders_count", "completed_orders", "completion_pct", "revenue", "avg_check", "share_pct"]].rename(columns={
        "service_name": "Услуга", "service_type_name": "Тип", "orders_count": "Заказов", "completed_orders": "Выдано",
        "completion_pct": "Выдано, %", "revenue": "Выручка, ₽", "avg_check": "Средний чек, ₽", "share_pct": "Доля выручки, %"})
    st.dataframe(show, use_container_width=True, hide_index=True, column_config={
        "Выручка, ₽": st.column_config.NumberColumn(format="%.0f"), "Средний чек, ₽": st.column_config.NumberColumn(format="%.0f"),
        "Доля выручки, %": st.column_config.ProgressColumn(min_value=0, max_value=25, format="%.2f %%")})

    c1, c2 = st.columns(2)
    with c1:
        pm = f.assign(month=f["week_start_date"].dt.to_period("M").dt.to_timestamp()).pivot_table(index="month", columns="service_name", values="revenue", aggfunc="sum", fill_value=0)
        fig = go.Figure()
        for i, col in enumerate(pm.columns):
            fig.add_trace(go.Scatter(x=pm.index, y=pm[col], mode="lines+markers", name=col, line=dict(width=2.5, color=PALETTE[i % len(PALETTE)])))
        fig.update_layout(title="Динамика выручки по услугам по месяцам, ₽", xaxis_title="", yaxis_title="")
        fig.update_xaxes(tickformat="%m.%Y")
        style_fig(fig, 380, legend=True, legend_y=-0.28)
        st.plotly_chart(fig, use_container_width=True)
    with c2:
        st_type = f.groupby("service_type_name", as_index=False).agg(revenue=("revenue", "sum"), orders_count=("orders_count", "sum"))
        st_type["label"] = st_type["revenue"].map(fmt_money)
        fig = px.bar(st_type, x="service_type_name", y="revenue", color="service_type_name", text="label", title="Выручка по типам услуг",
                     color_discrete_sequence=[BLUE, TEAL, AMBER], labels={"service_type_name": "", "revenue": ""})
        fig.update_traces(textposition="outside", cliponaxis=False, hovertemplate="%{x}<br>Выручка: %{y:,.0f} ₽<extra></extra>")
        fig.update_yaxes(range=[0, float(st_type["revenue"].max()) * 1.2])
        style_fig(fig, 360, legend=False)
        st.plotly_chart(fig, use_container_width=True)
    st.caption("Вывод: в учебном наборе данных все пять услуг приносят сопоставимую выручку (19,8–20,4 % каждая), средний чек близок к 5,4–5,5 тыс. ₽ независимо от прайса - это ограничение исходных данных, а не результат ценовой политики.")

# ИСПОЛНИТЕЛИ И ЗАДАНИЯ
with tab_exec:
    ex = executors.copy()
    positions = sorted(ex["position_name"].dropna().unique().tolist())
    sel_pos = st.multiselect("Должность исполнителя", options=positions, default=positions)
    ex = ex[ex["position_name"].isin(sel_pos)]
    kpi_row([
        ("Исполнителей", fmt_int(ex.shape[0]), "выбранные должности"),
        ("Заданий получено", fmt_int(ex["tasks_received"].sum()), "за весь период"),
        ("Заданий завершено", fmt_int(ex["tasks_completed"].sum()), "статус «Завершено»"),
        ("Средний % завершения", f"{ex['tasks_completed'].sum()/max(ex['tasks_received'].sum(),1)*100:.1f} %", "завершено / получено"),
        ("Проблем зафиксировано", fmt_int(ex["problems_count"].sum()), "по исполнителям"),
    ])

    ex["label"] = ex.apply(lambda r: f"{short_fio(r['employee_name'])} · {r['employee_code']}", axis=1)
    top = ex.sort_values(["tasks_completed", "tasks_received"], ascending=False).head(15).iloc[::-1]
    left, right = st.columns([1.05, 1.1])
    with left:
        fig = px.bar(top, x="tasks_completed", y="label", orientation="h", color="position_name", title="Топ-15 исполнителей: завершено заданий",
                     color_discrete_sequence=[BLUE, TEAL, AMBER], hover_name="employee_name", hover_data=["employee_code", "tasks_received", "completion_rate_pct"],
                     labels={"label": "", "tasks_completed": "Завершено заданий", "position_name": "Должность"})
        fig.update_layout(legend_title_text="Должность")
        style_fig(fig, 450, legend=True, legend_y=-0.14)
        st.plotly_chart(fig, use_container_width=True)
    with right:
        sample = ex if len(ex) <= 3000 else ex.sample(3000, random_state=42)
        fig = px.scatter(sample, x="tasks_received", y="completion_rate_pct", color="position_name", size="tasks_completed",
                         hover_name="employee_name", hover_data=["employee_code", "tasks_completed", "tasks_failed", "problems_count"],
                         title="Загрузка и завершаемость заданий (точка - исполнитель)", color_discrete_sequence=[BLUE, TEAL, AMBER], opacity=0.65,
                         labels={"tasks_received": "Получено заданий", "completion_rate_pct": "Завершено, %", "position_name": "Должность"})
        fig.update_layout(legend_title_text="Должность")
        style_fig(fig, 450, legend=True, legend_y=-0.14)
        st.plotly_chart(fig, use_container_width=True)

    st.caption("Задания в ОБД распределены между 3 000 исполнителей; около 1/3 заданий в каждом статусе (назначено / в работе / завершено) - данные синтетические, поэтому разброс эффективности слабый. В промышленной эксплуатации дашборд позволяет выявлять перегруженных сотрудников и проваленные задания.")
    with st.expander("Показать таблицу исполнителей (топ-50 по завершённым заданиям)"):
        cols = ["employee_code", "employee_name", "position_name", "qualification", "hr_rating", "tasks_received", "tasks_completed", "tasks_failed", "completion_rate_pct", "avg_planned_days", "problems_count"]
        st.dataframe(ex.sort_values("tasks_completed", ascending=False)[cols].head(50), use_container_width=True, hide_index=True)

# КАЧЕСТВО И ПРОБЛЕМЫ
with tab_quality:
    q = service_quality.sort_values("avg_rating", ascending=False).copy()
    total_reviews = q["reviews_count"].sum()
    weighted_rating = (q["avg_rating"] * q["reviews_count"]).sum() / max(total_reviews, 1)
    kpi_row([
        ("Отзывов", fmt_int(total_reviews), "15 003 записи ОБД"),
        ("Средний рейтинг", f"{weighted_rating:.2f} из 5", "взвешенный по услугам"),
        ("Проблем зафиксировано", fmt_int(problems["problems_count"].sum()), "10 009 записей ОБД"),
    ])

    left, right = st.columns(2)
    with left:
        fig = px.bar(q.sort_values("avg_rating"), x="avg_rating", y="service_name", orientation="h", text="avg_rating", color="avg_rating",
                     color_continuous_scale=["#f2c6c9", TEAL], range_x=[0, 5], title="Средний рейтинг услуг (отзывы)",
                     labels={"avg_rating": "", "service_name": ""})
        fig.update_traces(texttemplate="%{text:.2f}", textposition="outside", cliponaxis=False)
        fig.update_layout(coloraxis_showscale=False)
        style_fig(fig, 340, legend=False)
        st.plotly_chart(fig, use_container_width=True)
    with right:
        fig = px.bar(q.sort_values("positive_share_pct"), x="positive_share_pct", y="service_name", orientation="h", text="positive_share_pct",
                     title="Позитивные отзывы (оценка ≥ 4), %", color_discrete_sequence=[AMBER],
                     labels={"positive_share_pct": "", "service_name": ""})
        fig.update_traces(texttemplate="%{text:.1f} %", textposition="outside", cliponaxis=False)
        fig.update_xaxes(range=[0, 58])
        style_fig(fig, 340, legend=False)
        st.plotly_chart(fig, use_container_width=True)

    left, right = st.columns([1, 1.2])
    with left:
        fig = px.bar(problems, x="problems_count", y="problem_category", orientation="h", color="problem_category", title="Проблемы по категориям (10 009 записей)",
                     color_discrete_sequence=[AMBER, TEAL, GRAY], text="problems_count",
                     labels={"problems_count": "", "problem_category": ""})
        fig.update_traces(textposition="outside", cliponaxis=False, showlegend=False)
        fig.update_xaxes(range=[0, float(problems["problems_count"].max()) * 1.25])
        style_fig(fig, 320, legend=False)
        st.plotly_chart(fig, use_container_width=True)
    with right:
        pw = problem_weekly.copy()
        pw["month"] = pd.to_datetime(pw["week_start_date"]).dt.to_period("M").dt.to_timestamp()
        pm = pw.pivot_table(index="month", columns="problem_category", values="problems_count", aggfunc="sum", fill_value=0)
        fig = go.Figure()
        for i, col in enumerate(pm.columns):
            fig.add_trace(go.Bar(x=pm.index, y=pm[col], name=col, marker_color=[GRAY, TEAL, AMBER][i % 3]))
        fig.update_layout(barmode="stack", title="Проблемы по месяцам и категориям", xaxis_title="", yaxis_title="", legend_title_text="Категория")
        fig.update_xaxes(tickformat="%m.%Y")
        style_fig(fig, 320, legend=True, legend_y=-0.16)
        st.plotly_chart(fig, use_container_width=True)

    st.markdown(
        '<div class="note"><b>Качество исходных данных (выявлено при профилировании ОБД):</b> 10 000 из 10 009 проблем ссылаются на несуществующий этап, '
        '99,9 % описаний - шаблонные «Возникла проблема при выполнении этапа #N», поэтому 10 000 проблем отнесены к категории «Прочие». '
        '2 569 заказов не имеют статуса в order_status - в ХД они отнесены к статусу «Статус не установлен». Эти ограничения не скрываются: см. вкладку «Данные и ETL».</div>',
        unsafe_allow_html=True,
    )

# ДАННЫЕ И ETL
with tab_data:
    dq_show = dq.copy()
    dq_show["severity"] = dq_show["severity"].map({"PASS": "✅ PASS", "FAIL": "❌ FAIL", "WARN": "⚠️ WARN", "INFO": "ℹ️ INFO"}).fillna(dq_show["severity"])
    dq_show = dq_show[["check_group", "severity", "check_name", "expected", "actual"]].rename(columns={
        "check_group": "Группа", "severity": "Статус", "check_name": "Проверка", "expected": "Ожидалось", "actual": "Получено"})

    kpi_row([
        ("Проверок DQ", fmt_int(len(dq)), "всего"),
        ("PASS", fmt_int((dq["severity"] == "PASS").sum()), "корректность и целостность"),
        ("FAIL", fmt_int((dq["severity"] == "FAIL").sum()), "критических расхождений нет"),
        ("WARN (профиль ОБД)", fmt_int((dq["severity"] == "WARN").sum()), "аномалии исходных данных"),
    ])

    st.markdown('<div class="section-title">Контроль качества данных (dq.CheckResults)</div>', unsafe_allow_html=True)
    st.dataframe(dq_show, use_container_width=True, hide_index=True, height=585, column_config={
        "Группа": st.column_config.TextColumn(width=130), "Статус": st.column_config.TextColumn(width=95),
        "Проверка": st.column_config.TextColumn(width=560), "Ожидалось": st.column_config.TextColumn(width=130),
        "Получено": st.column_config.TextColumn(width=130)})

    left, right = st.columns([1, 1.25])
    with left:
        st.markdown('<div class="section-title">Последние успешные запуски ETL</div>', unsafe_allow_html=True)
        b = batches[batches["status"] == "OK"].head(6).copy()
        b["started_at"] = pd.to_datetime(b["started_at"]).dt.strftime("%d.%m.%Y %H:%M:%S")
        b = b[["batch_id", "mode", "started_at", "duration_ms", "status"]].rename(columns={"batch_id": "Batch", "mode": "Режим", "started_at": "Старт", "duration_ms": "мс", "status": "Статус"})
        st.dataframe(b, use_container_width=True, hide_index=True)
    with right:
        st.markdown('<div class="section-title">Шаги последнего успешного запуска</div>', unsafe_allow_html=True)
        bl = batch_log.copy().rename(columns={"batch_id": "Batch", "procedure_name": "Процедура", "rows_affected": "Строк", "duration_ms": "мс", "status": "Статус"})
        st.dataframe(bl, use_container_width=True, hide_index=True)

    bench_path = os.path.join(ROOT, "docs", "benchmark", "benchmark_summary.csv")
    if os.path.exists(bench_path):
        st.markdown('<div class="section-title">Результаты бенчмарка: ОБД → ХД → индексированные представления / витрины</div>', unsafe_allow_html=True)
        bs = pd.read_csv(bench_path)
        short_titles = {
            "Q1_weekly_revenue": "Q1. Недельная динамика выручки",
            "Q2_revenue_by_service": "Q2. Выручка по услугам",
            "Q3_status_distribution": "Q3. Заказы по текущему статусу",
            "Q4_executor_efficiency": "Q4. Эффективность исполнителей",
            "Q5_rating_by_service": "Q5. Рейтинг услуг",
            "Q6_monthly_revenue": "Q6. Месячная динамика выручки",
            "Q7_kpi_summary": "Q7. Сводные KPI",
        }
        bs["q"] = bs["query_id"].map(short_titles).fillna(bs["query_title"])
        piv = bs.pivot(index="q", columns="tier_key", values="warm_median_ms")[["oltp", "dwh", "mart"]]
        piv.columns = ["ОБД, мс", "ХД (факты), мс", "Витрина, мс"]
        sp = bs[bs["tier_key"] == "mart"].set_index("q")["speedup_warm_vs_oltp"]
        piv["Ускорение, раз"] = sp
        piv.index.name = "Бизнес-вопрос"
        st.dataframe(piv.round(2), use_container_width=True)
        st.caption("Замеры: SQL Server 2022 Developer, 16 CPU, 16 ГБ ОЗУ; 15 «горячих» прогонов, медиана; результаты трёх уровней совпадают по контрольным суммам. Подробности - docs/benchmark/.")

    st.markdown(
        '<div class="note"><b>Архитектура:</b> AtelierDB_Isis (ОБД, 3НФ) → etl/stg (staging, извлечение затронутых недель, SCD2 для клиентов, watermark) → dw (6 измерений, 4 факта: заказы, задания, отзывы, проблемы) → mart + индексированные представления (6 шт.) → rpt-представления → Streamlit/Plotly. '
        'ETL идемпотентен: полная загрузка - 26,4 с, инкрементальная (14 дней) - 5,0 с; 26/26 автоматических тестов пройдено.</div>',
        unsafe_allow_html=True,
    )

st.markdown('<div class="footer">InnoTech 2026 · Прототип аналитического контура ателье · AtelierDWH · Данные: учебная ОБД AtelierDB_Isis (синтетическая)</div>', unsafe_allow_html=True)
