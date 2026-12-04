"""Load the SQL script into a new, isolated MySQL schema and run the edge-case tests."""
import argparse
from collections import Counter
from datetime import datetime, timezone
from pathlib import Path
import re
import subprocess
import sys
from uuid import uuid4

ROOT = Path(__file__).resolve().parents[1]
SQL = ROOT / "sql"


def run_client(command, script, *, force=False):
    switches = ["--force"] if force else []
    result = subprocess.run(command + switches, input=script, text=True,
                            encoding="utf-8", errors="replace",
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if result.returncode and not force:
        raise RuntimeError(result.stderr.strip() or "MySQL client failed")
    return result


def rows(output, header):
    lines = output.splitlines()
    start = lines.index(header) + 1
    return [line.split("\t") for line in lines[start:]]


def require(condition, message):
    if not condition:
        raise ValueError(message)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--client", default="mysql", help="Path to the MySQL command-line client")
    parser.add_argument("--login-path", help="Optional mysql_config_editor login path")
    args = parser.parse_args()
    command = [args.client]
    if args.login_path:
        command.append("--login-path=" + args.login_path)
    command.extend(["--batch", "--raw", "--column-names", "--default-character-set=utf8mb4"])

    version = run_client(command, "SELECT VERSION() AS version, @@version_comment AS distribution;").stdout
    print(version, end="")
    info = rows(version, "version\tdistribution")[0]
    parsed = re.match(r"(\d+)\.(\d+)\.(\d+)", info[0])
    require(parsed and tuple(map(int, parsed.groups())) >= (8, 0, 16) and
            "mysql" in " ".join(info).lower() and "mariadb" not in " ".join(info).lower(),
            "This check requires MySQL Server 8.0.16 or newer.")

    schema = "shop_step4_" + uuid4().hex[:12]
    evidence = ROOT / "evidence" / schema
    evidence.mkdir(parents=True, exist_ok=False)
    (evidence / "server.txt").write_text(datetime.now(timezone.utc).isoformat() + "\n" + version, encoding="utf-8")
    seed = (SQL / "online_shop_management.sql").read_text(encoding="utf-8")
    reset = "DROP DATABASE IF EXISTS online_shop_db;"
    require(seed.count("\n" + reset + "\n") == 1, "Unexpected seed reset statement")
    seed = seed.replace("\n" + reset + "\n", "\n").replace("online_shop_db", schema)
    print("Isolated schema:", schema, flush=True)
    result = run_client(command, seed)
    (evidence / "seed.txt").write_text(result.stdout, encoding="utf-8")
    stock_header = next(line for line in result.stdout.splitlines() if line.endswith("\tseed_stock_difference"))
    stock = rows(result.stdout, stock_header)[:12]
    require(len(stock) == 12 and len({r[0] for r in stock}) == 12 and
            all(len(r) == 9 and int(r[-1]) == 0 for r in stock), "Stock reconciliation failed")
    require(rows(result.stdout, "report_year\treport_month\ttotal_orders\tbooked_order_sales\tavg_order_value\tcash_payments_collected")[0]
            == ["2026","10","9","1856.47","206.27","2416.56"], "October procedure output differs")

    case_sql = (SQL / "tests_edge_cases.sql").read_text(encoding="utf-8").replace("online_shop_db", schema)
    expected = Counter({
        "Insufficient stock available for the requested product quantity.": 1,
        "Items can only be added to a pending order before its first payment.": 2,
        "Order lines are append-only.": 2,
        "Payment exceeds the remaining balance of 78.00.": 1,
        "Payment entries are append-only.": 2,
        "This order has already been paid in full.": 1,
        "Cannot record payment for a cancelled order.": 1,
        "Cannot record payment for an empty order with zero total amount.": 1,
        "Only undelivered orders without payments can be cancelled.": 1,
        "A cancelled order cannot change status.": 1,
        "An order without items cannot be shipped or delivered.": 1,
        "Order status can only move forward from Pending to Shipped to Delivered.": 1,
        "Order totals and payment status are set by triggers and cannot be edited directly.": 1,
        "New orders must start as Pending and Unpaid with zero amounts.": 1,
        "Payment date cannot be earlier than the order date.": 1,
        "The order date cannot be later than a recorded payment.": 1,
    })
    # One connection preserves session variables and the transaction through the expected errors.
    result = run_client(command + ["--verbose"], case_sql, force=True)
    (evidence / "transaction.txt").write_text(result.stdout, encoding="utf-8")
    (evidence / "diagnostics.txt").write_text(result.stderr, encoding="utf-8")
    errors = [line for line in result.stderr.splitlines() if line.startswith("ERROR")]
    actual = Counter(re.sub(r"^ERROR 1644 \(45000\)(?: at line \d+)?: ", "", line) for line in errors)
    require(actual == expected, f"Unexpected MySQL diagnostics. See {evidence}")
    for label, value in {"partial_lock_pass":"1", "full_lock_pass":"1", "active_line_visible":"1",
                         "cancelled_line_hidden":"1", "status_flow_pass":"1", "cancelled_stays_cancelled":"1",
                         "totals_unchanged":"1", "catalog_price_pass":"1", "payment_date_pass":"1",
                         "baseline_orders":"35", "baseline_payments":"49",
                         "mismatched_payment_orders":"0"}.items():
        require(rows(result.stdout, label)[0] == [value], label + " failed")
    order_id = rows(result.stdout, "newly_created_order_id")[0][0]
    for id_column, amount_paid, status in (("partial_order_id", "80.00", "Partial"),
                                           ("paid_order_id", "158.00", "Paid")):
        header = "\t".join([id_column, "total_amount", "amount_paid", "order_status", "payment_status"])
        require(rows(result.stdout, header)[0] == [order_id, "158.00", amount_paid, "Pending", status],
                f"Unexpected {status} payment snapshot for test order {order_id}")
    query = """SELECT (SELECT COUNT(*) FROM categories) AS categories,
       (SELECT COUNT(*) FROM products) AS products, (SELECT COUNT(*) FROM customers) AS customers,
       (SELECT COUNT(*) FROM orders) AS orders_count, (SELECT COUNT(*) FROM order_details) AS line_count,
       (SELECT COUNT(*) FROM payments) AS payments_count, (SELECT SUM(stock_quantity) FROM products) AS stock,
       (SELECT SUM(total_amount) FROM orders) AS booked, (SELECT SUM(amount) FROM payments) AS collected,
       (SELECT MIN(n) FROM (SELECT COUNT(d.order_detail_id) n FROM orders o LEFT JOIN order_details d USING(order_id) GROUP BY o.order_id) t) AS min_lines,
       (SELECT MAX(n) FROM (SELECT COUNT(d.order_detail_id) n FROM orders o LEFT JOIN order_details d USING(order_id) GROUP BY o.order_id) t) AS max_lines;"""
    baseline = run_client(command, "USE " + schema + ";\n" + query).stdout
    (evidence / "after_rollback.txt").write_text(baseline, encoding="utf-8")
    require(baseline.splitlines()[-1].split("\t") == ["4","12","18","35","94","49","314","10198.86","8323.83","2","4"],
            "Post-rollback seed baseline differs")
    print(baseline, end="")
    print("PASS: stock, October report, transaction guards, order status rules, catalog prices,")
    print("      payment dates, cancellation filter and rollback.")
    print("Evidence:", evidence)


if __name__ == "__main__":
    try:
        main()
    except (OSError, RuntimeError, ValueError, IndexError, StopIteration) as exc:
        sys.exit(f"Verification incomplete: {exc}")
