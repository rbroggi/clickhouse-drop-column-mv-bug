# ClickHouse Bug: DROP COLUMN re-validates MV queries with stricter parser

## Summary

`ALTER TABLE ... DROP COLUMN` triggers re-validation of **all** materialized view queries that read from the affected table. This re-validation uses a stricter SQL parser than the one used at `CREATE MATERIALIZED VIEW` time, causing failures on syntax that was originally accepted.

The most visible symptom: a MV created with `!=` in a `JOIN ON` condition is accepted at creation time, but any subsequent `DROP COLUMN` on the source table (even for a completely unrelated column not referenced by the MV) fails with:

```
Code: 403. Unsupported JOIN ON conditions. Unexpected 'id != b.id'
```

## Versions tested

- `clickhouse/clickhouse-server:25.6-alpine`

## How to reproduce

```bash
# Start a ClickHouse container
docker run -d --name ch-bug-repro \
  -p 9000:9000 -p 8123:8123 \
  clickhouse/clickhouse-server:25.6-alpine

# Run the reproducer (it will fail at the expected point)
docker exec -i ch-bug-repro clickhouse-client --multiquery < reproducer.sql

# Cleanup
docker stop ch-bug-repro && docker rm ch-bug-repro
```

## The bug

See [`reproducer.sql`](reproducer.sql) for the full self-contained script. The core issue is:

```sql
CREATE TABLE source (
    id       UInt64,
    name     String,
    extra    UInt8 DEFAULT 0
) ENGINE = MergeTree() ORDER BY id;

CREATE TABLE target (
    id   UInt64,
    name String
) ENGINE = MergeTree() ORDER BY id;

-- Accepted at CREATE time ✓
CREATE MATERIALIZED VIEW mv_self_join TO target AS
SELECT a.id, a.name
FROM source AS a
INNER JOIN source AS b
    ON a.name = b.name
    AND a.id != b.id;        -- `!=` works fine here

-- Fails! Even though `extra` is not referenced by the MV at all.
ALTER TABLE source DROP COLUMN extra;
-- Error: code 403, Unsupported JOIN ON conditions.
```

## Two distinct issues

1. **Parser asymmetry**: `CREATE MATERIALIZED VIEW` accepts `!=` in JOIN ON, but the re-validation triggered by `DROP COLUMN` uses a stricter parser that rejects it. The dropped column is completely irrelevant to the failure.

2. **Overly broad re-validation scope**: Even when the column being dropped is not referenced by any MV, ClickHouse re-validates all MV queries on the source table. This means any pre-existing parser quirk in any MV becomes a blocker for unrelated schema changes.

## Workaround

```sql
DETACH TABLE mv_self_join;
ALTER TABLE source DROP COLUMN extra;
ATTACH TABLE mv_self_join;
```

## Related

- [PR #21303](https://github.com/ClickHouse/ClickHouse/pull/21303) — introduced the re-validation (2021)
- [Issue #78060](https://github.com/ClickHouse/ClickHouse/issues/78060) — confirms enforcement (2025)
