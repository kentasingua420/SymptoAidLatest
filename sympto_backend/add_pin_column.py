import mysql.connector

conn = mysql.connector.connect(host='127.0.0.1', port=3306, user='root', password='', database='symptoaid_db')
cursor = conn.cursor()

try:
    cursor.execute("ALTER TABLE users ADD COLUMN pin_hash VARCHAR(255) NULL DEFAULT NULL")
    conn.commit()
    print("pin_hash column added successfully")
except mysql.connector.Error as e:
    if "Duplicate column name" in str(e):
        print("pin_hash column already exists - OK")
    else:
        print(f"Error: {e}")

cursor.close()
conn.close()
