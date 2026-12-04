-- ============================================================================
-- TRANSACTION-ISOLATED EDGE-CASE & TRIGGER VERIFICATION SUITE
-- Requires: MySQL 8.0.16+ (InnoDB)
--
-- How to run:
--   All tests run inside one transaction (START TRANSACTION ... ROLLBACK), so
--   the sample data is unchanged afterwards. In MySQL Workbench, run the
--   statements that are expected to fail one at a time in the same session,
--   then run ROLLBACK at the end.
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
-- TEST 2: Ordering more units than are in stock is rejected
-- Uses Product #12 (not yet in @test_order_id) so UNIQUE(order_id, product_id)
-- is not violated first. Expect SQLSTATE '45000': Insufficient stock available.
-- ----------------------------------------------------------------------------
INSERT INTO order_details (order_id, product_id, quantity, unit_price)
VALUES (@test_order_id, 12, 999, 189.00);

-- ----------------------------------------------------------------------------
-- TEST 3: Partial Payment -> Full Payment Lifecycle via trg_after_payment_insert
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
-- TEST 6: Order status changes are guarded by trg_before_order_update
-- Expect four SQLSTATE '45000' rejections; the allowed forward moves succeed.
-- ----------------------------------------------------------------------------
-- @test_order_id is fully paid, so it cannot be cancelled.
UPDATE orders SET order_status = 'Cancelled' WHERE order_id = @test_order_id;
-- A cancelled order cannot be reopened.
UPDATE orders SET order_status = 'Delivered' WHERE order_id = @cancelled_order_id;
-- An order without items cannot be shipped.
UPDATE orders SET order_status = 'Shipped' WHERE order_id = @empty_order_id;
-- Moving forward is allowed; moving back to Pending is rejected.
UPDATE orders SET order_status = 'Shipped' WHERE order_id = @test_order_id;
UPDATE orders SET order_status = 'Delivered' WHERE order_id = @test_order_id;
UPDATE orders SET order_status = 'Pending' WHERE order_id = @test_order_id;
SELECT order_status = 'Delivered' AND payment_status = 'Paid' AS status_flow_pass
FROM orders WHERE order_id = @test_order_id; -- Expect: 1.
SELECT order_status = 'Cancelled' AS cancelled_stays_cancelled
FROM orders WHERE order_id = @cancelled_order_id; -- Expect: 1.

-- ----------------------------------------------------------------------------
-- TEST 7: Trigger-maintained totals cannot be written directly
-- Expect two SQLSTATE '45000' rejections.
-- ----------------------------------------------------------------------------
UPDATE orders SET total_amount = 1, amount_paid = 999, payment_status = 'Paid'
WHERE order_id = @test_order_id;
INSERT INTO orders (customer_id, order_date, shipping_address, total_amount, amount_paid, payment_status)
VALUES (4, '2026-11-30', '27 Le Van Luong, Thanh Xuan, Ha Noi', 500.00, 500.00, 'Paid');
SELECT total_amount = 158.00 AND amount_paid = 158.00 AS totals_unchanged
FROM orders WHERE order_id = @test_order_id; -- Expect: 1.

-- ----------------------------------------------------------------------------
-- TEST 8: Order lines always use the catalog price
-- The $0.01 price sent here is replaced by the $189.00 catalog price of Product #12.
-- ----------------------------------------------------------------------------
CALL sp_create_order(6, '2026-11-30', '14 Phan Chu Trinh, Hoan Kiem, Ha Noi', @price_order_id);
INSERT INTO order_details (order_id, product_id, quantity, unit_price)
VALUES (@price_order_id, 12, 1, 0.01);
SELECT od.unit_price = 189.00 AND o.total_amount = 189.00 AS catalog_price_pass
FROM order_details od JOIN orders o ON o.order_id = od.order_id
WHERE od.order_id = @price_order_id; -- Expect: 1.

-- ----------------------------------------------------------------------------
-- TEST 9: Payment dates cannot be earlier than the order date
-- Expect two SQLSTATE '45000' rejections.
-- ----------------------------------------------------------------------------
INSERT INTO payments (order_id, payment_date, amount, payment_method)
VALUES (@price_order_id, '2020-01-01', 10.00, 'credit card');
-- @test_order_id was paid on 2026-11-29, so its order date cannot move past that day.
UPDATE orders SET order_date = '2026-12-31' WHERE order_id = @test_order_id;
SELECT (SELECT COUNT(*) FROM payments WHERE order_id = @price_order_id) = 0
       AND (SELECT order_date FROM orders WHERE order_id = @test_order_id) = '2026-11-29'
       AS payment_date_pass; -- Expect: 1.

-- ----------------------------------------------------------------------------
-- CLEANUP: Undo every change made by the tests above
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
