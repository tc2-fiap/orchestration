#!/bin/bash
# Same script the cluster mounts from orchestration's mongo-init-scripts
# ConfigMap: creates catalog-api's own user, readWrite on its own database only.
set -euo pipefail

mongosh --quiet \
  --username "$MONGO_INITDB_ROOT_USERNAME" \
  --password "$MONGO_INITDB_ROOT_PASSWORD" \
  --authenticationDatabase admin \
  --eval '
    const catalogDb = db.getSiblingDB(process.env.CATALOG_MONGO_DB);
    catalogDb.createUser({
      user: process.env.CATALOG_MONGO_USER,
      pwd: process.env.CATALOG_MONGO_PASSWORD,
      roles: [{ role: "readWrite", db: process.env.CATALOG_MONGO_DB }]
    });
  '
