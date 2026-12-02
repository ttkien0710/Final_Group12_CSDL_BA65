"""
Online Shop Management System - Reporting & Visualization Module
Requires: MySQL 8.0.16+ (online_shop_db) and Python 3.9+

Loads database credentials automatically from a local .env file (via python-dotenv)
or system environment variables:
    DB_HOST     (default: localhost)
    DB_PORT     (default: 3306)
    DB_USER     (default: root)
    DB_PASSWORD (required)
    DB_NAME     (default: online_shop_db)
"""

import argparse
from datetime import datetime
import os
import sys
from dotenv import load_dotenv
import mysql.connector
from mysql.connector import Error
import pandas as pd
import numpy as np
import matplotlib.pyplot as plt

# Load environment variables from .env in project root (if present)
PROJECT_ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
load_dotenv(os.path.join(PROJECT_ROOT, ".env"))

NAVY = "#1B365D"
TEAL = "#008080"
TEXT_DARK = "#0F172A"

OUTPUT_CHARTS_DIR = os.path.join(PROJECT_ROOT, "charts")
OUTPUT_EXPORTS_DIR = os.path.join(PROJECT_ROOT, "exports")
os.makedirs(OUTPUT_CHARTS_DIR, exist_ok=True)
os.makedirs(OUTPUT_EXPORTS_DIR, exist_ok=True)


def get_db_connection():
    """Establish a MySQL 8.0.16+ connection using environment variables."""
    db_password = os.getenv("DB_PASSWORD")
    if not db_password:
        raise EnvironmentError(
            "DB_PASSWORD environment variable is not set. "
            "Copy .env.example to .env and configure DB_PASSWORD (or export it in your shell)."
        )
    return mysql.connector.connect(
        host=os.getenv("DB_HOST", "localhost"),
        port=int(os.getenv("DB_PORT", "3306")),
        user=os.getenv("DB_USER", "root"),
        password=db_password,
        database=os.getenv("DB_NAME", "online_shop_db"),
    )


def fetch_dataframe(conn, query, params=None):
    """Execute a SQL SELECT query and return a Pandas DataFrame."""
    cursor = conn.cursor(dictionary=True)
    try:
        cursor.execute(query, params)
        rows = cursor.fetchall()
        return pd.DataFrame.from_records(rows, columns=cursor.column_names)
    finally:
        cursor.close()


def call_monthly_report_sp(conn, year, month):
    """Execute sp_monthly_sales_report(year, month) and return both result sets."""
    cursor = conn.cursor(dictionary=True)
    results = []
    try:
        cursor.callproc("sp_monthly_sales_report", [year, month])
        for result in cursor.stored_results():
            results.append(pd.DataFrame.from_records(result.fetchall(), columns=result.column_names))
        return results
    finally:
        cursor.close()


def generate_charts(df_monthly, df_cat_rev, df_top_prod, df_cust_act, df_orders_active, df_payments):
    """Render and save the five analytical PNG charts."""
    plt.rcParams["font.family"] = "DejaVu Sans"
    plt.rcParams["axes.edgecolor"] = "#CBD5E1"
    plt.rcParams["axes.linewidth"] = 0.8

    # 1. Monthly Booked Order Sales vs. Cash Payment Collections
    fig, ax1 = plt.subplots(figsize=(9.5, 5.4), dpi=300)
    fig.patch.set_facecolor("white")
    ax1.set_facecolor("white")

    x = np.arange(len(df_monthly))
    width = 0.35
    bars1 = ax1.bar(x - width / 2, df_monthly["booked_order_sales"], width,
                    label="Booked Order Sales (Excl. Cancelled)", color=NAVY, zorder=3)
    bars2 = ax1.bar(x + width / 2, df_monthly["cash_collections"], width,
                    label="Cash Payment Collections", color=TEAL, zorder=3)

    ax1.set_ylabel("Amount (USD)", fontsize=10, fontweight="bold", color=NAVY)
    ax1.set_xticks(x)
    ax1.set_xticklabels(df_monthly["month_label"], fontsize=10, fontweight="bold", color=TEXT_DARK)
    max_val = max(1, df_monthly["booked_order_sales"].max(), df_monthly["cash_collections"].max())
    ax1.set_ylim(0, max_val * 1.28)
    ax1.grid(axis="y", linestyle="--", alpha=0.45, color="#94A3B8", zorder=0)
    ax1.spines["top"].set_visible(False)

    for bar in bars1:
        h = bar.get_height()
        ax1.annotate(f"${h:,.0f}", xy=(bar.get_x() + bar.get_width() / 2, h),
                     xytext=(0, 4), textcoords="offset points", ha="center",
                     fontsize=8.5, fontweight="bold", color=NAVY)
    for bar in bars2:
        h = bar.get_height()
        ax1.annotate(f"${h:,.0f}", xy=(bar.get_x() + bar.get_width() / 2, h),
                     xytext=(0, 4), textcoords="offset points", ha="center",
                     fontsize=8.5, fontweight="bold", color=TEAL)

    ax2 = ax1.twinx()
    ax2.plot(x, df_monthly["order_count"], color="#D97706", marker="o",
             linewidth=2.3, markersize=7, label="Active Order Volume", zorder=4)
    ax2.set_ylabel("Number of Active Orders", fontsize=10, fontweight="bold", color="#D97706")
    ax2.set_ylim(0, max(1, df_monthly["order_count"].max()) * 1.45)
    ax2.spines["top"].set_visible(False)
    for idx, cnt in enumerate(df_monthly["order_count"]):
        ax2.annotate(f"{int(cnt)} orders", xy=(x[idx], cnt), xytext=(0, 8),
                     textcoords="offset points", ha="center", fontsize=8.5,
                     fontweight="bold", color="#B45309")

    lines_1, labels_1 = ax1.get_legend_handles_labels()
    lines_2, labels_2 = ax2.get_legend_handles_labels()
    ax1.legend(lines_1 + lines_2, labels_1 + labels_2, loc="upper left",
               frameon=True, facecolor="white", edgecolor="#E2E8F0", fontsize=8.8)
    period = ""
    if not df_monthly.empty:
        first, last = df_monthly["month_label"].iloc[[0, -1]]
        period = f" ({first})" if first == last else f" ({first} – {last})"
    plt.title("Monthly Booked Order Sales vs. Cash Payment Collections" + period, fontsize=12, fontweight="bold", color=NAVY, pad=14)
    plt.tight_layout()
    plt.savefig(os.path.join(OUTPUT_CHARTS_DIR, "chart1_monthly_sales_vs_collections.png"), dpi=300)
    plt.close()

    # 2. Revenue by Product Category
    fig, ax = plt.subplots(figsize=(9.0, 5.0), dpi=300)
    fig.patch.set_facecolor("white")
    df_cat_plot = df_cat_rev.sort_values("category_revenue", ascending=True)
    bars = ax.barh(df_cat_plot["category_name"], df_cat_plot["category_revenue"],
                   color=["#475569", "#2A9D8F", TEAL, NAVY][:len(df_cat_plot)], height=0.55, zorder=3)
    ax.set_xlabel("Total Revenue (USD - Excl. Cancelled Orders)", fontsize=10, fontweight="bold", color=NAVY)
    ax.set_xlim(0, max(1, df_cat_plot["category_revenue"].max()) * 1.28)
    ax.grid(axis="x", linestyle="--", alpha=0.45, color="#94A3B8", zorder=0)
    ax.spines["top"].set_visible(False)
    ax.spines["right"].set_visible(False)
    total_rev = df_cat_plot["category_revenue"].sum()
    for bar, (_, row) in zip(bars, df_cat_plot.iterrows()):
        w = bar.get_width()
        pct = (w / total_rev) * 100 if total_rev else 0
        ax.annotate(f"${w:,.2f} ({pct:.1f}% | {int(row['units_sold'])} units)",
                    xy=(w, bar.get_y() + bar.get_height() / 2), xytext=(6, 0),
                    textcoords="offset points", ha="left", va="center",
                    fontsize=8.8, fontweight="bold", color=TEXT_DARK)
    plt.title("Revenue & Units Sold by Product Category", fontsize=12, fontweight="bold", color=NAVY, pad=12)
    plt.tight_layout()
    plt.savefig(os.path.join(OUTPUT_CHARTS_DIR, "chart2_revenue_by_category.png"), dpi=300)
    plt.close()

    # 3. Top-Selling Products by Quantity
    fig, ax = plt.subplots(figsize=(9.5, 5.6), dpi=300)
    fig.patch.set_facecolor("white")
    df_top10 = df_top_prod.head(10).iloc[::-1]
    bars = ax.barh(df_top10["product_name"], df_top10["total_quantity_sold"], color=TEAL, height=0.6, zorder=3)
    ax.set_xlabel("Total Units Sold (Excl. Cancelled Orders)", fontsize=10, fontweight="bold", color=NAVY)
    ax.set_xlim(0, max(1, df_top10["total_quantity_sold"].max()) * 1.28)
    ax.grid(axis="x", linestyle="--", alpha=0.45, color="#94A3B8", zorder=0)
    ax.spines["top"].set_visible(False)
    ax.spines["right"].set_visible(False)
    for bar, (_, row) in zip(bars, df_top10.iterrows()):
        w = bar.get_width()
        ax.annotate(f"{int(w)} units (${row['total_revenue']:,.2f})",
                    xy=(w, bar.get_y() + bar.get_height() / 2), xytext=(6, 0),
                    textcoords="offset points", ha="left", va="center",
                    fontsize=8.5, fontweight="bold", color=NAVY)
    plt.title("Top 10 Best-Selling Products by Units Sold", fontsize=12, fontweight="bold", color=NAVY, pad=12)
    plt.tight_layout()
    plt.savefig(os.path.join(OUTPUT_CHARTS_DIR, "chart3_top_products.png"), dpi=300)
    plt.close()

    # 4. Most Active Customers by Total Order Value
    fig, ax = plt.subplots(figsize=(9.8, 5.4), dpi=300)
    fig.patch.set_facecolor("white")
    df_cust10 = df_cust_act.head(10).iloc[::-1]
    y_pos = np.arange(len(df_cust10))
    ax.barh(y_pos, df_cust10["total_order_value"], color=NAVY, height=0.58, label="Booked Order Value (USD)", zorder=3)
    ax.barh(y_pos, df_cust10["total_payments_received"], color=TEAL, height=0.30, label="Payments Collected (USD)", zorder=4)
    ax.set_yticks(y_pos)
    ax.set_yticklabels(df_cust10["customer_name"], fontsize=9.5, fontweight="bold", color=TEXT_DARK)
    ax.set_xlabel("Cumulative Spend & Payments (USD)", fontsize=10, fontweight="bold", color=NAVY)
    ax.set_xlim(0, max(1, df_cust10["total_order_value"].max()) * 1.38)
    ax.grid(axis="x", linestyle="--", alpha=0.45, color="#94A3B8", zorder=0)
    ax.spines["top"].set_visible(False)
    ax.spines["right"].set_visible(False)
    for idx, (_, row) in enumerate(df_cust10.iterrows()):
        val = row["total_order_value"]
        paid = row["total_payments_received"]
        n_orders = int(row["total_orders"])
        order_word = "order" if n_orders == 1 else "orders"
        # "\$" keeps Matplotlib from reading the two dollar signs as a math expression.
        ax.annotate(f"\\${val:,.2f}  ({n_orders} {order_word} | paid \\${paid:,.2f})",
                    xy=(val, idx), xytext=(6, 0), textcoords="offset points",
                    ha="left", va="center", fontsize=8.3, fontweight="bold", color=TEXT_DARK)
    ax.legend(loc="lower right", frameon=True, facecolor="white", edgecolor="#E2E8F0", fontsize=8.8)
    plt.title("Top 10 Most Active Customers by Total Order Value & Cash Collected", fontsize=12, fontweight="bold", color=NAVY, pad=12)
    plt.tight_layout()
    plt.savefig(os.path.join(OUTPUT_CHARTS_DIR, "chart4_active_customers.png"), dpi=300)
    plt.close()

    # 5. Payment Status & Payment Method Distribution
    fig, (axL, axR) = plt.subplots(1, 2, figsize=(10.5, 4.8), dpi=300)
    fig.patch.set_facecolor("white")
    status_counts = df_orders_active["payment_status"].value_counts().reindex(["Paid", "Partial", "Unpaid"]).fillna(0)
    bars_s = axL.bar(status_counts.index, status_counts.values, color=[TEAL, "#F59E0B", "#DC2626"], width=0.5, zorder=3)
    axL.set_title("Active Orders by Payment Status", fontsize=11, fontweight="bold", color=NAVY, pad=10)
    axL.set_ylabel("Number of Orders", fontsize=9.5, fontweight="bold", color=NAVY)
    axL.set_ylim(0, max(1, status_counts.max()) * 1.25)
    axL.grid(axis="y", linestyle="--", alpha=0.45, color="#94A3B8", zorder=0)
    axL.spines["top"].set_visible(False)
    axL.spines["right"].set_visible(False)
    for bar in bars_s:
        h = bar.get_height()
        pct = (h / status_counts.sum()) * 100 if status_counts.sum() else 0
        axL.annotate(f"{int(h)} ({pct:.1f}%)", xy=(bar.get_x() + bar.get_width() / 2, h),
                     xytext=(0, 4), textcoords="offset points", ha="center", fontsize=9, fontweight="bold", color=TEXT_DARK)

    method_agg = df_payments.groupby("payment_method", as_index=False).agg(
        tx_count=("payment_id", "count"),
        total_paid=("amount", "sum")
    ).sort_values("total_paid", ascending=False)
    bars_m = axR.bar([m.title() for m in method_agg["payment_method"]], method_agg["total_paid"],
                     color=[NAVY, TEAL, "#64748B"][:len(method_agg)], width=0.5, zorder=3)
    axR.set_title("Cash Collected by Payment Method", fontsize=11, fontweight="bold", color=NAVY, pad=10)
    axR.set_ylabel("Total Collected (USD)", fontsize=9.5, fontweight="bold", color=NAVY)
    axR.set_ylim(0, max(1, method_agg["total_paid"].max()) * 1.25)
    axR.grid(axis="y", linestyle="--", alpha=0.45, color="#94A3B8", zorder=0)
    axR.spines["top"].set_visible(False)
    axR.spines["right"].set_visible(False)
    for bar, (_, row) in zip(bars_m, method_agg.iterrows()):
        h = bar.get_height()
        axR.annotate(f"${h:,.0f}\n({int(row['tx_count'])} tx)", xy=(bar.get_x() + bar.get_width() / 2, h),
                     xytext=(0, 4), textcoords="offset points", ha="center", fontsize=8.5, fontweight="bold", color=TEXT_DARK)

    plt.suptitle("Payment Status & Collection Method Breakdown", fontsize=12.5, fontweight="bold", color=NAVY, y=1.02)
    plt.tight_layout()
    plt.savefig(os.path.join(OUTPUT_CHARTS_DIR, "chart5_payment_status_methods.png"), dpi=300, bbox_inches="tight")
    plt.close()


def main():
    parser = argparse.ArgumentParser(description="Generate online shop sales reports.")
    parser.add_argument("--month", default="2026-10", metavar="YYYY-MM",
                        help="Month for the stored procedure report (default: 2026-10).")
    args = parser.parse_args()
    try:
        report_month = datetime.strptime(args.month, "%Y-%m")
        if report_month.strftime("%Y-%m") != args.month:
            raise ValueError
    except ValueError:
        parser.error("--month must be a valid month in YYYY-MM format.")
    try:
        conn = get_db_connection()
    except (Error, EnvironmentError) as exc:
        print(f"[ERROR] Could not connect to MySQL: {exc}")
        sys.exit(1)

    try:
        print("=" * 72)
        print("ONLINE SHOP MANAGEMENT SYSTEM - ANALYTICS & REPORTING CONSOLE")
        print("=" * 72)

        # 1. Query Views
        df_top_prod = fetch_dataframe(conn, """
            SELECT product_id, product_name, category_name, current_unit_price,
                   remaining_stock, total_quantity_sold, total_revenue
            FROM v_top_products
            ORDER BY total_quantity_sold DESC, total_revenue DESC, product_id
        """)
        df_cust_act = fetch_dataframe(conn, """
            SELECT customer_id, customer_name, email, total_orders, total_order_value,
                   total_payments_received, fully_paid_orders
            FROM v_customer_activity
            ORDER BY total_order_value DESC, total_orders DESC, customer_id
        """)

        for col in ["current_unit_price", "total_revenue"]:
            df_top_prod[col] = df_top_prod[col].astype(float)
        for col in ["remaining_stock", "total_quantity_sold"]:
            df_top_prod[col] = df_top_prod[col].astype(int)
        for col in ["total_order_value", "total_payments_received"]:
            df_cust_act[col] = df_cust_act[col].astype(float)
        for col in ["total_orders", "fully_paid_orders"]:
            df_cust_act[col] = df_cust_act[col].astype(int)

        # 2. Monthly Booked Order Sales vs. Cash Payment Collections
        q_monthly_sales = """
            SELECT DATE_FORMAT(order_date, '%Y-%m') AS ym,
                   COUNT(order_id) AS order_count,
                   SUM(total_amount) AS booked_order_sales
            FROM orders
            WHERE order_status <> 'Cancelled'
            GROUP BY ym
            ORDER BY ym;
        """
        q_monthly_collections = """
            SELECT DATE_FORMAT(payment_date, '%Y-%m') AS ym,
                   COUNT(payment_id) AS payment_transactions,
                   SUM(amount) AS cash_collections
            FROM payments
            GROUP BY ym
            ORDER BY ym;
        """
        df_ms = fetch_dataframe(conn, q_monthly_sales)
        df_mc = fetch_dataframe(conn, q_monthly_collections)
        df_ms["booked_order_sales"] = df_ms["booked_order_sales"].astype(float)
        df_mc["cash_collections"] = df_mc["cash_collections"].astype(float)
        df_monthly = pd.merge(df_ms, df_mc, on="ym", how="outer").fillna(0).sort_values("ym")
        for col in ["order_count", "payment_transactions"]:
            df_monthly[col] = df_monthly[col].astype(int)
        df_monthly["month_label"] = pd.to_datetime(df_monthly["ym"] + "-01").dt.strftime("%b %Y")

        # 3. Category Revenue Summary
        df_cat_rev = df_top_prod.groupby("category_name", as_index=False).agg(
            units_sold=("total_quantity_sold", "sum"),
            category_revenue=("total_revenue", "sum")
        ).sort_values("category_revenue", ascending=False)

        # 4. Active Orders & Payments for Distribution Analysis
        df_orders_active = fetch_dataframe(conn, "SELECT order_id, payment_status FROM orders WHERE order_status <> 'Cancelled';")
        df_payments = fetch_dataframe(conn, "SELECT payment_id, payment_method, amount FROM payments;")
        df_payments["amount"] = df_payments["amount"].astype(float)

        # 5. Monthly stored procedure report
        sp_results = call_monthly_report_sp(conn, report_month.year, report_month.month)

        print("\n[1] MONTHLY ORDER SALES VS. CASH PAYMENT COLLECTIONS:")
        print(df_monthly[["month_label", "order_count", "booked_order_sales", "cash_collections"]].to_string(index=False))

        print(f"\n[2] STORED PROCEDURE OUTPUT: sp_monthly_sales_report({report_month.year}, {report_month.month})")
        if len(sp_results) >= 1:
            print(sp_results[0].to_string(index=False))
        if len(sp_results) >= 2:
            print(f"\n    Category Breakdown ({report_month:%b %Y}):")
            print(sp_results[1].to_string(index=False))

        print("\n[3] TOP-SELLING PRODUCTS (v_top_products):")
        print(df_top_prod[["product_id", "product_name", "category_name", "total_quantity_sold", "total_revenue", "remaining_stock"]].to_string(index=False))

        print("\n[4] TOP 10 MOST ACTIVE CUSTOMERS (v_customer_activity):")
        print(df_cust_act.head(10).to_string(index=False))

        # Export CSV reports
        df_monthly.to_csv(os.path.join(OUTPUT_EXPORTS_DIR, "report_monthly_sales_vs_collections.csv"), index=False, float_format="%.2f")
        df_cat_rev.to_csv(os.path.join(OUTPUT_EXPORTS_DIR, "report_category_revenue.csv"), index=False, float_format="%.2f")
        df_top_prod.to_csv(os.path.join(OUTPUT_EXPORTS_DIR, "report_top_products.csv"), index=False, float_format="%.2f")
        df_cust_act.to_csv(os.path.join(OUTPUT_EXPORTS_DIR, "report_customer_activity.csv"), index=False, float_format="%.2f")

        # Generate Charts
        generate_charts(df_monthly, df_cat_rev, df_top_prod, df_cust_act, df_orders_active, df_payments)
        print("\n[SUCCESS] CSV reports and 5 PNG charts saved successfully.")
    finally:
        conn.close()


if __name__ == "__main__":
    main()
