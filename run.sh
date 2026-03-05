#!/usr/bin/env bash
# ============================================================================
# ClickHouse Bug Reproducer
#
# DROP COLUMN re-validates MV queries with a stricter parser than the one
# used at CREATE MATERIALIZED VIEW time.
#
# Usage:
#   ./run.sh                                # uses docker, auto-start/stop
#   ./run.sh --client "clickhouse-client"   # use an existing server
# ============================================================================
set -euo pipefail

CONTAINER_NAME="ch-bug-repro-$$"
IMAGE="clickhouse/clickhouse-server:25.6-alpine"
CLIENT=""
OWN_CONTAINER=true

cleanup() {
  if $OWN_CONTAINER && docker ps -q -f name="$CONTAINER_NAME" >/dev/null 2>&1; then
    docker stop "$CONTAINER_NAME" >/dev/null 2>&1 || true
    docker rm "$CONTAINER_NAME" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

if [[ "${1:-}" == "--client" ]]; then
  CLIENT="${2:?'--client requires a value, e.g. --client \"clickhouse-client\"'}"
  OWN_CONTAINER=false
fi

if $OWN_CONTAINER; then
  echo "▶ Starting ClickHouse container ($IMAGE)..."
  docker run -d --name "$CONTAINER_NAME" "$IMAGE" >/dev/null
  sleep 3
  CLIENT="docker exec -i $CONTAINER_NAME clickhouse-client"
fi

run_sql() {
  local description="$1"
  local sql="$2"
  local expect_fail="${3:-false}"

  echo ""
  echo "── $description ──"
  if output=$($CLIENT --multiquery <<<"$sql" 2>&1); then
    if [[ "$expect_fail" == "true" ]]; then
      echo "  ✗ UNEXPECTED SUCCESS (expected failure)"
      echo "  Output: $output"
      return 1
    else
      echo "  ✓ OK"
    fi
  else
    if [[ "$expect_fail" == "true" ]]; then
      echo "  ✓ FAILED AS EXPECTED:"
      echo "  $output"
    else
      echo "  ✗ UNEXPECTED FAILURE:"
      echo "  $output"
      return 1
    fi
  fi
}

echo ""
echo "=========================================="
echo " ClickHouse DROP COLUMN + MV Re-validation"
echo "=========================================="
echo ""

# --- Setup ---

run_sql "Setup: create database and tables" "
    CREATE DATABASE IF NOT EXISTS repro;

    CREATE TABLE repro.source (
        id       UInt64,
        name     String,
        category String,
        extra    UInt8 DEFAULT 0
    ) ENGINE = MergeTree() ORDER BY id;

    CREATE TABLE repro.target (
        id       UInt64,
        name     String,
        category String
    ) ENGINE = MergeTree() ORDER BY id;
"

run_sql "Setup: create MV with != in JOIN ON (accepted at CREATE time)" "
    CREATE MATERIALIZED VIEW repro.mv_self_join TO repro.target AS
    SELECT a.id AS id, a.name AS name, a.category AS category
    FROM repro.source AS a
    INNER JOIN repro.source AS b
        ON a.category = b.category
        AND a.id != b.id;
"

run_sql "Setup: create simple MV (no JOIN, does not reference 'extra')" "
    CREATE MATERIALIZED VIEW repro.mv_simple TO repro.target AS
    SELECT id, name, category FROM repro.source;
"

# --- Bug demonstration ---

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo " BUG 1: DROP unrelated column fails"
echo " because MV re-validation uses stricter"
echo " parser than CREATE MATERIALIZED VIEW"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

run_sql "DROP COLUMN extra (not referenced by any MV) — SHOULD succeed, but FAILS" \
  "ALTER TABLE repro.source DROP COLUMN extra;" \
  true

# --- Workaround ---

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo " WORKAROUND: DETACH → DROP → ATTACH"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

run_sql "DETACH MVs, DROP COLUMN, ATTACH MVs" "
    DETACH TABLE repro.mv_self_join;
    DETACH TABLE repro.mv_simple;
    ALTER TABLE repro.source DROP COLUMN extra;
    ATTACH TABLE repro.mv_self_join;
    ATTACH TABLE repro.mv_simple;
"

# --- Bug 2 ---

echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo " BUG 2: DROP COLUMN that IS referenced"
echo " by an MV also fails (re-validation)"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

run_sql "Setup: add 'score' column and MV that references it" "
    ALTER TABLE repro.source ADD COLUMN score UInt32 DEFAULT 0;

    CREATE TABLE repro.target2 (
        id    UInt64,
        score UInt32
    ) ENGINE = MergeTree() ORDER BY id;

    CREATE MATERIALIZED VIEW repro.mv_with_score TO repro.target2 AS
    SELECT id, score FROM repro.source;
"

run_sql "DROP COLUMN score (referenced by mv_with_score) — FAILS" \
  "ALTER TABLE repro.source DROP COLUMN score;" \
  true

# --- Cleanup ---

run_sql "Cleanup" "
    DROP TABLE IF EXISTS repro.mv_with_score;
    DROP TABLE IF EXISTS repro.mv_self_join;
    DROP TABLE IF EXISTS repro.mv_simple;
    DROP TABLE IF EXISTS repro.target2;
    DROP TABLE IF EXISTS repro.target;
    DROP TABLE IF EXISTS repro.source;
    DROP DATABASE IF EXISTS repro;
"

echo ""
echo "=========================================="
echo " Done. Both bugs reproduced successfully."
echo "=========================================="
echo ""
