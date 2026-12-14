#!/bin/bash
# Dijalankan otomatis oleh image postgres HANYA saat volume data pertama kali dibuat.
# Membuat user + database terpisah untuk console dan POS demo.
# CONNECTION LIMIT menjaga satu aplikasi tidak menghabiskan max_connections (100).
set -euo pipefail

psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname postgres \
  -v console_pw="$CONSOLE_DB_PASSWORD" \
  -v demo_pw="$SAJI_DEMO_DB_PASSWORD" <<'EOSQL'
CREATE ROLE agilix_console LOGIN PASSWORD :'console_pw' CONNECTION LIMIT 20;
CREATE DATABASE agilix_console OWNER agilix_console;
REVOKE ALL ON DATABASE agilix_console FROM PUBLIC;

CREATE ROLE saji_demo LOGIN PASSWORD :'demo_pw' CONNECTION LIMIT 30;
CREATE DATABASE saji_demo OWNER saji_demo;
REVOKE ALL ON DATABASE saji_demo FROM PUBLIC;
EOSQL

echo "✅ Database agilix_console dan saji_demo dibuat"
