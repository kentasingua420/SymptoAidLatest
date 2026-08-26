import os
import mysql.connector
from mysql.connector import pooling
from dotenv import load_dotenv

load_dotenv()

# Database Connection Pool (Supports Cloud Environment Variables & Local Development)
DB_HOST = os.getenv("DB_HOST", os.getenv("MYSQLHOST", "127.0.0.1"))
DB_PORT = int(os.getenv("DB_PORT", os.getenv("MYSQLPORT", 3306)))
DB_USER = os.getenv("DB_USER", os.getenv("MYSQLUSER", "root"))
DB_PASSWORD = os.getenv("DB_PASSWORD", os.getenv("MYSQLPASSWORD", ""))
DB_NAME = os.getenv("DB_NAME", os.getenv("MYSQLDATABASE", "symptoaid_db"))

db_pool = pooling.MySQLConnectionPool(
    pool_name="symptopool",
    pool_size=5,
    host=DB_HOST,
    port=DB_PORT,
    user=DB_USER,
    password=DB_PASSWORD,
    database=DB_NAME
)

def get_db_connection():
    """Returns a connection from the MySQL connection pool."""
    return db_pool.get_connection()
