-- ============================================================================
-- ONLINE SHOP MANAGEMENT SYSTEM - MYSQL 8.0.16+ IMPLEMENTATION
-- Requires: MySQL 8.0.16 or later (for enforced CHECK constraints & InnoDB)
-- WARNING:  This script begins with DROP DATABASE IF EXISTS online_shop_db;
--           Executing it will erase and recreate the database from scratch.
--
-- Execution Order:
--   1. Database & Table Definitions (7 Core Tables in 3NF)
--   2. Triggers (Order Rules, Catalog Pricing, Inventory & Payment Automation)
--   3. Stored Procedures (sp_create_order & sp_monthly_sales_report)
--   4. Base Seed Data (Categories, Employees, Products, Customers)
--   5. Order Headers (Initialized at total_amount = 0.00, payment_status = 'Unpaid')
--   6. Order Details (Fire the order line triggers to set prices, deduct stock & sum totals)
--   7. Payment Records (Fires trg_after_payment_insert to update payment_status)
--   8. Analytical Views (4 Multi-Table Views, ONLY_FULL_GROUP_BY Compliant)
--   9. Verification Queries
-- ============================================================================

DROP DATABASE IF EXISTS online_shop_db;
CREATE DATABASE online_shop_db
    CHARACTER SET utf8mb4
    COLLATE utf8mb4_unicode_ci;
USE online_shop_db;

-- ============================================================================
-- STEP 1: TABLE DEFINITIONS (INNODB ENGINE, PK, FK, CHECK, UNIQUE, DEFAULT)
-- ============================================================================

CREATE TABLE categories (
    category_id INT AUTO_INCREMENT PRIMARY KEY,
    category_name VARCHAR(100) NOT NULL UNIQUE,
    description TEXT NULL
) ENGINE=InnoDB;

CREATE TABLE employees (
    employee_id INT AUTO_INCREMENT PRIMARY KEY,
    full_name VARCHAR(120) NOT NULL,
    role VARCHAR(50) NOT NULL DEFAULT 'Staff',
    email VARCHAR(150) NOT NULL UNIQUE,
    password_hash VARCHAR(255) NOT NULL
) ENGINE=InnoDB;

CREATE TABLE products (
    product_id INT AUTO_INCREMENT PRIMARY KEY,
    product_name VARCHAR(150) NOT NULL,
    description TEXT NULL,
    category_id INT NOT NULL,
    unit_price DECIMAL(10, 2) NOT NULL,
    stock_quantity INT NOT NULL DEFAULT 0,
    created_by_employee_id INT NULL,
    CONSTRAINT chk_products_unit_price CHECK (unit_price >= 0),
    CONSTRAINT chk_products_stock_quantity CHECK (stock_quantity >= 0),
    CONSTRAINT fk_products_category
        FOREIGN KEY (category_id) REFERENCES categories(category_id)
        ON UPDATE CASCADE ON DELETE RESTRICT,
    CONSTRAINT fk_products_employee
        FOREIGN KEY (created_by_employee_id) REFERENCES employees(employee_id)
        ON UPDATE CASCADE ON DELETE SET NULL
) ENGINE=InnoDB;

CREATE TABLE customers (
    customer_id INT AUTO_INCREMENT PRIMARY KEY,
    full_name VARCHAR(120) NOT NULL,
    email VARCHAR(150) NOT NULL UNIQUE,
    phone_number VARCHAR(25) NOT NULL,
    shipping_address VARCHAR(255) NOT NULL
) ENGINE=InnoDB;

CREATE TABLE orders (
    order_id INT AUTO_INCREMENT PRIMARY KEY,
    customer_id INT NOT NULL,
    order_date DATE NOT NULL,
    shipping_address VARCHAR(255) NOT NULL,
    total_amount DECIMAL(12, 2) NOT NULL DEFAULT 0.00,
    amount_paid DECIMAL(12, 2) NOT NULL DEFAULT 0.00,
    order_status ENUM('Pending', 'Shipped', 'Delivered', 'Cancelled') NOT NULL DEFAULT 'Pending',
    payment_status ENUM('Unpaid', 'Partial', 'Paid') NOT NULL DEFAULT 'Unpaid',
    CONSTRAINT chk_orders_total_amount CHECK (total_amount >= 0),
    CONSTRAINT chk_orders_amount_paid CHECK (amount_paid >= 0 AND amount_paid <= total_amount),
    CONSTRAINT chk_orders_payment_status CHECK (
        (payment_status = 'Unpaid' AND amount_paid = 0)
        OR (payment_status = 'Partial' AND amount_paid > 0 AND amount_paid < total_amount)
        OR (payment_status = 'Paid' AND amount_paid > 0 AND amount_paid = total_amount)
    ),
    CONSTRAINT fk_orders_customer
        FOREIGN KEY (customer_id) REFERENCES customers(customer_id)
        ON UPDATE CASCADE ON DELETE RESTRICT
) ENGINE=InnoDB;

CREATE TABLE order_details (
    order_detail_id INT AUTO_INCREMENT PRIMARY KEY,
    order_id INT NOT NULL,
    product_id INT NOT NULL,
    quantity INT NOT NULL,
    unit_price DECIMAL(10, 2) NOT NULL,
    subtotal DECIMAL(12, 2) GENERATED ALWAYS AS (quantity * unit_price) STORED,
    CONSTRAINT chk_order_details_quantity CHECK (quantity > 0),
    CONSTRAINT chk_order_details_unit_price CHECK (unit_price >= 0),
    CONSTRAINT uq_order_product UNIQUE (order_id, product_id),
    CONSTRAINT fk_order_details_order
        FOREIGN KEY (order_id) REFERENCES orders(order_id)
        ON UPDATE CASCADE ON DELETE RESTRICT,
    CONSTRAINT fk_order_details_product
        FOREIGN KEY (product_id) REFERENCES products(product_id)
        ON UPDATE CASCADE ON DELETE RESTRICT
) ENGINE=InnoDB;

CREATE TABLE payments (
    payment_id INT AUTO_INCREMENT PRIMARY KEY,
    order_id INT NOT NULL,
    payment_date DATE NOT NULL,
    amount DECIMAL(12, 2) NOT NULL,
    payment_method ENUM('credit card', 'bank transfer', 'cash on delivery') NOT NULL,
    CONSTRAINT chk_payments_amount CHECK (amount > 0),
    CONSTRAINT fk_payments_order
        FOREIGN KEY (order_id) REFERENCES orders(order_id)
        ON UPDATE CASCADE ON DELETE RESTRICT
) ENGINE=InnoDB;

-- Secondary indexes for reporting and join performance
CREATE INDEX idx_orders_order_date ON orders(order_date);
CREATE INDEX idx_orders_customer_id ON orders(customer_id);
CREATE INDEX idx_payments_payment_date ON payments(payment_date);
CREATE INDEX idx_payments_order_id ON payments(order_id);

-- ============================================================================
-- STEP 2: TRIGGERS (ORDER RULES, PRICING, INVENTORY & PAYMENT AUTOMATION)
-- ============================================================================

DELIMITER //

CREATE TRIGGER trg_before_order_insert
BEFORE INSERT ON orders
FOR EACH ROW
BEGIN
    IF NEW.order_status <> 'Pending' OR NEW.total_amount <> 0
       OR NEW.amount_paid <> 0 OR NEW.payment_status <> 'Unpaid' THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'New orders must start as Pending and Unpaid with zero amounts.';
    END IF;
END //

CREATE TRIGGER trg_before_order_update
BEFORE UPDATE ON orders
FOR EACH ROW
BEGIN
    DECLARE v_line_total DECIMAL(12, 2);
    DECLARE v_paid_total DECIMAL(12, 2);

    -- total_amount, amount_paid and payment_status must always match the
    -- order lines and payments behind them, so only the triggers can change them.
    IF NEW.total_amount <> OLD.total_amount OR NEW.amount_paid <> OLD.amount_paid
       OR NEW.payment_status <> OLD.payment_status THEN
        SELECT COALESCE(SUM(quantity * unit_price), 0.00) INTO v_line_total
        FROM order_details WHERE order_id = NEW.order_id;
        SELECT COALESCE(SUM(amount), 0.00) INTO v_paid_total
        FROM payments WHERE order_id = NEW.order_id;
        IF NEW.total_amount <> v_line_total OR NEW.amount_paid <> v_paid_total
           OR NEW.payment_status <> CASE
               WHEN v_paid_total = 0 THEN 'Unpaid'
               WHEN v_paid_total < v_line_total THEN 'Partial'
               ELSE 'Paid'
           END THEN
            SIGNAL SQLSTATE '45000'
                SET MESSAGE_TEXT = 'Order totals and payment status are set by triggers and cannot be edited directly.';
        END IF;
    END IF;

    -- Fulfillment moves forward only: Pending -> Shipped -> Delivered.
    -- Cancelling is allowed only before delivery and before any payment.
    IF NEW.order_status <> OLD.order_status THEN
        IF OLD.order_status = 'Cancelled' THEN
            SIGNAL SQLSTATE '45000'
                SET MESSAGE_TEXT = 'A cancelled order cannot change status.';
        ELSEIF NEW.order_status = 'Cancelled' THEN
            IF OLD.order_status = 'Delivered' OR OLD.amount_paid > 0 THEN
                SIGNAL SQLSTATE '45000'
                    SET MESSAGE_TEXT = 'Only undelivered orders without payments can be cancelled.';
            END IF;
        ELSEIF NEW.order_status = 'Pending' OR OLD.order_status = 'Delivered' THEN
            SIGNAL SQLSTATE '45000'
                SET MESSAGE_TEXT = 'Order status can only move forward from Pending to Shipped to Delivered.';
        ELSEIF NEW.total_amount = 0 THEN
            SIGNAL SQLSTATE '45000'
                SET MESSAGE_TEXT = 'An order without items cannot be shipped or delivered.';
        END IF;
    END IF;

    -- A payment can never be dated before its order.
    IF NEW.order_date > OLD.order_date
       AND NEW.order_date > (SELECT MIN(payment_date) FROM payments WHERE order_id = NEW.order_id) THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'The order date cannot be later than a recorded payment.';
    END IF;
END //

CREATE TRIGGER trg_before_order_detail_insert
BEFORE INSERT ON order_details
FOR EACH ROW
BEGIN
    DECLARE v_catalog_price DECIMAL(10, 2);

    -- Record the catalog price at the time of sale, whatever price was sent.
    SELECT unit_price INTO v_catalog_price
    FROM products WHERE product_id = NEW.product_id;
    IF v_catalog_price IS NULL THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'The product does not exist.';
    END IF;
    SET NEW.unit_price = v_catalog_price;
END //

CREATE TRIGGER trg_after_order_detail_insert
AFTER INSERT ON order_details
FOR EACH ROW
BEGIN
    DECLARE v_order_status VARCHAR(20);
    DECLARE v_amount_paid DECIMAL(12, 2);

    SELECT order_status, amount_paid INTO v_order_status, v_amount_paid
    FROM orders WHERE order_id = NEW.order_id FOR UPDATE;
    IF v_order_status <> 'Pending' OR v_amount_paid > 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Items can only be added to a pending order before its first payment.';
    END IF;

    -- Atomically deduct stock only if sufficient inventory is available
    UPDATE products
    SET stock_quantity = stock_quantity - NEW.quantity
    WHERE product_id = NEW.product_id
      AND stock_quantity >= NEW.quantity;

    IF ROW_COUNT() = 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Insufficient stock available for the requested product quantity.';
    END IF;

    -- Accumulate order total directly from (NEW.quantity * NEW.unit_price)
    -- rather than referencing the generated column NEW.subtotal
    UPDATE orders
    SET total_amount = total_amount + (NEW.quantity * NEW.unit_price)
    WHERE order_id = NEW.order_id;
END //

CREATE TRIGGER trg_block_order_details_update
BEFORE UPDATE ON order_details
FOR EACH ROW
SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Order lines are append-only.' //

CREATE TRIGGER trg_block_order_details_delete
BEFORE DELETE ON order_details
FOR EACH ROW
SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Order lines are append-only.' //

CREATE TRIGGER trg_block_payments_update
BEFORE UPDATE ON payments
FOR EACH ROW
SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Payment entries are append-only.' //

CREATE TRIGGER trg_block_payments_delete
BEFORE DELETE ON payments
FOR EACH ROW
SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Payment entries are append-only.' //

CREATE TRIGGER trg_after_payment_insert
AFTER INSERT ON payments
FOR EACH ROW
BEGIN
    DECLARE v_order_total DECIMAL(12, 2) DEFAULT 0.00;
    DECLARE v_order_status VARCHAR(20);
    DECLARE v_order_date DATE;
    DECLARE v_total_paid DECIMAL(12, 2) DEFAULT 0.00;
    DECLARE v_error_message VARCHAR(128);

    SELECT total_amount, order_status, amount_paid, order_date
    INTO v_order_total, v_order_status, v_total_paid, v_order_date
    FROM orders
    WHERE order_id = NEW.order_id FOR UPDATE;

    IF v_order_total <= 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Cannot record payment for an empty order with zero total amount.';
    ELSEIF v_order_status = 'Cancelled' THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Cannot record payment for a cancelled order.';
    ELSEIF NEW.payment_date < v_order_date THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Payment date cannot be earlier than the order date.';
    ELSEIF v_total_paid >= v_order_total THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'This order has already been paid in full.';
    ELSEIF NEW.amount > v_order_total - v_total_paid THEN
        SET v_error_message = CONCAT('Payment exceeds the remaining balance of ',
                                     v_order_total - v_total_paid, '.');
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = v_error_message;
    ELSE
        SET v_total_paid = v_total_paid + NEW.amount;

        UPDATE orders
        SET amount_paid = v_total_paid,
            payment_status = CASE
            WHEN v_total_paid >= v_order_total THEN 'Paid'
            WHEN v_total_paid > 0 THEN 'Partial'
            ELSE 'Unpaid'
        END
        WHERE order_id = NEW.order_id;
    END IF;
END //

-- ============================================================================
-- STEP 3: STORED PROCEDURES
-- ============================================================================

CREATE PROCEDURE sp_create_order(
    IN p_customer_id INT,
    IN p_order_date DATE,
    IN p_shipping_address VARCHAR(255),
    OUT p_new_order_id INT
)
BEGIN
    INSERT INTO orders (
        customer_id,
        order_date,
        shipping_address,
        total_amount,
        order_status,
        payment_status
    )
    VALUES (
        p_customer_id,
        p_order_date,
        p_shipping_address,
        0.00,
        'Pending',
        'Unpaid'
    );

    SET p_new_order_id = LAST_INSERT_ID();
END //

CREATE PROCEDURE sp_monthly_sales_report(
    IN p_year INT,
    IN p_month INT
)
BEGIN
    -- Result Set 1: Monthly Order Sales (Accrual) vs. Cash Payment Collections
    SELECT
        p_year AS report_year,
        p_month AS report_month,
        COUNT(CASE WHEN o.order_status <> 'Cancelled' THEN o.order_id END) AS total_orders,
        COALESCE(SUM(CASE WHEN o.order_status <> 'Cancelled' THEN o.total_amount ELSE 0.00 END), 0.00) AS booked_order_sales,
        COALESCE(ROUND(AVG(CASE WHEN o.order_status <> 'Cancelled' THEN o.total_amount END), 2), 0.00) AS avg_order_value,
        (
            SELECT COALESCE(SUM(p.amount), 0.00)
            FROM payments p
            WHERE YEAR(p.payment_date) = p_year
              AND MONTH(p.payment_date) = p_month
        ) AS cash_payments_collected
    FROM orders o
    WHERE YEAR(o.order_date) = p_year
      AND MONTH(o.order_date) = p_month;

    -- Result Set 2: Category Sales Breakdown for the Target Month
    -- Conditional CASE WHEN o.order_id IS NOT NULL ensures unmatched orders
    -- (cancelled or from other months) do not inflate units or revenue.
    SELECT
        cat.category_id,
        cat.category_name,
        COUNT(DISTINCT o.order_id) AS orders_count,
        COALESCE(SUM(CASE WHEN o.order_id IS NOT NULL THEN od.quantity ELSE 0 END), 0) AS units_sold,
        COALESCE(SUM(CASE WHEN o.order_id IS NOT NULL THEN od.quantity * od.unit_price ELSE 0.00 END), 0.00) AS category_revenue
    FROM categories cat
    LEFT JOIN products pr ON cat.category_id = pr.category_id
    LEFT JOIN order_details od ON pr.product_id = od.product_id
    LEFT JOIN orders o
        ON od.order_id = o.order_id
        AND YEAR(o.order_date) = p_year
        AND MONTH(o.order_date) = p_month
        AND o.order_status <> 'Cancelled'
    GROUP BY cat.category_id, cat.category_name
    ORDER BY category_revenue DESC, cat.category_name ASC;
END //

DELIMITER ;

-- ============================================================================
-- STEP 4: BASE SEED DATA (CATEGORIES, EMPLOYEES, PRODUCTS, CUSTOMERS)
-- ============================================================================

-- Capture the opening inventory for reconciliation in this seed session.
DROP TEMPORARY TABLE IF EXISTS seed_opening_stock;
CREATE TEMPORARY TABLE seed_opening_stock (
    product_id INT PRIMARY KEY,
    initial_stock INT NOT NULL
);
START TRANSACTION;

INSERT INTO categories (category_id, category_name, description) VALUES
    (1, 'Electronics', 'Consumer electronics, personal audio, computer peripherals, and smart accessories.'),
    (2, 'Clothing', 'Everyday apparel, outerwear, footwear, and seasonal wardrobe essentials.'),
    (3, 'Books', 'Technical manuals, business strategy books, data science guides, and modern fiction.'),
    (4, 'Home Appliances', 'Compact kitchen appliances, air quality devices, and smart home utilities.');

-- password_hash holds sample bcrypt hashes; no real passwords are stored.
INSERT INTO employees (employee_id, full_name, role, email, password_hash) VALUES
    (1, 'Nguyen Minh Quan', 'Super Admin', 'quan.nguyen@novashop.vn', '$2b$12$RpWsKuBuH0OQINwoIaWATvwVwkCGZtnYdOsKnWXc4zFVQuy0/41rR'),
    (2, 'Tran Thu Ha', 'Catalog Manager', 'ha.tran@novashop.vn', '$2b$12$NoMVocpwqPwQfr8geI0SnQVId6U4R9wG/AMTkJ093lKMWR.6d2c8O'),
    (3, 'Le Hoang Nam', 'Inventory Specialist', 'nam.le@novashop.vn', '$2b$12$qiEuhbCAtfbl9VL33pPYXVmTnhwAvarWObMe9220HU90PAmo41kHr'),
    (4, 'Pham Bao Chau', 'Operations Lead', 'chau.pham@novashop.vn', '$2b$12$Ywc5YdOPJ1OuvuUh5n8pi1gKi2OCFF9MdBxHGWeRLUhkMLc5Tg6tf'),
    (5, 'Do Gia Huy', 'Product Coordinator', 'huy.do@novashop.vn', '$2b$12$i.F73o.ENZq0gB6CvYRl/lhA.31wIaKnquOdFoSdMQC65S0Sz3jUs');

-- stock_quantity is the opening stock; the order lines below deduct from it.
INSERT INTO products (product_id, product_name, description, category_id, unit_price, stock_quantity, created_by_employee_id) VALUES
    (1, 'Wireless Noise-Cancelling Headphones', 'Over-ear Bluetooth 5.3 ANC headphones with 35-hour battery life.', 1, 149.99, 36, 2),
    (2, 'Mechanical Keychron-Style Keyboard', '75% hot-swappable tactile mechanical keyboard with aluminum frame.', 1, 95.00, 41, 2),
    (3, 'USB-C 8-in-1 Multiport Hub', '4K HDMI, 100W PD charging, SD card reader, and Gigabit Ethernet adapter.', 1, 45.50, 49, 5),
    (4, 'Merino Wool Crewneck Sweater', 'Lightweight breathable merino wool knit sweater in charcoal grey.', 2, 68.00, 33, 2),
    (5, 'Water-Resistant Commuter Jacket', 'Windproof minimalist shell jacket with concealed zip pockets.', 2, 112.00, 21, 5),
    (6, 'Organic Cotton Chino Trousers', 'Tailored slim-straight stretch chinos for office and casual wear.', 2, 54.00, 47, 2),
    (7, 'Designing Data-Intensive Applications', 'Comprehensive guide to reliable, scalable, and maintainable data systems.', 3, 48.00, 48, 5),
    (8, 'Practical SQL & Relational Modeling', 'Hands-on handbook for database normalization, indexing, and query tuning.', 3, 36.50, 52, 2),
    (9, 'Product Strategy & Discovery', 'Field guide to customer interviews, roadmapping, and outcome metrics.', 3, 32.00, 50, 5),
    (10, 'Smart HEPA Air Purifier', 'True HEPA H13 desktop air purifier with real-time PM2.5 sensor.', 4, 135.00, 23, 3),
    (11, 'Precision Pour-Over Electric Kettle', 'Gooseneck variable-temperature stainless steel kettle (0.8L).', 4, 79.00, 28, 3),
    (12, 'Compact Espresso & Milk Frother', '15-bar pump espresso maker with integrated steam wand.', 4, 189.00, 20, 3);

INSERT INTO seed_opening_stock
SELECT product_id, stock_quantity FROM products;

INSERT INTO customers (customer_id, full_name, email, phone_number, shipping_address) VALUES
    (1, 'Vu Tuan Anh', 'tuananh.vu@email.com', '+84-901-234-101', '18 Ba Trieu, Hoan Kiem, Ha Noi'),
    (2, 'Dang Mai Linh', 'mailinh.dang@email.com', '+84-901-234-102', '45 Nguyen Chi Thanh, Dong Da, Ha Noi'),
    (3, 'Bui Quang Minh', 'quangminh.bui@email.com', '+84-901-234-103', '112 Tran Duy Hung, Cau Giay, Ha Noi'),
    (4, 'Hoang Thanh Thao', 'thanhthao.hoang@email.com', '+84-901-234-104', '27 Le Van Luong, Thanh Xuan, Ha Noi'),
    (5, 'Ngo Duc Thang', 'ducthang.ngo@email.com', '+84-901-234-105', '89 Kim Ma, Ba Dinh, Ha Noi'),
    (6, 'Truong Khanh Vy', 'khanhvy.truong@email.com', '+84-901-234-106', '14 Phan Chu Trinh, Hoan Kiem, Ha Noi'),
    (7, 'Ly Hoang Long', 'hoanglong.ly@email.com', '+84-901-234-107', '203 Xa Dan, Dong Da, Ha Noi'),
    (8, 'Dinh Phuong Anh', 'phuonganh.dinh@email.com', '+84-901-234-108', '64 Xuan Thuy, Cau Giay, Ha Noi'),
    (9, 'Phan Quoc Bao', 'quocbao.phan@email.com', '+84-901-234-109', '310 Tay Son, Dong Da, Ha Noi'),
    (10, 'Trinh Ngoc Diep', 'ngocdiep.trinh@email.com', '+84-901-234-110', '52 Doi Can, Ba Dinh, Ha Noi'),
    (11, 'Duong Hai Dang', 'haidang.duong@email.com', '+84-901-234-111', '77 Nguyen Trai, Thanh Xuan, Ha Noi'),
    (12, 'Vo Minh Thu', 'minhthu.vo@email.com', '+84-901-234-112', '19 Hai Ba Trung, Hoan Kiem, Ha Noi'),
    (13, 'Ta Van Kien', 'vankien.ta@email.com', '+84-901-234-113', '158 Hoang Quoc Viet, Cau Giay, Ha Noi'),
    (14, 'Mai Phuong Thuy', 'phuongthuy.mai@email.com', '+84-901-234-114', '93 Lang Ha, Dong Da, Ha Noi'),
    (15, 'Chu Gia Bao', 'giabao.chu@email.com', '+84-901-234-115', '41 Lieu Giai, Ba Dinh, Ha Noi'),
    (16, 'Luu Thanh Hang', 'thanhhang.luu@email.com', '+84-901-234-116', '128 Giai Phong, Hai Ba Trung, Ha Noi'),
    (17, 'Ha Tuan Kiet', 'tuankiet.ha@email.com', '+84-901-234-117', '66 To Huu, Nam Tu Liem, Ha Noi'),
    (18, 'Kieu My Duyen', 'myduyen.kieu@email.com', '+84-901-234-118', '240 Minh Khai, Hai Ba Trung, Ha Noi');

-- ============================================================================
-- STEP 5: INSERT ORDER HEADERS (total_amount = 0.00; updated by trigger)
-- All 35 sample orders are active, so the units deducted from stock equal
-- the units reported as sold. Cancelled orders are tested separately in
-- sql/tests_edge_cases.sql inside a rolled-back transaction.
-- ============================================================================

INSERT INTO orders (order_id, customer_id, order_date, shipping_address, total_amount, order_status, payment_status) VALUES
    (1, 1, '2026-08-03', '18 Ba Trieu, Hoan Kiem, Ha Noi', 0.00, 'Pending', 'Unpaid'),
    (2, 5, '2026-08-08', '89 Kim Ma, Ba Dinh, Ha Noi', 0.00, 'Pending', 'Unpaid'),
    (3, 5, '2026-08-12', '89 Kim Ma, Ba Dinh, Ha Noi', 0.00, 'Pending', 'Unpaid'),
    (4, 12, '2026-08-17', '19 Hai Ba Trung, Hoan Kiem, Ha Noi', 0.00, 'Pending', 'Unpaid'),
    (5, 1, '2026-08-21', '18 Ba Trieu, Hoan Kiem, Ha Noi', 0.00, 'Pending', 'Unpaid'),
    (6, 2, '2026-08-25', '45 Nguyen Chi Thanh, Dong Da, Ha Noi', 0.00, 'Pending', 'Unpaid'),
    (7, 7, '2026-08-29', '203 Xa Dan, Dong Da, Ha Noi', 0.00, 'Pending', 'Unpaid'),
    (8, 6, '2026-08-30', '14 Phan Chu Trinh, Hoan Kiem, Ha Noi', 0.00, 'Pending', 'Unpaid'),
    (9, 11, '2026-09-02', '77 Nguyen Trai, Thanh Xuan, Ha Noi', 0.00, 'Pending', 'Unpaid'),
    (10, 6, '2026-09-06', '14 Phan Chu Trinh, Hoan Kiem, Ha Noi', 0.00, 'Pending', 'Unpaid'),
    (11, 9, '2026-09-10', '310 Tay Son, Dong Da, Ha Noi', 0.00, 'Pending', 'Unpaid'),
    (12, 10, '2026-09-14', '52 Doi Can, Ba Dinh, Ha Noi', 0.00, 'Pending', 'Unpaid'),
    (13, 10, '2026-09-18', '52 Doi Can, Ba Dinh, Ha Noi', 0.00, 'Pending', 'Unpaid'),
    (14, 6, '2026-09-22', '14 Phan Chu Trinh, Hoan Kiem, Ha Noi', 0.00, 'Pending', 'Unpaid'),
    (15, 3, '2026-09-26', '112 Tran Duy Hung, Cau Giay, Ha Noi', 0.00, 'Pending', 'Unpaid'),
    (16, 7, '2026-09-28', '203 Xa Dan, Dong Da, Ha Noi', 0.00, 'Pending', 'Unpaid'),
    (17, 1, '2026-09-30', '18 Ba Trieu, Hoan Kiem, Ha Noi', 0.00, 'Pending', 'Unpaid'),
    (18, 11, '2026-10-02', '77 Nguyen Trai, Thanh Xuan, Ha Noi', 0.00, 'Pending', 'Unpaid'),
    (19, 5, '2026-10-06', '89 Kim Ma, Ba Dinh, Ha Noi', 0.00, 'Pending', 'Unpaid'),
    (20, 11, '2026-10-10', '77 Nguyen Trai, Thanh Xuan, Ha Noi', 0.00, 'Pending', 'Unpaid'),
    (21, 8, '2026-10-14', '64 Xuan Thuy, Cau Giay, Ha Noi', 0.00, 'Pending', 'Unpaid'),
    (22, 8, '2026-10-18', '64 Xuan Thuy, Cau Giay, Ha Noi', 0.00, 'Pending', 'Unpaid'),
    (23, 2, '2026-10-22', '45 Nguyen Chi Thanh, Dong Da, Ha Noi', 0.00, 'Pending', 'Unpaid'),
    (24, 3, '2026-10-25', '112 Tran Duy Hung, Cau Giay, Ha Noi', 0.00, 'Pending', 'Unpaid'),
    (25, 18, '2026-10-28', '240 Minh Khai, Hai Ba Trung, Ha Noi', 0.00, 'Pending', 'Unpaid'),
    (26, 15, '2026-10-30', '41 Lieu Giai, Ba Dinh, Ha Noi', 0.00, 'Pending', 'Unpaid'),
    (27, 11, '2026-11-02', '77 Nguyen Trai, Thanh Xuan, Ha Noi', 0.00, 'Pending', 'Unpaid'),
    (28, 18, '2026-11-05', '240 Minh Khai, Hai Ba Trung, Ha Noi', 0.00, 'Pending', 'Unpaid'),
    (29, 5, '2026-11-08', '89 Kim Ma, Ba Dinh, Ha Noi', 0.00, 'Pending', 'Unpaid'),
    (30, 1, '2026-11-11', '18 Ba Trieu, Hoan Kiem, Ha Noi', 0.00, 'Pending', 'Unpaid'),
    (31, 3, '2026-11-14', '112 Tran Duy Hung, Cau Giay, Ha Noi', 0.00, 'Pending', 'Unpaid'),
    (32, 6, '2026-11-18', '14 Phan Chu Trinh, Hoan Kiem, Ha Noi', 0.00, 'Pending', 'Unpaid'),
    (33, 3, '2026-11-21', '112 Tran Duy Hung, Cau Giay, Ha Noi', 0.00, 'Pending', 'Unpaid'),
    (34, 5, '2026-11-24', '89 Kim Ma, Ba Dinh, Ha Noi', 0.00, 'Pending', 'Unpaid'),
    (35, 13, '2026-11-27', '158 Hoang Quoc Viet, Cau Giay, Ha Noi', 0.00, 'Pending', 'Unpaid');

-- ============================================================================
-- STEP 6: INSERT ORDER DETAILS (Triggers stock deduction & total_amount sum)
-- unit_price is copied from products.unit_price by trg_before_order_detail_insert;
-- the prices below are the catalog prices at the time of sale.
-- ============================================================================

INSERT INTO order_details (order_detail_id, order_id, product_id, quantity, unit_price) VALUES
    (1, 1, 1, 1, 149.99),
    (2, 1, 7, 1, 48.00),
    (3, 1, 8, 1, 36.50),
    (4, 2, 2, 2, 95.00),
    (5, 2, 6, 1, 54.00),
    (6, 2, 9, 3, 32.00),
    (7, 3, 5, 1, 112.00),
    (8, 3, 11, 1, 79.00),
    (9, 4, 2, 1, 95.00),
    (10, 4, 3, 2, 45.50),
    (11, 5, 2, 1, 95.00),
    (12, 5, 6, 1, 54.00),
    (13, 5, 8, 2, 36.50),
    (14, 6, 6, 1, 54.00),
    (15, 6, 11, 1, 79.00),
    (16, 6, 12, 2, 189.00),
    (17, 7, 6, 1, 54.00),
    (18, 7, 9, 2, 32.00),
    (19, 8, 1, 2, 149.99),
    (20, 8, 3, 1, 45.50),
    (21, 9, 6, 3, 54.00),
    (22, 9, 7, 1, 48.00),
    (23, 10, 7, 2, 48.00),
    (24, 10, 10, 1, 135.00),
    (25, 11, 2, 2, 95.00),
    (26, 11, 4, 2, 68.00),
    (27, 11, 10, 1, 135.00),
    (28, 11, 11, 1, 79.00),
    (29, 12, 1, 1, 149.99),
    (30, 12, 6, 1, 54.00),
    (31, 12, 10, 1, 135.00),
    (32, 12, 12, 2, 189.00),
    (33, 13, 1, 1, 149.99),
    (34, 13, 6, 1, 54.00),
    (35, 14, 1, 2, 149.99),
    (36, 14, 3, 3, 45.50),
    (37, 14, 8, 2, 36.50),
    (38, 14, 9, 2, 32.00),
    (39, 15, 4, 2, 68.00),
    (40, 15, 7, 3, 48.00),
    (41, 16, 2, 1, 95.00),
    (42, 16, 8, 1, 36.50),
    (43, 17, 1, 3, 149.99),
    (44, 17, 6, 2, 54.00),
    (45, 17, 8, 3, 36.50),
    (46, 17, 10, 1, 135.00),
    (47, 18, 7, 1, 48.00),
    (48, 18, 9, 1, 32.00),
    (49, 19, 1, 1, 149.99),
    (50, 19, 11, 1, 79.00),
    (51, 20, 1, 1, 149.99),
    (52, 20, 4, 1, 68.00),
    (53, 20, 7, 1, 48.00),
    (54, 21, 2, 1, 95.00),
    (55, 21, 6, 1, 54.00),
    (56, 21, 7, 2, 48.00),
    (57, 21, 9, 1, 32.00),
    (58, 22, 3, 1, 45.50),
    (59, 22, 11, 1, 79.00),
    (60, 23, 3, 2, 45.50),
    (61, 23, 6, 2, 54.00),
    (62, 23, 9, 1, 32.00),
    (63, 24, 7, 1, 48.00),
    (64, 24, 9, 2, 32.00),
    (65, 24, 12, 1, 189.00),
    (66, 25, 1, 1, 149.99),
    (67, 25, 5, 1, 112.00),
    (68, 26, 6, 1, 54.00),
    (69, 26, 9, 1, 32.00),
    (70, 27, 2, 2, 95.00),
    (71, 27, 6, 2, 54.00),
    (72, 28, 3, 2, 45.50),
    (73, 28, 10, 2, 135.00),
    (74, 28, 11, 1, 79.00),
    (75, 29, 8, 1, 36.50),
    (76, 29, 10, 1, 135.00),
    (77, 29, 12, 1, 189.00),
    (78, 30, 2, 1, 95.00),
    (79, 30, 7, 1, 48.00),
    (80, 30, 8, 1, 36.50),
    (81, 31, 3, 1, 45.50),
    (82, 31, 7, 1, 48.00),
    (83, 32, 2, 2, 95.00),
    (84, 32, 3, 1, 45.50),
    (85, 32, 8, 1, 36.50),
    (86, 32, 9, 2, 32.00),
    (87, 33, 3, 1, 45.50),
    (88, 33, 4, 1, 68.00),
    (89, 34, 1, 1, 149.99),
    (90, 34, 5, 1, 112.00),
    (91, 34, 9, 1, 32.00),
    (92, 35, 4, 2, 68.00),
    (93, 35, 7, 2, 48.00),
    (94, 35, 11, 2, 79.00);

-- ============================================================================
-- STEP 7: INSERT PAYMENT RECORDS (Triggers payment_status updates)
-- ============================================================================

INSERT INTO payments (payment_id, order_id, payment_date, amount, payment_method) VALUES
    (1, 1, '2026-08-05', 234.49, 'credit card'),
    (2, 2, '2026-08-09', 340.00, 'credit card'),
    (3, 3, '2026-08-12', 191.00, 'bank transfer'),
    (4, 4, '2026-08-18', 186.00, 'cash on delivery'),
    (5, 5, '2026-08-21', 222.00, 'bank transfer'),
    (6, 6, '2026-08-27', 511.00, 'bank transfer'),
    (7, 7, '2026-08-30', 118.00, 'credit card'),
    (8, 8, '2026-08-31', 345.48, 'credit card'),
    (9, 9, '2026-09-04', 210.00, 'credit card'),
    (10, 10, '2026-09-06', 231.00, 'credit card'),
    (11, 11, '2026-09-10', 189.00, 'credit card'),
    (12, 11, '2026-09-18', 189.00, 'bank transfer'),
    (13, 11, '2026-09-26', 162.00, 'bank transfer'),
    (14, 12, '2026-09-14', 250.95, 'credit card'),
    (15, 12, '2026-09-22', 250.95, 'bank transfer'),
    (16, 12, '2026-09-30', 215.09, 'bank transfer'),
    (17, 13, '2026-09-18', 71.40, 'credit card'),
    (18, 13, '2026-09-26', 71.40, 'bank transfer'),
    (19, 13, '2026-10-04', 61.19, 'bank transfer'),
    (20, 14, '2026-09-22', 258.07, 'bank transfer'),
    (21, 14, '2026-10-02', 315.41, 'cash on delivery'),
    (22, 15, '2026-09-26', 126.00, 'bank transfer'),
    (23, 15, '2026-10-03', 154.00, 'credit card'),
    (24, 16, '2026-09-28', 59.18, 'credit card'),
    (25, 16, '2026-10-08', 72.32, 'cash on delivery'),
    (26, 17, '2026-09-30', 361.11, 'credit card'),
    (27, 17, '2026-10-10', 441.36, 'cash on delivery'),
    (28, 18, '2026-10-02', 36.00, 'credit card'),
    (29, 18, '2026-10-09', 44.00, 'bank transfer'),
    (30, 19, '2026-10-06', 103.05, 'credit card'),
    (31, 19, '2026-10-20', 125.94, 'bank transfer'),
    (32, 20, '2026-10-10', 119.70, 'credit card'),
    (33, 20, '2026-10-17', 146.29, 'cash on delivery'),
    (34, 21, '2026-10-14', 124.65, 'bank transfer'),
    (35, 21, '2026-10-24', 152.35, 'bank transfer'),
    (36, 22, '2026-10-18', 56.03, 'credit card'),
    (37, 22, '2026-10-28', 68.47, 'credit card'),
    (38, 23, '2026-10-22', 103.95, 'bank transfer'),
    (39, 23, '2026-11-01', 127.05, 'credit card'),
    (40, 24, '2026-10-25', 135.45, 'bank transfer'),
    (41, 24, '2026-11-01', 165.55, 'cash on delivery'),
    (42, 25, '2026-10-28', 104.80, 'credit card'),
    (43, 26, '2026-10-30', 51.60, 'bank transfer'),
    (44, 27, '2026-11-02', 149.00, 'credit card'),
    (45, 28, '2026-11-05', 176.00, 'bank transfer'),
    (46, 29, '2026-11-09', 216.30, 'bank transfer'),
    (47, 30, '2026-11-12', 89.75, 'credit card'),
    (48, 31, '2026-11-17', 56.10, 'credit card'),
    (49, 32, '2026-11-21', 134.40, 'credit card');

-- Set the delivery status once all order lines and payments are loaded.
UPDATE orders SET order_status = 'Delivered' WHERE order_id IN (1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 27, 28, 29);
UPDATE orders SET order_status = 'Shipped' WHERE order_id IN (25, 26, 30, 31, 32);

COMMIT;

-- ============================================================================
-- STEP 8: ANALYTICAL VIEWS (MULTI-TABLE JOINS & ONLY_FULL_GROUP_BY COMPLIANT)
-- ============================================================================

CREATE VIEW v_order_details AS
SELECT
    o.order_id,
    o.order_date,
    c.customer_id,
    c.full_name AS customer_name,
    p.product_id,
    p.product_name,
    cat.category_name,
    od.quantity,
    od.unit_price,
    od.subtotal AS total_price,
    o.order_status,
    o.payment_status
FROM orders o
INNER JOIN customers c ON o.customer_id = c.customer_id
INNER JOIN order_details od ON o.order_id = od.order_id
INNER JOIN products p ON od.product_id = p.product_id
INNER JOIN categories cat ON p.category_id = cat.category_id
WHERE o.order_status <> 'Cancelled';

CREATE VIEW v_daily_sales AS
SELECT
    o.order_date,
    COUNT(o.order_id) AS number_of_orders,
    COUNT(DISTINCT c.customer_id) AS unique_customers,
    SUM(o.total_amount) AS total_revenue,
    ROUND(AVG(o.total_amount), 2) AS avg_order_value
FROM orders o
INNER JOIN customers c ON o.customer_id = c.customer_id
WHERE o.order_status <> 'Cancelled'
GROUP BY o.order_date
ORDER BY o.order_date;

CREATE VIEW v_top_products AS
SELECT
    p.product_id,
    p.product_name,
    cat.category_name,
    p.unit_price AS current_unit_price,
    p.stock_quantity AS remaining_stock,
    COALESCE(SUM(CASE WHEN o.order_status <> 'Cancelled' THEN od.quantity ELSE 0 END), 0) AS total_quantity_sold,
    COALESCE(SUM(CASE WHEN o.order_status <> 'Cancelled' THEN od.subtotal ELSE 0.00 END), 0.00) AS total_revenue
FROM products p
INNER JOIN categories cat ON p.category_id = cat.category_id
LEFT JOIN order_details od ON p.product_id = od.product_id
LEFT JOIN orders o ON od.order_id = o.order_id
GROUP BY p.product_id, p.product_name, cat.category_name, p.unit_price, p.stock_quantity
ORDER BY total_quantity_sold DESC, total_revenue DESC;

CREATE VIEW v_customer_activity AS
SELECT
    c.customer_id,
    c.full_name AS customer_name,
    c.email,
    COUNT(CASE WHEN o.order_status <> 'Cancelled' THEN o.order_id END) AS total_orders,
    COALESCE(SUM(CASE WHEN o.order_status <> 'Cancelled' THEN o.total_amount ELSE 0.00 END), 0.00) AS total_order_value,
    COALESCE(SUM(CASE WHEN o.order_status <> 'Cancelled' THEN COALESCE(pay.paid_amount, 0.00) ELSE 0.00 END), 0.00) AS total_payments_received,
    COUNT(CASE WHEN o.order_status <> 'Cancelled' AND o.payment_status = 'Paid' THEN o.order_id END) AS fully_paid_orders
FROM customers c
LEFT JOIN orders o ON c.customer_id = o.customer_id
LEFT JOIN (
    SELECT order_id, SUM(amount) AS paid_amount
    FROM payments
    GROUP BY order_id
) pay ON o.order_id = pay.order_id
GROUP BY c.customer_id, c.full_name, c.email
ORDER BY total_order_value DESC, total_orders DESC;

-- ============================================================================
-- STEP 9: VERIFICATION QUERIES
-- ============================================================================

SELECT product_id, product_name, unit_price, stock_quantity AS remaining_stock FROM products;
SELECT payment_status, COUNT(*) AS order_count, SUM(total_amount) AS total_value FROM orders GROUP BY payment_status;
SELECT * FROM v_order_details LIMIT 15;
SELECT * FROM v_daily_sales LIMIT 15;
-- Opening inventory comes from the seed snapshot, before any stock deductions.
SELECT p.product_id, p.product_name, p.category_name, p.current_unit_price,
       s.initial_stock, p.remaining_stock, p.total_quantity_sold, p.total_revenue,
       s.initial_stock - p.remaining_stock - p.total_quantity_sold AS seed_stock_difference
FROM v_top_products p
JOIN seed_opening_stock s ON s.product_id = p.product_id
ORDER BY p.total_quantity_sold DESC, p.total_revenue DESC, p.product_id;
DROP TEMPORARY TABLE seed_opening_stock;
SELECT * FROM v_customer_activity LIMIT 10;
CALL sp_monthly_sales_report(2026, 10);
