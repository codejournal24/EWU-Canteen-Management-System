import mysql.connector

def get_db_connection():
    return mysql.connector.connect(
        host="localhost",
        user="root",
        password="",          # Default XAMPP MySQL has no password
        database="smartcanteen_db"
    )