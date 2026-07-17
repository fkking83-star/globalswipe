#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# GLOBALSWIPE DEPLOY SCRIPT (Linux/macOS)
# =============================================================================
# Kør: ./deploy.sh [database] [user] [host] [port]
# =============================================================================

DATABASE="${1:-globalswipe}"
USER="${2:-postgres}"
HOST="${3:-localhost}"
PORT="${4:-5432}"

echo "========================================"
echo "GLOBALSWIPE DEPLOY"
echo "========================================"

read -r -s -p "Enter password for ${USER}: " PGPASSWORD
export PGPASSWORD
echo ""

run_psql() {
    echo "==> $1"
    psql -h "$HOST" -p "$PORT" -U "$USER" -d "$DATABASE" -f "$1"
    echo "Completed: $1"
}

run_psql "db/migrations/001_ledger.sql"
run_psql "db/migrations/002_ledger_enterprise.sql"
run_psql "db/migrations/003_globalswipe_complete_v3.1.sql"

echo "========================================"
echo "RUNNING INTEGRATION TEST"
echo "========================================"
run_psql "db/tests/integration_test_v31.sql"

echo "========================================"
echo "DEPLOY COMPLETE"
echo "========================================"

unset PGPASSWORD
