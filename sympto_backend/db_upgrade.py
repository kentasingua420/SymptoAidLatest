import mysql.connector

def upgrade_database():
    try:
        conn = mysql.connector.connect(
            host="127.0.0.1",
            port=3306,
            user="root",
            password="",
            database="symptoaid_db"
        )
        cursor = conn.cursor()
        
        # 1. Add severity_score to symptom_logs (ignore error if it already exists)
        print("Checking symptom_logs table...")
        try:
            cursor.execute("ALTER TABLE symptom_logs ADD COLUMN severity_score INT DEFAULT 0;")
            print("[+] Added severity_score column to symptom_logs.")
        except mysql.connector.Error as e:
            if e.errno == 1060: # Duplicate column name
                print("[+] severity_score column already exists.")
            else:
                print(f"Error adding severity_score: {e}")
                
        # 2. Create user_tasks table
        print("Checking user_tasks table...")
        cursor.execute("""
            CREATE TABLE IF NOT EXISTS user_tasks (
                id INT AUTO_INCREMENT PRIMARY KEY,
                user_id INT NOT NULL,
                task_type VARCHAR(50) NOT NULL,
                task_text VARCHAR(255) NOT NULL,
                is_completed BOOLEAN DEFAULT FALSE,
                created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
                FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
            )
        """)
        print("[+] user_tasks table is ready.")

        # 3. Track actual application activity for the admin dashboard
        print("Checking users.last_active...")
        try:
            cursor.execute("ALTER TABLE users ADD COLUMN last_active DATETIME DEFAULT CURRENT_TIMESTAMP;")
            print("[+] Added last_active to users.")
        except mysql.connector.Error as e:
            if e.errno == 1060:  # Duplicate column name
                print("[+] last_active column already exists.")
            else:
                print(f"Error adding last_active: {e}")
        
        conn.commit()
        print("Database upgrade complete.")
    except Exception as e:
        print(f"Database upgrade failed: {e}")
    finally:
        if 'cursor' in locals(): cursor.close()
        if 'conn' in locals() and conn.is_connected(): conn.close()

if __name__ == "__main__":
    upgrade_database()
