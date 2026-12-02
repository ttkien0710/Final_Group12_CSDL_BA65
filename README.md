# Online Shop Management System (MySQL 8.0.16+ & Python)

## Prerequisites
- **MySQL Server 8.0.16 or later** (required for enforced `CHECK` constraints and InnoDB row locks; verified on **MySQL Server 8.0.46**).
- **Python 3.9+** (verified on **Python 3.14**).

## Folder Structure
- `sql/online_shop_management.sql`: Complete schema DDL (7 tables in 3NF), 6 InnoDB triggers, 2 stored procedures, calibrated seed data, 4 multi-table analytical views, and seed verification queries.
- `sql/tests_edge_cases.sql`: Transaction-isolated (`START TRANSACTION ... ROLLBACK`) trigger, overpayment, append-only, cancellation, and reconciliation verification suite.
- `python/online_shop_analytics.py`: Parameterized Python analytics and chart generator (`mysql-connector-python`, `python-dotenv`, `pandas`, `numpy`, `matplotlib`).
- `python/verify_mysql.py`: Automated MySQL 8.0.16+ verification runner that executes the SQL suite on an isolated schema and records diagnostics.
- `charts/`: Physical ERD (`erd_online_shop.png`) and 5 regenerated 300-DPI analytical charts (`chart1`–`chart5`).
- `exports/`: Four exported CSV datasets formatted to two decimal places (`report_monthly_sales_vs_collections.csv`, `report_category_revenue.csv`, `report_top_products.csv`, `report_customer_activity.csv`).
- `evidence/shop_step4_2af9b4637d16/`: Live MySQL Server 8.0.46 logs (`server.txt`, `seed.txt`, `transaction.txt`, `diagnostics.txt`, `after_rollback.txt`, `verification.txt`, `python_run.txt`, `python_checks.txt`) and 9 screenshots (`01_seed_counts.png`–`09_python_execution.png`).
- `report/Final_Group12_CSDL_BA65.pdf`: Final technical report formatted to APA 7th Edition standards (with justified body alignment, synchronized SQL/Python listings, tables, live Workbench/console screenshots, and charts).
- `.env.example` & `requirements.txt`: Template database connection settings and Python package requirements.

## Quick Setup (Windows / Cross-Platform)
> **WARNING:** `sql/online_shop_management.sql` begins with `DROP DATABASE IF EXISTS online_shop_db;`. Executing it directly will erase any existing `online_shop_db` schema and recreate it from scratch.

1. **Create and seed the MySQL database:**
   - **MySQL Workbench:** Open `sql/online_shop_management.sql` and run the full script (`Ctrl+Shift+Enter`).
   - **Command line (Linux/macOS or Git Bash):**
     ```bash
     mysql -u root -p < sql/online_shop_management.sql
     ```
   - **Windows PowerShell (`cmd.exe` input redirection):**
     ```powershell
     cmd /c '"C:\Program Files\MySQL\MySQL Server 8.0\bin\mysql.exe" -u root -p < sql\online_shop_management.sql'
     ```
2. **(Optional) Run the transaction-isolated trigger tests:**
   Open `sql/tests_edge_cases.sql` in MySQL Workbench and execute statements from `START TRANSACTION;` through `ROLLBACK;` within a single session (running expected-error statements individually). Baseline seed data remains unchanged (`35` orders, `49` payments, `$10,198.86` booked sales, `$8,323.83` cash collected).
3. **Install Python dependencies:**
   ```bash
   pip install -r requirements.txt
   ```
4. **Configure credentials and run analytics:**
   Copy `.env.example` to `.env`, set `DB_PASSWORD` (and `DB_NAME` if targeting a verification schema instead of `online_shop_db`), then run:
   ```bash
   python python/online_shop_analytics.py --month 2026-10
   ```
   Omit `--month` to default to `2026-10`, or supply `--month YYYY-MM` to target another period in `sp_monthly_sales_report`. The 4 CSV exports and 5 PNG charts summarize all active periods.

## Enforced Business Rules & Analytical Scope
- **Order composition & immutability:** New line items are accepted only while an order is `Pending` and `amount_paid = 0.00`. Four `BEFORE UPDATE` and `BEFORE DELETE` triggers enforce append-only integrity on `order_details` and `payments`.
- **Installment settlement & overpayment guard:** Each accepted payment increments `orders.amount_paid` under an InnoDB row lock (`FOR UPDATE`) and updates `payment_status` (`Unpaid`, `Partial`, `Paid`). Payments are rejected for empty (`total_amount <= 0`), `Cancelled`, or already settled orders, and any amount exceeding `total_amount - amount_paid` is rejected with `SQLSTATE '45000'`.
- **Reporting & reconciliation:** `v_order_details` filters out `Cancelled` orders (`WHERE o.order_status <> 'Cancelled'`). Product reports expose `current_unit_price` and `remaining_stock`; customer reports expose `customer_name`. During seeding, `seed_opening_stock` verifies zero stock drift across all 12 products (`448` opening units − `134` sold units = `314` remaining units).

## Automated MySQL Verification
From the project root, run:
```bash
python python/verify_mysql.py
```
On Windows, pass `--client "C:\Program Files\MySQL\MySQL Server 8.0\bin\mysql.exe"` and optionally `--login-path shoptest` (after configuring `mysql_config_editor set --login-path=shoptest --host=localhost --user=root --password`). The runner creates an isolated `shop_step4_<id>` schema, validates all 11 expected `SQLSTATE '45000'` rejections and post-rollback per-order payment consistency (`mismatched_payment_orders = 0`), and stores outputs under `evidence/`.

