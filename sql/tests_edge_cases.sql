-- ============================================================================
-- TRANSACTION-ISOLATED EDGE-CASE & TRIGGER VERIFICATION SUITE
-- Requires: MySQL 8.0.16+ (InnoDB)
--
-- IMPORTANT:
--   All tests below run inside a single uncommitted transaction (START TRANSACTION
--   ... ROLLBACK) so that baseline seed data and Python analytics remain 100%
--   reproducible. Execute expected-error statements individually
--   in MySQL Workbench within the same session, then execute ROLLBACK at the end.
-- ============================================================================
USE online_shop_db;

START TRANSACTION;

-- ----------------------------------------------------------------------------
-- TEST 1: Stored Procedure sp_create_order + Automatic Trigger Accumulation
-- ----------------------------------------------------------------------------
CALL sp_create_order(1, '2026-11-29', '18 Ba Trieu, Hoan Kiem, Ha Noi', @test_order_id);
SELECT @test_order_id AS newly_created_order_id;

-- Check Product #11 stock BEFORE inserting line item (Expect: 20)
SELECT product_id, product_name, stock_quantity FROM products WHERE product_id = 11;

-- Insert 2 units of Product #11 ($79.00 each) -> stock drops 20 -> 18, total_amount = 158.00
INSERT INTO order_details (order_id, product_id, quantity, unit_price)
VALUES (@test_order_id, 11, 2, 79.00);

SELECT product_id, product_name, stock_quantity FROM products WHERE product_id = 11;
SELECT order_id, total_amount, order_status, payment_status FROM orders WHERE order_id = @test_order_id;

-- ----------------------------------------------------------------------------
-- Additional inventory check (before the first installment): Negative Edge Case - Insufficient Stock Rejection
-- Uses Product #12 (not yet in @test_order_id) so UNIQUE(order_id, product_id)
-- is not violated first. Expect SQLSTATE '45000': Insufficient stock available.
-- ----------------------------------------------------------------------------
INSERT INTO order_details (order_id, product_id, quantity, unit_price)
VALUES (@test_order_id, 12, 999, 189.00);

-- ----------------------------------------------------------------------------
-- TEST 2: Partial Payment -> Full Payment Lifecycle via trg_after_payment_insert
-- ----------------------------------------------------------------------------
INSERT INTO payments (order_id, payment_date, amount, payment_method)
VALUES (@test_order_id, '2026-11-29', 80.00, 'credit card');
SELECT order_id AS partial_order_id, total_amount, amount_paid, order_status, payment_status
FROM orders WHERE order_id = @test_order_id;

-- Only 78.00 remains. Reject the entire 78.01 payment, including its ledger entry.
INSERT INTO payments (order_id, payment_date, amount, payment_method)
VALUES (@test_order_id, '2026-11-29', 78.01, 'bank transfer');

-- Existing installments are append-only. Both statements must be rejected.
UPDATE payments SET amount = 79.00 WHERE order_id = @test_order_id;
DELETE FROM payments WHERE order_id = @test_order_id;

-- First payment freezes this pending order. Execute each expected rejection separately.
SELECT stock_quantity INTO @stock_before FROM products WHERE product_id = 12;
INSERT INTO order_details (order_id, product_id, quantity, unit_price)
VALUES (@test_order_id, 12, 1, 189.00); -- Expected: pending/unpaid guard (45000).
UPDATE order_details SET quantity = 3 WHERE order_id = @test_order_id AND product_id = 11;
DELETE FROM order_details WHERE order_id = @test_order_id AND product_id = 11;
SELECT total_amount = 158.00 AND amount_paid = 80.00 AND payment_status = 'Partial'
       AND (SELECT COUNT(*) = 1 AND SUM(amount) = 80.00 FROM payments WHERE order_id = @test_order_id)
       AND (SELECT COUNT(*) FROM order_details WHERE order_id = @test_order_id) = 1
       AND (SELECT stock_quantity FROM products WHERE product_id = 12) = @stock_before
       AND (SELECT stock_quantity FROM products WHERE product_id = 11) = 18 AS partial_lock_pass
FROM orders WHERE order_id = @test_order_id; -- Expect: 1.

INSERT INTO payments (order_id, payment_date, amount, payment_method)
VALUES (@test_order_id, '2026-11-30', 78.00, 'bank transfer');
SELECT order_id AS paid_order_id, total_amount, amount_paid, order_status, payment_status
FROM orders WHERE order_id = @test_order_id;

-- Even the smallest positive installment must be rejected after settlement.
INSERT INTO payments (order_id, payment_date, amount, payment_method)
VALUES (@test_order_id, '2026-11-30', 0.01, 'cash on delivery');

-- The same pending order stays locked after final settlement.
INSERT INTO order_details (order_id, product_id, quantity, unit_price)
VALUES (@test_order_id, 12, 1, 189.00); -- Expected: rejected.
SELECT total_amount = 158.00 AND amount_paid = 158.00 AND payment_status = 'Paid'
       AND (SELECT COUNT(*) = 2 AND SUM(amount) = 158.00 FROM payments WHERE order_id = @test_order_id)
       AND (SELECT COUNT(*) FROM order_details WHERE order_id = @test_order_id) = 1
       AND (SELECT stock_quantity FROM products WHERE product_id = 12) = @stock_before
       AS full_lock_pass
FROM orders WHERE order_id = @test_order_id; -- Expect: 1.

-- ----------------------------------------------------------------------------
-- TEST 4: Negative Edge Case - Payment on Cancelled Order Rejection
-- Creates a temporary cancelled order inside the transaction and attempts payment.
-- Expect SQLSTATE '45000': Cannot record payment for a cancelled order.
-- ----------------------------------------------------------------------------
CALL sp_create_order(2, '2026-11-30', '45 Nguyen Chi Thanh, Dong Da, Ha Noi', @cancelled_order_id);
INSERT INTO order_details (order_id, product_id, quantity, unit_price)
VALUES (@cancelled_order_id, 9, 1, 32.00);
SELECT (SELECT COUNT(*) FROM order_details WHERE order_id = @cancelled_order_id) = 1
       AND (SELECT COUNT(*) FROM v_order_details WHERE order_id = @cancelled_order_id) = 1
       AS active_line_visible; -- Expect: 1.
UPDATE orders SET order_status = 'Cancelled' WHERE order_id = @cancelled_order_id;
SELECT (SELECT COUNT(*) FROM order_details WHERE order_id = @cancelled_order_id) = 1
       AND (SELECT COUNT(*) FROM v_order_details WHERE order_id = @cancelled_order_id) = 0
       AS cancelled_line_hidden; -- Expect: 1.

INSERT INTO payments (order_id, payment_date, amount, payment_method)
VALUES (@cancelled_order_id, '2026-11-30', 32.00, 'credit card');

-- ----------------------------------------------------------------------------
-- TEST 5: Negative Edge Case - Payment on Empty ($0.00) Order Rejection
-- Expect SQLSTATE '45000': Cannot record payment for an empty order.
-- ----------------------------------------------------------------------------
CALL sp_create_order(3, '2026-11-30', '112 Tran Duy Hung, Cau Giay, Ha Noi', @empty_order_id);
INSERT INTO payments (order_id, payment_date, amount, payment_method)
VALUES (@empty_order_id, '2026-11-30', 25.00, 'cash on delivery');

-- ----------------------------------------------------------------------------
-- CLEANUP: Roll back all test mutations so baseline analytics remain untouched
-- ----------------------------------------------------------------------------
ROLLBACK;

-- Confirm baseline row counts are unchanged (Expect: 35 orders, 49 payments)
SELECT COUNT(*) AS baseline_orders FROM orders;
SELECT COUNT(*) AS baseline_payments FROM payments;

-- Compare each order with its own payment entries after rolling back the test.
SELECT COUNT(*) AS mismatched_payment_orders
FROM orders o
LEFT JOIN (
    SELECT order_id, SUM(amount) AS received FROM payments GROUP BY order_id
) p ON p.order_id = o.order_id
WHERE o.amount_paid <> COALESCE(p.received, 0.00)
   OR o.amount_paid > o.total_amount
   OR o.payment_status <> CASE
       WHEN COALESCE(p.received, 0.00) = 0 THEN 'Unpaid'
       WHEN p.received < o.total_amount THEN 'Partial'
       ELSE 'Paid'
   END;
