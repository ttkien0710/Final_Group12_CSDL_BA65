# Online Shop Management System

Final project for Database System Management, Group 12 (BA65). The database runs on MySQL and the reports and charts are produced with Python. The full write-up is in `report/Final_Group12_CSDL_BA65.pdf`.

## Requirements
- MySQL Server 8.0.16 or later, because earlier versions do not enforce `CHECK` constraints. Tested on MySQL Server 8.0.46.
- Python 3.9 or later. Tested on Python 3.14.

## Folder structure
| Path | Contents |
|---|---|
| `report/Final_Group12_CSDL_BA65.pdf` | Final report |
| `sql/online_shop_management.sql` | Creates the database: 7 tables, 9 triggers, 2 stored procedures, sample data, 4 views and check queries |
| `sql/tests_edge_cases.sql` | Trigger, payment and order status tests, run inside one transaction and rolled back at the end |
| `python/online_shop_analytics.py` | Reads the views and the monthly procedure, prints the reports, writes the CSV files and draws the charts |
| `python/verify_mysql.py` | Loads the SQL script into a separate test schema and checks the test results automatically |
| `charts/` | ERD (`erd_online_shop.png`) and the 5 charts made by the Python script |
| `exports/` | The 4 CSV reports made by the Python script |
| `evidence/shop_step4_2af9b4637d16/` | MySQL and Python output logs and 13 screenshots used in the report (`01`–`09`: sample data, triggers, payments, rollback, monthly report, Python run; `10`–`13`: the four views) |
| `requirements.txt`, `.env.example` | Python packages and a template for the database connection settings |

## How to run

> `sql/online_shop_management.sql` starts with `DROP DATABASE IF EXISTS online_shop_db;`. Running it deletes any existing `online_shop_db` database and creates it again.

1. Create the database and load the sample data, using either of these:
   - MySQL Workbench: open `sql/online_shop_management.sql` and run the whole script (`Ctrl+Shift+Enter`).
   - Command line:
     ```bash
     mysql -u root -p < sql/online_shop_management.sql
     ```
     In Windows PowerShell:
     ```powershell
     cmd /c '"C:\Program Files\MySQL\MySQL Server 8.0\bin\mysql.exe" -u root -p < sql\online_shop_management.sql'
     ```
2. Optional: run the tests. Open `sql/tests_edge_cases.sql` in MySQL Workbench and run it from `START TRANSACTION;` to `ROLLBACK;` in the same session, one statement at a time for the statements that are expected to fail. After the rollback the sample data is unchanged: 35 orders, 49 payments, $10,198.86 in orders and $8,323.83 collected.
3. Install the Python packages:
   ```bash
   pip install -r requirements.txt
   ```
4. Copy `.env.example` to `.env` and set `DB_PASSWORD`. Then run:
   ```bash
   python python/online_shop_analytics.py --month 2026-10
   ```
   `--month YYYY-MM` chooses the month passed to `sp_monthly_sales_report` (default `2026-10`). The CSV files and charts always cover all months.

## Main business rules
- Items can be added to an order only while it is `Pending` and nothing has been paid. Order lines and payments cannot be edited or deleted afterwards.
- An order can be paid in several installments. Each payment updates `amount_paid` and `payment_status` (`Unpaid`, `Partial`, `Paid`). A payment is rejected if the order is empty, cancelled or already paid, or if it is larger than the amount still owed.
- Order lines always take the current catalog price from `products`, whatever price is sent.
- Order status only moves forward: `Pending`, `Shipped`, `Delivered`. An order can be cancelled only before delivery and before any payment, and a cancelled order cannot be reopened. An order without items cannot be shipped.
- `total_amount`, `amount_paid` and `payment_status` are set by the triggers only and cannot be edited directly.
- A payment cannot be dated before its order.
- Reports leave out cancelled orders. Stock is checked against sales for all 12 products: 448 units at the start, 134 sold, 314 left.

## Automatic check (optional)
```bash
python python/verify_mysql.py
```
On Windows, add `--client "C:\Program Files\MySQL\MySQL Server 8.0\bin\mysql.exe"`. To avoid typing the password, you can also add `--login-path` after setting it up with `mysql_config_editor`. The script creates a new test schema named `shop_step4_<id>`, checks that all 19 expected errors occur and that payments match their orders after the rollback, and saves its logs under `evidence/`.
