-- ============================================================================
-- EWU SmartCanteen (CSE302 Group-4) — Master Database Script
-- Authentic EWU Student IDs & Faculty Initials (@ewubd.edu / @std.ewubd.edu)
-- 7 Tables, All 5 Constraint Types, 2 Triggers, 2 ACID Stored Procedures
-- ============================================================================

DROP DATABASE IF EXISTS smartcanteen_db;
CREATE DATABASE smartcanteen_db;
USE smartcanteen_db;

-- ----------------------------------------------------------------------------
-- 1. TABLES & INTEGRITY CONSTRAINTS (3NF + Deliberate Denormalization)
-- ----------------------------------------------------------------------------

CREATE TABLE Users (
    user_id INT AUTO_INCREMENT PRIMARY KEY,
    card_uid VARCHAR(30) NOT NULL UNIQUE,       -- EWU Student ID (2024-3-60-499) or Faculty Initial (ANTU, MI, TJ)
    full_name VARCHAR(100) NOT NULL,
    email VARCHAR(100) NOT NULL UNIQUE,
    password_hash VARCHAR(255) NOT NULL,
    role ENUM('STUDENT', 'FACULTY', 'ADMIN') NOT NULL DEFAULT 'STUDENT',
    wallet_balance DECIMAL(10,2) NOT NULL DEFAULT 0.00,
    created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CHECK (wallet_balance >= 0),
    CHECK (email LIKE '%@ewubd.edu' OR email LIKE '%@std.ewubd.edu')
);

CREATE TABLE Categories (
    category_id INT AUTO_INCREMENT PRIMARY KEY,
    category_name VARCHAR(50) NOT NULL UNIQUE,
    description VARCHAR(200)
);

CREATE TABLE Menu_Items (
    item_id INT AUTO_INCREMENT PRIMARY KEY,
    category_id INT NOT NULL,
    item_name VARCHAR(100) NOT NULL UNIQUE,
    unit_price DECIMAL(10,2) NOT NULL,
    stock_qty INT NOT NULL DEFAULT 0,
    is_available BOOLEAN NOT NULL DEFAULT TRUE,
    CHECK (unit_price > 0),
    CHECK (stock_qty >= 0),
    FOREIGN KEY (category_id) REFERENCES Categories(category_id)
        ON DELETE RESTRICT ON UPDATE CASCADE
);

CREATE TABLE Orders (
    order_id INT AUTO_INCREMENT PRIMARY KEY,
    user_id INT NOT NULL,
    token_number VARCHAR(20) NOT NULL UNIQUE,
    total_amount DECIMAL(10,2) NOT NULL DEFAULT 0.00,
    order_status ENUM('PENDING', 'READY', 'COMPLETED', 'CANCELLED') NOT NULL DEFAULT 'PENDING',
    order_time TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CHECK (total_amount >= 0),
    FOREIGN KEY (user_id) REFERENCES Users(user_id)
        ON DELETE RESTRICT ON UPDATE CASCADE
);

CREATE TABLE Order_Items (
    order_id INT NOT NULL,
    item_id INT NOT NULL,
    quantity INT NOT NULL,
    price_at_order DECIMAL(10,2) NOT NULL,
    PRIMARY KEY (order_id, item_id),
    CHECK (quantity > 0),
    CHECK (price_at_order > 0),
    FOREIGN KEY (order_id) REFERENCES Orders(order_id)
        ON DELETE CASCADE ON UPDATE CASCADE,
    FOREIGN KEY (item_id) REFERENCES Menu_Items(item_id)
        ON DELETE RESTRICT ON UPDATE CASCADE
);

CREATE TABLE Wallet_Transactions (
    txn_id INT AUTO_INCREMENT PRIMARY KEY,
    card_uid VARCHAR(30) NOT NULL,
    order_id INT NULL,
    txn_type ENUM('RECHARGE', 'PURCHASE', 'REFUND') NOT NULL,
    amount DECIMAL(10,2) NOT NULL,
    txn_time TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CHECK (amount > 0),
    FOREIGN KEY (card_uid) REFERENCES Users(card_uid)
        ON DELETE RESTRICT ON UPDATE CASCADE,
    FOREIGN KEY (order_id) REFERENCES Orders(order_id)
        ON DELETE SET NULL ON UPDATE CASCADE
);

CREATE TABLE Menu_Audit (
    audit_id INT AUTO_INCREMENT PRIMARY KEY,
    item_id INT NOT NULL,
    item_name VARCHAR(100) NOT NULL,
    old_price DECIMAL(10,2),
    new_price DECIMAL(10,2),
    old_stock INT,
    new_stock INT,
    action_type VARCHAR(20) NOT NULL,
    changed_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP
);

-- ----------------------------------------------------------------------------
-- 2. TRIGGERS (Business Rule Enforcement & Lab 08 Audit Logging)
-- ----------------------------------------------------------------------------

DELIMITER //

CREATE TRIGGER trg_check_stock_before_order_item
BEFORE INSERT ON Order_Items
FOR EACH ROW
BEGIN
    DECLARE v_stock INT;
    DECLARE v_available BOOLEAN;

    SELECT stock_qty, is_available INTO v_stock, v_available
    FROM Menu_Items
    WHERE item_id = NEW.item_id;

    IF v_available = FALSE THEN
        SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'Order rejected: Selected menu item is currently unavailable.';
    END IF;

    IF v_stock < NEW.quantity THEN
        SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'Order rejected: Insufficient stock for this menu item.';
    END IF;
END //

CREATE TRIGGER trg_audit_menu_update
AFTER UPDATE ON Menu_Items
FOR EACH ROW
BEGIN
    IF OLD.unit_price <> NEW.unit_price OR OLD.stock_qty <> NEW.stock_qty THEN
        INSERT INTO Menu_Audit (
            item_id, item_name, old_price, new_price, old_stock, new_stock, action_type
        )
        VALUES (
            OLD.item_id, NEW.item_name, OLD.unit_price, NEW.unit_price,
            OLD.stock_qty, NEW.stock_qty, 'UPDATE'
        );
    END IF;
END //

-- ----------------------------------------------------------------------------
-- 3. STORED PROCEDURES (Atomic ACID RFID Checkout & Refund)
-- ----------------------------------------------------------------------------

CREATE PROCEDURE sp_rfid_checkout(
    IN p_order_id INT,
    IN p_card_uid VARCHAR(30)
)
BEGIN
    DECLARE v_order_user_id INT DEFAULT NULL;
    DECLARE v_total DECIMAL(10,2) DEFAULT 0.00;
    DECLARE v_status VARCHAR(20) DEFAULT NULL;
    DECLARE v_card_user_id INT DEFAULT NULL;
    DECLARE v_balance DECIMAL(10,2) DEFAULT 0.00;
    DECLARE v_shortage_count INT DEFAULT 0;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    START TRANSACTION;

    SELECT user_id, total_amount, order_status
    INTO v_order_user_id, v_total, v_status
    FROM Orders
    WHERE order_id = p_order_id
    FOR UPDATE;

    IF v_status IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Checkout failed: Order not found.';
    END IF;

    IF v_status NOT IN ('PENDING', 'READY') THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Checkout failed: Order is already completed or cancelled.';
    END IF;

    SELECT user_id, wallet_balance
    INTO v_card_user_id, v_balance
    FROM Users
    WHERE card_uid = p_card_uid
    FOR UPDATE;

    IF v_card_user_id IS NULL OR v_card_user_id <> v_order_user_id THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Checkout failed: RFID card does not match order owner.';
    END IF;

    IF v_balance < v_total THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Checkout failed: Insufficient wallet balance.';
    END IF;

    SELECT COUNT(*) INTO v_shortage_count
    FROM Order_Items oi
    JOIN Menu_Items mi ON oi.item_id = mi.item_id
    WHERE oi.order_id = p_order_id AND mi.stock_qty < oi.quantity;

    IF v_shortage_count > 0 THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Checkout failed: One or more items are out of stock.';
    END IF;

    UPDATE Users
    SET wallet_balance = wallet_balance - v_total
    WHERE user_id = v_card_user_id;

    UPDATE Menu_Items mi
    JOIN Order_Items oi ON mi.item_id = oi.item_id
    SET mi.stock_qty = mi.stock_qty - oi.quantity
    WHERE oi.order_id = p_order_id;

    UPDATE Orders
    SET order_status = 'COMPLETED'
    WHERE order_id = p_order_id;

    INSERT INTO Wallet_Transactions (card_uid, order_id, txn_type, amount)
    VALUES (p_card_uid, p_order_id, 'PURCHASE', v_total);

    COMMIT;
END //

CREATE PROCEDURE sp_refund_order(IN p_order_id INT)
BEGIN
    DECLARE v_user_id INT DEFAULT NULL;
    DECLARE v_card_uid VARCHAR(30) DEFAULT NULL;
    DECLARE v_total DECIMAL(10,2) DEFAULT 0.00;
    DECLARE v_status VARCHAR(20) DEFAULT NULL;

    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        ROLLBACK;
        RESIGNAL;
    END;

    START TRANSACTION;

    SELECT o.user_id, u.card_uid, o.total_amount, o.order_status
    INTO v_user_id, v_card_uid, v_total, v_status
    FROM Orders o
    JOIN Users u ON o.user_id = u.user_id
    WHERE o.order_id = p_order_id
    FOR UPDATE;

    IF v_status IS NULL THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Refund failed: Order not found.';
    END IF;

    IF v_status <> 'COMPLETED' THEN
        SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Refund failed: Only COMPLETED orders can be refunded.';
    END IF;

    UPDATE Users
    SET wallet_balance = wallet_balance + v_total
    WHERE user_id = v_user_id;

    UPDATE Menu_Items mi
    JOIN Order_Items oi ON mi.item_id = oi.item_id
    SET mi.stock_qty = mi.stock_qty + oi.quantity
    WHERE oi.order_id = p_order_id;

    UPDATE Orders
    SET order_status = 'CANCELLED'
    WHERE order_id = p_order_id;

    INSERT INTO Wallet_Transactions (card_uid, order_id, txn_type, amount)
    VALUES (v_card_uid, p_order_id, 'REFUND', v_total);

    COMMIT;
END //

DELIMITER ;

-- ----------------------------------------------------------------------------
-- 4. AUTHENTIC EWU SEED DATA (Students + Faculty Initials @ewubd.edu)
-- ----------------------------------------------------------------------------

INSERT INTO Categories (category_name, description) VALUES
('Main Meals', 'Rice, tehari, khichuri, and heavy lunch plates'),
('Snacks', 'Quick bites between lectures'),
('Beverages', 'Tea, coffee, and cold drinks'),
('Desserts', 'Sweets and bakery items'),
('Combo Packs', 'Discounted student meal combos');

INSERT INTO Users (card_uid, full_name, email, password_hash, role, wallet_balance) VALUES
('ADM-01',        'Canteen Manager', 'canteen.admin@ewubd.edu',      'SEED_PENDING_HASH', 'ADMIN',   0.00),
('ANTU',          'Antu Chowdhury',  'antu.chowdhury@ewubd.edu',     'SEED_PENDING_HASH', 'FACULTY', 1200.00),
('2024-3-60-499', 'Mahmudul Hasan',  '2024-3-60-499@std.ewubd.edu',  'SEED_PENDING_HASH', 'STUDENT', 450.00),
('2023-1-10-122', 'Nusrat Jahan',    '2023-1-10-122@std.ewubd.edu',  'SEED_PENDING_HASH', 'STUDENT', 320.00),
('2024-2-80-211', 'Sajid Rahman',    '2024-2-80-211@std.ewubd.edu',  'SEED_PENDING_HASH', 'STUDENT', 80.00),
('2023-3-33-088', 'Farhana Islam',   '2023-3-33-088@std.ewubd.edu',  'SEED_PENDING_HASH', 'STUDENT', 600.00),
('2024-1-40-154', 'Rafiq Ahmed',     '2024-1-40-154@std.ewubd.edu',  'SEED_PENDING_HASH', 'STUDENT', 250.00),
('MI',            'Maheen Islam',    'maheen.islam@ewubd.edu',       'SEED_PENDING_HASH', 'FACULTY', 950.00),
('TJ',            'Tajked Jabed',    'tajkeed.jabed@ewubd.edu',      'SEED_PENDING_HASH', 'FACULTY', 1100.00),
('2024-3-60-112', 'Tanvir Hossain',  '2024-3-60-112@std.ewubd.edu',  'SEED_PENDING_HASH', 'STUDENT', 350.00),
('2023-2-60-205', 'Tasnim Akter',    '2023-2-60-205@std.ewubd.edu',  'SEED_PENDING_HASH', 'STUDENT', 500.00),
('2024-1-50-318', 'Mehedi Hasan',    '2024-1-50-318@std.ewubd.edu',  'SEED_PENDING_HASH', 'STUDENT', 150.00),
('2022-3-60-074', 'Sadia Afrin',     '2022-3-60-074@std.ewubd.edu',  'SEED_PENDING_HASH', 'STUDENT', 420.00),
('2025-1-60-041', 'Nafis Chowdhury', '2025-1-60-041@std.ewubd.edu',  'SEED_PENDING_HASH', 'STUDENT', 200.00);

INSERT INTO Menu_Items (category_id, item_name, unit_price, stock_qty, is_available) VALUES
(1, 'Chicken Tehari',    120.00, 35, TRUE),
(1, 'Beef Khichuri',     150.00, 25, TRUE),
(1, 'Egg Fried Rice',    110.00, 30, TRUE),
(2, 'Singara',            15.00, 60, TRUE),
(2, 'Chicken Samosa',     25.00, 45, TRUE),
(3, 'Cold Coffee',        60.00, 20, TRUE),
(3, 'Fresh Lemon Juice',  30.00, 40, TRUE),
(4, 'Caramel Pudding',    50.00, 15, TRUE);

INSERT INTO Orders (user_id, token_number, total_amount, order_status, order_time) VALUES
(2, 'TKN-1001', 150.00, 'COMPLETED', '2026-12-01 11:45:00'),
(3, 'TKN-1002', 210.00, 'COMPLETED', '2026-12-01 12:10:00'),
(4, 'TKN-1003', 90.00,  'COMPLETED', '2026-12-02 12:30:00'),
(5, 'TKN-1004', 160.00, 'COMPLETED', '2026-12-02 13:05:00'),
(6, 'TKN-1005', 80.00,  'COMPLETED', '2026-12-03 11:50:00'),
(2, 'TKN-1006', 150.00, 'COMPLETED', '2026-12-03 12:40:00'),
(3, 'TKN-1007', 180.00, 'READY',     '2026-12-05 12:00:00'),
(4, 'TKN-1008', 140.00, 'PENDING',   '2026-12-05 12:15:00'),
(5, 'TKN-1009', 170.00, 'PENDING',   '2026-12-05 12:20:00'),
(6, 'TKN-1010', 120.00, 'CANCELLED', '2026-12-04 13:00:00'),
(8, 'TKN-1011', 180.00, 'COMPLETED', '2026-12-04 12:15:00'),
(9, 'TKN-1012', 170.00, 'COMPLETED', '2026-12-04 13:10:00');

INSERT INTO Order_Items (order_id, item_id, quantity, price_at_order) VALUES
(1, 1, 1, 120.00), (1, 7, 1, 30.00),
(2, 2, 1, 150.00), (2, 6, 1, 60.00),
(3, 4, 2, 15.00),  (3, 6, 1, 60.00),
(4, 3, 1, 110.00), (4, 8, 1, 50.00),
(5, 5, 2, 25.00),  (5, 7, 1, 30.00),
(6, 1, 1, 120.00), (6, 4, 2, 15.00),
(7, 1, 1, 120.00), (7, 6, 1, 60.00),
(8, 3, 1, 110.00), (8, 4, 2, 15.00),
(9, 1, 1, 120.00), (9, 8, 1, 50.00),
(10, 6, 2, 60.00),
(11, 2, 1, 150.00), (11, 7, 1, 30.00),
(12, 1, 1, 120.00), (12, 8, 1, 50.00);

INSERT INTO Wallet_Transactions (card_uid, order_id, txn_type, amount, txn_time) VALUES
('ANTU',          NULL, 'RECHARGE', 1500.00, '2026-12-01 09:00:00'),
('2024-3-60-499', NULL, 'RECHARGE', 660.00,  '2026-12-01 09:15:00'),
('2023-1-10-122', NULL, 'RECHARGE', 410.00,  '2026-12-01 09:30:00'),
('2024-2-80-211', NULL, 'RECHARGE', 240.00,  '2026-12-01 10:00:00'),
('2023-3-33-088', NULL, 'RECHARGE', 680.00,  '2026-12-01 10:15:00'),
('2024-1-40-154', NULL, 'RECHARGE', 250.00,  '2026-12-01 10:20:00'),
('MI',            NULL, 'RECHARGE', 1130.00, '2026-12-01 10:30:00'),
('TJ',            NULL, 'RECHARGE', 1270.00, '2026-12-01 10:45:00'),
('2024-3-60-112', NULL, 'RECHARGE', 350.00,  '2026-12-01 10:50:00'),
('2023-2-60-205', NULL, 'RECHARGE', 500.00,  '2026-12-01 10:55:00'),
('2024-1-50-318', NULL, 'RECHARGE', 150.00,  '2026-12-01 11:00:00'),
('2022-3-60-074', NULL, 'RECHARGE', 420.00,  '2026-12-01 11:05:00'),
('2025-1-60-041', NULL, 'RECHARGE', 200.00,  '2026-12-01 11:10:00'),
('ANTU',          1,    'PURCHASE', 150.00,  '2026-12-01 11:50:00'),
('2024-3-60-499', 2,    'PURCHASE', 210.00,  '2026-12-01 12:15:00'),
('2023-1-10-122', 3,    'PURCHASE', 90.00,   '2026-12-02 12:35:00'),
('2024-2-80-211', 4,    'PURCHASE', 160.00,  '2026-12-02 13:10:00'),
('2023-3-33-088', 5,    'PURCHASE', 80.00,   '2026-12-03 11:55:00'),
('ANTU',          6,    'PURCHASE', 150.00,  '2026-12-03 12:45:00'),
('2023-3-33-088', 10,   'REFUND',   120.00,  '2026-12-04 13:10:00'),
('MI',            11,   'PURCHASE', 180.00,  '2026-12-04 12:20:00'),
('TJ',            12,   'PURCHASE', 170.00,  '2026-12-04 13:15:00');