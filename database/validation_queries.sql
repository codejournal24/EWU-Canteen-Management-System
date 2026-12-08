USE smartcanteen_db;

-- ============================================================================
-- QUERY 1: MULTI-TABLE JOIN (5 Tables)
-- Question: Show complete itemized receipts for all COMPLETED orders.
-- ============================================================================
SELECT
    o.token_number,
    u.card_uid,
    u.full_name,
    c.category_name,
    m.item_name,
    oi.quantity,
    oi.price_at_order,
    (oi.quantity * oi.price_at_order) AS line_total,
    o.order_time
FROM Orders o
JOIN Users u ON o.user_id = u.user_id
JOIN Order_Items oi ON o.order_id = oi.order_id
JOIN Menu_Items m ON oi.item_id = m.item_id
JOIN Categories c ON m.category_id = c.category_id
WHERE o.order_status = 'COMPLETED'
ORDER BY o.order_time DESC;


-- ============================================================================
-- QUERY 2: AGGREGATION (GROUP BY + HAVING)
-- Question: Which menu categories generated more than 150 BDT in completed sales?
-- ============================================================================
SELECT
    c.category_name,
    SUM(oi.quantity) AS total_units_sold,
    SUM(oi.quantity * oi.price_at_order) AS total_revenue
FROM Categories c
JOIN Menu_Items m ON c.category_id = m.category_id
JOIN Order_Items oi ON m.item_id = oi.item_id
JOIN Orders o ON oi.order_id = o.order_id
WHERE o.order_status = 'COMPLETED'
GROUP BY c.category_name
HAVING SUM(oi.quantity * oi.price_at_order) > 150.00
ORDER BY total_revenue DESC;


-- ============================================================================
-- QUERY 3: SUBQUERY
-- Question: Which students and faculty spent more than the average customer?
-- ============================================================================
SELECT
    u.card_uid,
    u.full_name,
    u.role,
    SUM(o.total_amount) AS total_spent
FROM Users u
JOIN Orders o ON u.user_id = o.user_id
WHERE o.order_status = 'COMPLETED'
GROUP BY u.user_id, u.card_uid, u.full_name, u.role
HAVING SUM(o.total_amount) > (
    SELECT AVG(customer_total)
    FROM (
        SELECT SUM(total_amount) AS customer_total
        FROM Orders
        WHERE order_status = 'COMPLETED'
        GROUP BY user_id
    ) AS avg_calc
)
ORDER BY total_spent DESC;


-- ============================================================================
-- QUERY 4: COMMON TABLE EXPRESSION (CTE)
-- Question: What is the daily order volume and revenue, highlighting busy days?
-- ============================================================================
WITH DailySales AS (
    SELECT
        DATE(order_time) AS sale_date,
        COUNT(order_id) AS completed_orders,
        SUM(total_amount) AS daily_revenue
    FROM Orders
    WHERE order_status = 'COMPLETED'
    GROUP BY DATE(order_time)
)
SELECT
    sale_date,
    completed_orders,
    daily_revenue,
    CASE
        WHEN daily_revenue >= 300 THEN 'Peak Day'
        ELSE 'Normal Day'
    END AS traffic_level
FROM DailySales
ORDER BY sale_date;


-- ============================================================================
-- QUERY 5: WINDOW FUNCTION (RANK OVER PARTITION)
-- Question: Rank menu items by revenue within each food category.
-- ============================================================================
SELECT
    c.category_name,
    m.item_name,
    SUM(oi.quantity * oi.price_at_order) AS item_revenue,
    RANK() OVER (
        PARTITION BY c.category_name
        ORDER BY SUM(oi.quantity * oi.price_at_order) DESC
    ) AS category_rank
FROM Menu_Items m
JOIN Categories c ON m.category_id = c.category_id
JOIN Order_Items oi ON m.item_id = oi.item_id
JOIN Orders o ON oi.order_id = o.order_id
WHERE o.order_status = 'COMPLETED'
GROUP BY c.category_name, m.item_name
ORDER BY c.category_name, category_rank;


-- ============================================================================
-- QUERY 6: AUDIT & INVENTORY MONITORING (LEFT JOIN + TRIGGER EVIDENCE)
-- Question: List all menu items with their current stock and latest audit log.
-- ============================================================================
SELECT
    m.item_id,
    m.item_name,
    m.unit_price,
    m.stock_qty,
    COALESCE(a.action_type, 'NO CHANGES') AS last_audit_action,
    a.old_stock,
    a.new_stock,
    a.changed_at
FROM Menu_Items m
LEFT JOIN Menu_Audit a
    ON a.audit_id = (
        SELECT MAX(a2.audit_id)
        FROM Menu_Audit a2
        WHERE a2.item_id = m.item_id
    )
ORDER BY m.stock_qty ASC;