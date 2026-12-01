#!/bin/bash
# Compose twin of templates/postgres/configmap-init.yaml: one schema + one login role per
# service, none with access to another's schema. Passwords come from the container's
# environment, never written here. Keep the service list in step with values.yaml's
# postgres.roles (notifications is absent on purpose: it reads DynamoDB now).
set -euo pipefail

psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" <<-EOSQL
$(for svc in users catalog orders payments; do
  upper=$(echo "$svc" | tr '[:lower:]' '[:upper:]')
  pw_var="${upper}_DB_PASSWORD"
  cat <<SQL

    CREATE SCHEMA IF NOT EXISTS ${svc};
    CREATE ROLE ${svc}_role LOGIN PASSWORD '${!pw_var}';
    ALTER ROLE ${svc}_role SET search_path TO ${svc};
    GRANT USAGE, CREATE ON SCHEMA ${svc} TO ${svc}_role;
    GRANT ALL PRIVILEGES ON ALL TABLES IN SCHEMA ${svc} TO ${svc}_role;
    ALTER DEFAULT PRIVILEGES IN SCHEMA ${svc} GRANT ALL PRIVILEGES ON TABLES TO ${svc}_role;
    ALTER DEFAULT PRIVILEGES IN SCHEMA ${svc} GRANT ALL PRIVILEGES ON SEQUENCES TO ${svc}_role;
SQL
done)
EOSQL
