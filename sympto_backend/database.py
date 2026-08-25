import mysql.connector
from mysql.connector import pooling

# Database Connection Pool (LOCAL LARAGON MYSQL SETUP)
db_pool = pooling.MySQLConnectionPool(
    pool_name="symptopool",
    pool_size=5,
    host="127.0.0.1",
    port=3306,
    user="root",
    password="",
    database="symptoaid_db"
)

def get_db_connection():
    """Returns a connection from the MySQL connection pool."""
    return db_pool.get_connection()
