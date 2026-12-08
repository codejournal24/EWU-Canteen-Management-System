from functools import wraps
import random
import bcrypt
import mysql.connector
from flask import Flask, render_template, request, redirect, url_for, session, flash
from db_connect import get_db_connection

app = Flask(__name__)
app.secret_key = "ewu_smartcanteen_cse302_secret_key"


# ----------------------------------------------------------------------------
# STARTUP HELPER: Hash placeholder seed passwords with bcrypt once
# Default password for all seeded EWU accounts: password123
# ----------------------------------------------------------------------------
def init_seed_passwords():
    conn = get_db_connection()
    cursor = conn.cursor()
    try:
        cursor.execute("SELECT user_id FROM Users WHERE password_hash = %s", ("SEED_PENDING_HASH",))
        rows = cursor.fetchall()
        if rows:
            hashed = bcrypt.hashpw(b"password123", bcrypt.gensalt()).decode("utf-8")
            cursor.execute(
                "UPDATE Users SET password_hash = %s WHERE password_hash = %s",
                (hashed, "SEED_PENDING_HASH")
            )
            conn.commit()
            print(f"[INIT] Hashed {len(rows)} seeded user passwords with bcrypt (default: password123).")
    finally:
        cursor.close()
        conn.close()


# ----------------------------------------------------------------------------
# AUTHENTICATION & ROLE-BASED ACCESS DECORATORS
# ----------------------------------------------------------------------------
def login_required(f):
    @wraps(f)
    def decorated(*args, **kwargs):
        if "user_id" not in session:
            flash("Please log in to continue.", "warning")
            return redirect(url_for("login"))
        return f(*args, **kwargs)
    return decorated


def admin_required(f):
    @wraps(f)
    def decorated(*args, **kwargs):
        if "user_id" not in session:
            flash("Please log in to continue.", "warning")
            return redirect(url_for("login"))
        if session.get("role") != "ADMIN":
            flash("Access denied: Admin privileges required.", "danger")
            return redirect(url_for("student_dashboard"))
        return f(*args, **kwargs)
    return decorated


# ----------------------------------------------------------------------------
# PUBLIC & AUTH ROUTES (LOGIN / REGISTER / LOGOUT)
# ----------------------------------------------------------------------------
@app.route("/")
def index():
    if "user_id" in session:
        if session.get("role") == "ADMIN":
            return redirect(url_for("admin_dashboard"))
        return redirect(url_for("student_dashboard"))
    return redirect(url_for("login"))


@app.route("/login", methods=["GET", "POST"])
def login():
    if request.method == "POST":
        email = request.form.get("email", "").strip()
        password = request.form.get("password", "").encode("utf-8")

        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        try:
            cursor.execute(
                "SELECT user_id, card_uid, full_name, email, password_hash, role FROM Users WHERE email = %s",
                (email,)
            )
            user = cursor.fetchone()

            if user and bcrypt.checkpw(password, user["password_hash"].encode("utf-8")):
                session["user_id"] = user["user_id"]
                session["card_uid"] = user["card_uid"]
                session["full_name"] = user["full_name"]
                session["role"] = user["role"]
                session["cart"] = {}
                flash(f"Welcome back, {user['full_name']}!", "success")
                return redirect(url_for("admin_dashboard" if user["role"] == "ADMIN" else "student_dashboard"))
            else:
                flash("Invalid email or password.", "danger")
        finally:
            cursor.close()
            conn.close()

    return render_template("login.html")


@app.route("/register", methods=["GET", "POST"])
def register():
    if request.method == "POST":
        card_uid = request.form.get("card_uid", "").strip().upper()
        full_name = request.form.get("full_name", "").strip()
        email = request.form.get("email", "").strip().lower()
        role = request.form.get("role", "STUDENT").strip().upper()
        password = request.form.get("password", "")

        if role not in ("STUDENT", "FACULTY"):
            role = "STUDENT"

        if not card_uid or not full_name or not email or len(password) < 6:
            flash("All fields are required and password must be at least 6 characters.", "danger")
            return redirect(url_for("register"))

        pw_hash = bcrypt.hashpw(password.encode("utf-8"), bcrypt.gensalt()).decode("utf-8")

        conn = get_db_connection()
        cursor = conn.cursor()
        try:
            cursor.execute(
                """INSERT INTO Users (card_uid, full_name, email, password_hash, role, wallet_balance)
                   VALUES (%s, %s, %s, %s, %s, 0.00)""",
                (card_uid, full_name, email, pw_hash, role)
            )
            conn.commit()
            flash("Account created! Please log in.", "success")
            return redirect(url_for("login"))
        except mysql.connector.Error as err:
            conn.rollback()
            flash(f"Registration failed: {err.msg}", "danger")
        finally:
            cursor.close()
            conn.close()

    return render_template("register.html")


@app.route("/logout")
def logout():
    session.clear()
    flash("You have been logged out.", "info")
    return redirect(url_for("login"))


# ----------------------------------------------------------------------------
# STUDENT / FACULTY PORTAL & CART ROUTES
# ----------------------------------------------------------------------------
@app.route("/dashboard")
@login_required
def student_dashboard():
    category_filter = request.args.get("category_id", "").strip()
    conn = get_db_connection()
    cursor = conn.cursor(dictionary=True)
    try:
        cursor.execute(
            "SELECT user_id, card_uid, full_name, email, role, wallet_balance FROM Users WHERE user_id = %s",
            (session["user_id"],)
        )
        user = cursor.fetchone()

        cursor.execute("SELECT category_id, category_name FROM Categories ORDER BY category_name")
        categories = cursor.fetchall()

        if category_filter.isdigit():
            cursor.execute(
                """SELECT m.*, c.category_name
                   FROM Menu_Items m
                   JOIN Categories c ON m.category_id = c.category_id
                   WHERE m.category_id = %s
                   ORDER BY m.item_name""",
                (int(category_filter),)
            )
        else:
            cursor.execute(
                """SELECT m.*, c.category_name
                   FROM Menu_Items m
                   JOIN Categories c ON m.category_id = c.category_id
                   ORDER BY c.category_name, m.item_name"""
            )
        menu_items = cursor.fetchall()

        # Build live cart details from session
        raw_cart = session.get("cart", {})
        cart_items = []
        cart_total = 0.0
        if raw_cart:
            ids = [int(k) for k in raw_cart.keys() if str(k).isdigit()]
            if ids:
                placeholders = ",".join(["%s"] * len(ids))
                cursor.execute(
                    f"SELECT item_id, item_name, unit_price, stock_qty FROM Menu_Items WHERE item_id IN ({placeholders})",
                    tuple(ids)
                )
                db_items = {row["item_id"]: row for row in cursor.fetchall()}
                for item_id_str, qty in raw_cart.items():
                    iid = int(item_id_str)
                    if iid in db_items and qty > 0:
                        row = db_items[iid]
                        subtotal = float(row["unit_price"]) * qty
                        cart_total += subtotal
                        cart_items.append({
                            "item_id": iid,
                            "item_name": row["item_name"],
                            "unit_price": float(row["unit_price"]),
                            "quantity": qty,
                            "subtotal": subtotal
                        })

        cursor.execute(
            """SELECT o.*, GROUP_CONCAT(CONCAT(m.item_name, ' x', oi.quantity) SEPARATOR ', ') AS items_summary
               FROM Orders o
               LEFT JOIN Order_Items oi ON o.order_id = oi.order_id
               LEFT JOIN Menu_Items m ON oi.item_id = m.item_id
               WHERE o.user_id = %s
               GROUP BY o.order_id
               ORDER BY o.order_time DESC""",
            (session["user_id"],)
        )
        my_orders = cursor.fetchall()

        cursor.execute(
            """SELECT txn_id, order_id, txn_type, amount, txn_time
               FROM Wallet_Transactions
               WHERE card_uid = %s
               ORDER BY txn_time DESC LIMIT 15""",
            (user["card_uid"],)
        )
        transactions = cursor.fetchall()

        return render_template(
            "student_dashboard.html",
            user=user,
            categories=categories,
            selected_category=category_filter,
            menu_items=menu_items,
            cart_items=cart_items,
            cart_total=cart_total,
            my_orders=my_orders,
            transactions=transactions
        )
    finally:
        cursor.close()
        conn.close()


@app.route("/cart/add", methods=["POST"])
@login_required
def cart_add():
    item_id = request.form.get("item_id", type=int)
    quantity = request.form.get("quantity", type=int)

    if not item_id or not quantity or quantity <= 0:
        flash("Please enter a quantity of at least 1.", "danger")
        return redirect(url_for("student_dashboard"))

    cart = session.get("cart", {})
    key = str(item_id)
    cart[key] = cart.get(key, 0) + quantity
    session["cart"] = cart
    session.modified = True
    flash("Item added to your pre-order cart.", "success")
    return redirect(url_for("student_dashboard", category_id=request.form.get("category_id", "")))


@app.route("/cart/remove/<int:item_id>", methods=["POST"])
@login_required
def cart_remove(item_id):
    cart = session.get("cart", {})
    cart.pop(str(item_id), None)
    session["cart"] = cart
    session.modified = True
    flash("Item removed from cart.", "info")
    return redirect(url_for("student_dashboard"))


@app.route("/cart/clear", methods=["POST"])
@login_required
def cart_clear():
    session["cart"] = {}
    session.modified = True
    flash("Cart cleared.", "info")
    return redirect(url_for("student_dashboard"))


@app.route("/cart/checkout", methods=["POST"])
@login_required
def cart_checkout():
    raw_cart = session.get("cart", {})
    if not raw_cart:
        flash("Your cart is empty. Add items before placing an order.", "warning")
        return redirect(url_for("student_dashboard"))

    conn = get_db_connection()
    cursor = conn.cursor(dictionary=True)
    try:
        ids = [int(k) for k in raw_cart.keys() if str(k).isdigit()]
        placeholders = ",".join(["%s"] * len(ids))
        cursor.execute(
            f"SELECT item_id, unit_price FROM Menu_Items WHERE item_id IN ({placeholders})",
            tuple(ids)
        )
        price_map = {row["item_id"]: float(row["unit_price"]) for row in cursor.fetchall()}

        total_amount = 0.0
        order_lines = []
        for k, qty in raw_cart.items():
            iid = int(k)
            if iid in price_map and qty > 0:
                price = price_map[iid]
                total_amount += price * qty
                order_lines.append((iid, qty, price))

        if not order_lines:
            flash("No valid items in cart.", "danger")
            return redirect(url_for("student_dashboard"))

        # End implicit read transaction cleanly before write transaction
        if conn.in_transaction:
            conn.commit()
        conn.start_transaction()

        token_number = f"TKN-{random.randint(2000, 9999)}"
        cursor.execute(
            """INSERT INTO Orders (user_id, token_number, total_amount, order_status)
               VALUES (%s, %s, %s, 'PENDING')""",
            (session["user_id"], token_number, total_amount)
        )
        order_id = cursor.lastrowid

        # Fires trg_check_stock_before_order_item for EVERY item in the cart
        for iid, qty, price in order_lines:
            cursor.execute(
                """INSERT INTO Order_Items (order_id, item_id, quantity, price_at_order)
                   VALUES (%s, %s, %s, %s)""",
                (order_id, iid, qty, price)
            )

        conn.commit()
        session["cart"] = {}
        session.modified = True
        flash(f"Pre-order confirmed! Token Number: {token_number} (Total: {total_amount:.2f} BDT).", "success")
    except mysql.connector.Error as err:
        conn.rollback()
        flash(f"Order rejected by database: {err.msg}", "danger")
    finally:
        cursor.close()
        conn.close()

    return redirect(url_for("student_dashboard"))


@app.route("/order/cancel/<int:order_id>", methods=["POST"])
@login_required
def cancel_order(order_id):
    conn = get_db_connection()
    cursor = conn.cursor()
    try:
        cursor.execute(
            """UPDATE Orders
               SET order_status = 'CANCELLED'
               WHERE order_id = %s AND user_id = %s AND order_status = 'PENDING'""",
            (order_id, session["user_id"])
        )
        conn.commit()
        if cursor.rowcount > 0:
            flash("Pending order cancelled.", "info")
        else:
            flash("Only your own PENDING orders can be cancelled.", "warning")
    finally:
        cursor.close()
        conn.close()

    return redirect(url_for("student_dashboard"))


@app.route("/profile/update", methods=["POST"])
@login_required
def update_profile():
    full_name = request.form.get("full_name", "").strip()
    if not full_name:
        flash("Full name cannot be empty.", "danger")
        return redirect(url_for("student_dashboard"))

    conn = get_db_connection()
    cursor = conn.cursor()
    try:
        cursor.execute("UPDATE Users SET full_name = %s WHERE user_id = %s", (full_name, session["user_id"]))
        conn.commit()
        session["full_name"] = full_name
        flash("Profile updated.", "success")
    finally:
        cursor.close()
        conn.close()

    return redirect(url_for("student_dashboard"))


# ----------------------------------------------------------------------------
# ADMIN / CANTEEN OPERATOR PORTAL ROUTES
# ----------------------------------------------------------------------------
@app.route("/admin")
@admin_required
def admin_dashboard():
    conn = get_db_connection()
    cursor = conn.cursor(dictionary=True)
    try:
        cursor.execute("SELECT * FROM Categories ORDER BY category_name")
        categories = cursor.fetchall()

        cursor.execute(
            """SELECT m.*, c.category_name
               FROM Menu_Items m
               JOIN Categories c ON m.category_id = c.category_id
               ORDER BY m.item_id"""
        )
        menu_items = cursor.fetchall()

        cursor.execute(
            """SELECT o.*, u.card_uid, u.full_name, u.wallet_balance,
                      GROUP_CONCAT(CONCAT(m.item_name, ' x', oi.quantity) SEPARATOR ', ') AS items_summary
               FROM Orders o
               JOIN Users u ON o.user_id = u.user_id
               LEFT JOIN Order_Items oi ON o.order_id = oi.order_id
               LEFT JOIN Menu_Items m ON oi.item_id = m.item_id
               GROUP BY o.order_id
               ORDER BY FIELD(o.order_status, 'PENDING', 'READY', 'COMPLETED', 'CANCELLED'), o.order_time DESC"""
        )
        orders = cursor.fetchall()

        cursor.execute(
            "SELECT user_id, card_uid, full_name, email, role, wallet_balance FROM Users ORDER BY role, full_name"
        )
        users = cursor.fetchall()

        cursor.execute("SELECT * FROM Menu_Audit ORDER BY changed_at DESC LIMIT 15")
        audit_logs = cursor.fetchall()

        return render_template(
            "admin_dashboard.html",
            categories=categories,
            menu_items=menu_items,
            orders=orders,
            users=users,
            audit_logs=audit_logs
        )
    finally:
        cursor.close()
        conn.close()


@app.route("/admin/menu/add", methods=["POST"])
@admin_required
def admin_add_menu():
    category_id = request.form.get("category_id", type=int)
    item_name = request.form.get("item_name", "").strip()
    unit_price = request.form.get("unit_price", type=float)
    stock_qty = request.form.get("stock_qty", type=int)

    conn = get_db_connection()
    cursor = conn.cursor()
    try:
        cursor.execute(
            """INSERT INTO Menu_Items (category_id, item_name, unit_price, stock_qty, is_available)
               VALUES (%s, %s, %s, %s, TRUE)""",
            (category_id, item_name, unit_price, stock_qty)
        )
        conn.commit()
        flash(f"Menu item '{item_name}' added.", "success")
    except mysql.connector.Error as err:
        conn.rollback()
        flash(f"Could not add item: {err.msg}", "danger")
    finally:
        cursor.close()
        conn.close()

    return redirect(url_for("admin_dashboard"))


@app.route("/admin/menu/update/<int:item_id>", methods=["POST"])
@admin_required
def admin_update_menu(item_id):
    unit_price = request.form.get("unit_price", type=float)
    stock_qty = request.form.get("stock_qty", type=int)
    is_available = 1 if request.form.get("is_available") == "1" else 0

    conn = get_db_connection()
    cursor = conn.cursor()
    try:
        cursor.execute(
            """UPDATE Menu_Items
               SET unit_price = %s, stock_qty = %s, is_available = %s
               WHERE item_id = %s""",
            (unit_price, stock_qty, is_available, item_id)
        )
        conn.commit()
        flash("Menu item updated (audit logged automatically).", "success")
    except mysql.connector.Error as err:
        conn.rollback()
        flash(f"Update rejected: {err.msg}", "danger")
    finally:
        cursor.close()
        conn.close()

    return redirect(url_for("admin_dashboard"))


@app.route("/admin/menu/delete/<int:item_id>", methods=["POST"])
@admin_required
def admin_delete_menu(item_id):
    conn = get_db_connection()
    cursor = conn.cursor()
    try:
        cursor.execute("DELETE FROM Menu_Items WHERE item_id = %s", (item_id,))
        conn.commit()
        flash("Unused menu item deleted.", "info")
    except mysql.connector.Error as err:
        conn.rollback()
        flash(f"Delete blocked by referential integrity: {err.msg}", "danger")
    finally:
        cursor.close()
        conn.close()

    return redirect(url_for("admin_dashboard"))


@app.route("/admin/wallet/recharge", methods=["POST"])
@admin_required
def admin_recharge_wallet():
    card_uid = request.form.get("card_uid", "").strip()
    amount = request.form.get("amount", type=float)

    if not card_uid or not amount or amount <= 0:
        flash("Enter a valid EWU Card UID and a positive recharge amount.", "danger")
        return redirect(url_for("admin_dashboard"))

    conn = get_db_connection()
    cursor = conn.cursor()
    try:
        if not conn.in_transaction:
            conn.start_transaction()
        cursor.execute(
            "UPDATE Users SET wallet_balance = wallet_balance + %s WHERE card_uid = %s",
            (amount, card_uid)
        )
        if cursor.rowcount == 0:
            raise mysql.connector.Error(msg="Card UID not found.")

        cursor.execute(
            "INSERT INTO Wallet_Transactions (card_uid, order_id, txn_type, amount) VALUES (%s, NULL, 'RECHARGE', %s)",
            (card_uid, amount)
        )
        conn.commit()
        flash(f"Recharged {amount:.2f} BDT to RFID Card {card_uid}.", "success")
    except mysql.connector.Error as err:
        conn.rollback()
        flash(f"Recharge failed: {err.msg}", "danger")
    finally:
        cursor.close()
        conn.close()

    return redirect(url_for("admin_dashboard"))


@app.route("/admin/order/ready/<int:order_id>", methods=["POST"])
@admin_required
def admin_mark_ready(order_id):
    conn = get_db_connection()
    cursor = conn.cursor()
    try:
        cursor.execute(
            "UPDATE Orders SET order_status = 'READY' WHERE order_id = %s AND order_status = 'PENDING'",
            (order_id,)
        )
        conn.commit()
        flash(f"Order #{order_id} marked READY for pickup.", "success")
    finally:
        cursor.close()
        conn.close()

    return redirect(url_for("admin_dashboard"))


@app.route("/admin/rfid/checkout", methods=["POST"])
@admin_required
def admin_rfid_checkout():
    order_id = request.form.get("order_id", type=int)
    card_uid = request.form.get("card_uid", "").strip()

    conn = get_db_connection()
    cursor = conn.cursor()
    try:
        cursor.callproc("sp_rfid_checkout", [order_id, card_uid])
        conn.commit()
        flash(f"Virtual RFID Tap successful! Order #{order_id} paid and completed.", "success")
    except mysql.connector.Error as err:
        conn.rollback()
        flash(f"RFID Checkout Rejected: {err.msg}", "danger")
    finally:
        cursor.close()
        conn.close()

    return redirect(url_for("admin_dashboard"))


@app.route("/admin/order/refund/<int:order_id>", methods=["POST"])
@admin_required
def admin_refund_order(order_id):
    conn = get_db_connection()
    cursor = conn.cursor()
    try:
        cursor.callproc("sp_refund_order", [order_id])
        conn.commit()
        flash(f"Atomic refund completed for Order #{order_id}. Balance & stock restored.", "info")
    except mysql.connector.Error as err:
        conn.rollback()
        flash(f"Refund Rejected: {err.msg}", "danger")
    finally:
        cursor.close()
        conn.close()

    return redirect(url_for("admin_dashboard"))


if __name__ == "__main__":
    init_seed_passwords()
    app.run(debug=True)