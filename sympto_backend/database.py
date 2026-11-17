import os
import mysql.connector
from mysql.connector import pooling
from dotenv import load_dotenv

load_dotenv()

db_pool = None

def _init_db_pool():
    global db_pool
    if db_pool is None:
        DB_HOST = os.getenv("DB_HOST", os.getenv("MYSQLHOST", "127.0.0.1"))
        DB_PORT = int(os.getenv("DB_PORT", os.getenv("MYSQLPORT", 3306)))
        DB_USER = os.getenv("DB_USER", os.getenv("MYSQLUSER", "root"))
        DB_PASSWORD = os.getenv("DB_PASSWORD", os.getenv("MYSQLPASSWORD", ""))
        DB_NAME = os.getenv("DB_NAME", os.getenv("MYSQLDATABASE", "symptoaid_db"))
        
        config = {
            "pool_name": "symptopool",
            "pool_size": 5,
            "host": DB_HOST,
            "port": DB_PORT,
            "user": DB_USER,
            "password": DB_PASSWORD,
            "database": DB_NAME,
            "connection_timeout": 10,
        }
        
        # Enable SSL for cloud database providers (like TiDB Cloud, Aiven, etc.)
        if DB_HOST not in ["127.0.0.1", "localhost"]:
            config["ssl_disabled"] = False
            
        try:
            db_pool = pooling.MySQLConnectionPool(**config)
            print(f"[DB] Connected successfully to MySQL at {DB_HOST}:{DB_PORT}/{DB_NAME}")
        except Exception as err:
            print(f"[DB ERROR] Could not initialize connection pool to {DB_HOST}:{DB_PORT}: {err}")
            raise err
    return db_pool

def get_db_connection():
    """Returns a connection from the MySQL connection pool, reconnecting if stale."""
    pool = _init_db_pool()
    conn = pool.get_connection()
    try:
        conn.ping(reconnect=True, attempts=2, delay=1)
    except Exception:
        pass
    return conn
