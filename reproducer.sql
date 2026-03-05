-- ============================================================================
-- ClickHouse Bug: DROP COLUMN re-validates MV queries with a stricter parser
-- than the one used at CREATE MATERIALIZED VIEW time.
--
-- Affected versions: tested on 25.6 (clickhouse/clickhouse-server:25.6-alpine)
-- Also reported in earlier versions (see references below).
--
-- Two symptoms are demonstrated:
--
--   1. A MV created with `!=` in a JOIN ON condition is accepted at CREATE time,
--      but DROP COLUMN on the source table triggers re-validation that rejects
--      the `!=` syntax — even though the dropped column is completely unrelated
--      to the MV query that fails.
--
--   2. Even without the JOIN syntax issue, DROP COLUMN fails if the MV's SELECT
--      references the dropped column — which is expected behavior for columns
--      used in the query, but surprising when the column being dropped is NOT
--      referenced by the MV at all (symptom 1 blocks before we even get there).
--
-- Related issues:
--   - https://github.com/ClickHouse/ClickHouse/pull/21303 (merged 2021)
--   - https://github.com/ClickHouse/ClickHouse/issues/78060 (2025)
--
-- Workaround: DETACH the MV, DROP COLUMN, then ATTACH it back.
-- ============================================================================

CREATE DATABASE IF NOT EXISTS repro_bug;
USE repro_bug;

-- Cleanup from any previous run
DROP TABLE IF EXISTS repro_bug.mv_self_join;
DROP TABLE IF EXISTS repro_bug.mv_simple;
DROP TABLE IF EXISTS repro_bug.target;
DROP TABLE IF EXISTS repro_bug.source;

-- ─── Setup ──────────────────────────────────────────────────────────────────

-- Source table: the one we'll ALTER later
CREATE TABLE source
(
    id       UInt64,
    name     String,
    category String,
    extra    UInt8 DEFAULT 0    -- column we'll try to DROP
)
ENGINE = MergeTree()
ORDER BY id;

-- Target table for MVs
CREATE TABLE target
(
    id       UInt64,
    name     String,
    category String
)
ENGINE = MergeTree()
ORDER BY id;

-- ─── MV with != in JOIN ON (accepted at CREATE time) ────────────────────────

-- This MV uses `!=` in a self-JOIN ON condition.
-- ClickHouse accepts this syntax at CREATE MATERIALIZED VIEW time.
CREATE MATERIALIZED VIEW mv_self_join TO target
AS
SELECT
    a.id       AS id,
    a.name     AS name,
    a.category AS category
FROM source AS a
INNER JOIN source AS b
    ON a.category = b.category
    AND a.id != b.id;             -- `!=` accepted here

-- ─── MV with a simple SELECT (no JOIN) ──────────────────────────────────────

-- This MV does NOT reference the `extra` column at all.
CREATE MATERIALIZED VIEW mv_simple TO target
AS
SELECT id, name, category
FROM source;

-- ─── Bug 1: DROP unrelated column fails due to != re-validation ─────────────

-- Dropping `extra` should succeed — neither MV references it.
-- Instead, ClickHouse re-validates ALL MV queries on the source table
-- and the stricter runtime parser rejects `!=` in the JOIN ON condition.

-- Expected: success (column `extra` is not used by any MV)
-- Actual:   error about `!=` in JOIN condition
ALTER TABLE source DROP COLUMN extra; -- ← FAILS

-- Error (ClickHouse 25.6):
--   code: 403, message: Unsupported JOIN ON conditions.
--   Unexpected 'id != b.id': While processing id != b.id

-- ─── Workaround ─────────────────────────────────────────────────────────────

-- DETACH the problematic MV, DROP the column, ATTACH it back.
-- The MV continues to work correctly after reattach.

DETACH TABLE mv_self_join;
DETACH TABLE mv_simple;
ALTER TABLE source DROP COLUMN extra;  -- ← succeeds now
ATTACH TABLE mv_self_join;
ATTACH TABLE mv_simple;

-- ─── Bug 2: DROP COLUMN that IS referenced by MV ────────────────────────────
-- (This is arguably "by design" but still surprising — included for completeness)

-- First, add a column and create a MV that references it
ALTER TABLE source ADD COLUMN score UInt32 DEFAULT 0;

DROP TABLE IF EXISTS repro_bug.target2;
CREATE TABLE target2
(
    id    UInt64,
    score UInt32
)
ENGINE = MergeTree()
ORDER BY id;

CREATE MATERIALIZED VIEW mv_with_score TO target2
AS
SELECT id, score
FROM source;

-- Now try to DROP `score` — this fails because the MV references it.
-- Expected by some: success (just stop populating that column)
-- Actual: error because ClickHouse re-validates the MV query
ALTER TABLE source DROP COLUMN score; -- ← FAILS

-- Workaround is the same: DETACH → DROP → ATTACH
-- But after ATTACH, the MV query still references `score` which no longer exists,
-- so the MV will error on new inserts. You'd need to also MODIFY QUERY.

-- ─── Cleanup ────────────────────────────────────────────────────────────────

DROP TABLE IF EXISTS repro_bug.mv_with_score;
DROP TABLE IF EXISTS repro_bug.mv_self_join;
DROP TABLE IF EXISTS repro_bug.mv_simple;
DROP TABLE IF EXISTS repro_bug.target2;
DROP TABLE IF EXISTS repro_bug.target;
DROP TABLE IF EXISTS repro_bug.source;
DROP DATABASE IF EXISTS repro_bug;
