# DROP COLUMN re-validates all Materialized View queries with a stricter parser than CREATE MATERIALIZED VIEW

## Summary

`ALTER TABLE ... DROP COLUMN` triggers re-validation of **all** materialized view (MV) queries on the affected source table. This re-validation uses a stricter SQL parser than the one used at `CREATE MATERIALIZED VIEW` time, causing unrelated MVs to fail validation. The dropped column does not need to be referenced by any MV for the failure to occur.

## Environment

- **ClickHouse version**: 25.6.6
- **Image**: `clickhouse/clickhouse-server:25.6-alpine`
- **OS**: Linux (Docker)

## Minimal reproduction

```sql
CREATE DATABASE IF NOT EXISTS repro;

CREATE TABLE repro.source (
    id    UInt64,
    name  String,
    extra UInt8 DEFAULT 0
) ENGINE = MergeTree() ORDER BY id;

CREATE TABLE repro.target (
    id   UInt64,
    name String
) ENGINE = MergeTree() ORDER BY id;

-- Accepted at CREATE time
CREATE MATERIALIZED VIEW repro.mv TO repro.target AS
SELECT a.id, a.name
FROM repro.source AS a
INNER JOIN repro.source AS b ON a.name = b.name AND a.id != b.id;

-- Fails — even though `extra` is not referenced by the MV
ALTER TABLE repro.source DROP COLUMN extra;
```

## Expected behavior

`ALTER TABLE repro.source DROP COLUMN extra` should succeed. The column `extra` is not referenced by the MV query, so dropping it should have no effect on the MV.

## Actual behavior

```
Code: 403. DB::Exception: Unsupported JOIN ON conditions.
Unexpected 'id != b.id': While processing id != b.id. (INVALID_JOIN_ON_EXPRESSION)
```

The `DROP COLUMN` statement fails because ClickHouse re-validates the MV query and the re-validation parser rejects `!=` in the JOIN ON condition — syntax that was accepted when the MV was originally created.

## Analysis

There are two distinct issues:

### 1. Parser asymmetry between CREATE and re-validation

`CREATE MATERIALIZED VIEW` accepts `!=` as a JOIN ON condition. However, the code path triggered by `ALTER TABLE ... DROP COLUMN` re-parses the stored MV query using a stricter validation that rejects `!=` with `INVALID_JOIN_ON_EXPRESSION`. The same query that was accepted at creation time is rejected during re-validation.

### 2. Overly broad re-validation scope

`DROP COLUMN` re-validates **all** MV queries on the source table, regardless of whether the dropped column is referenced by those MVs. In the reproduction above, column `extra` does not appear anywhere in the MV's SELECT, FROM, or JOIN clauses. The failure is caused entirely by re-validating an unrelated MV's JOIN syntax.

This means any pre-existing parser quirk in any MV on a table becomes a blocker for all future schema changes on that table, even when the changes are completely unrelated to the MV.

## Workaround

```sql
DETACH TABLE repro.mv;
ALTER TABLE repro.source DROP COLUMN extra;
ATTACH TABLE repro.mv;
```

Detaching the MV before the `DROP COLUMN` skips re-validation. The MV continues to function correctly after reattach.

## Related

- [PR #21303](https://github.com/ClickHouse/ClickHouse/pull/21303) — introduced the DROP COLUMN MV re-validation (merged March 2021)
- [Issue #78060](https://github.com/ClickHouse/ClickHouse/issues/78060) — confirms enforcement is still active (March 2025)

## Full reproducer

A self-contained reproducer with a shell script that starts a ClickHouse container, runs each step, and reports results is available:

- [`reproducer.sql`](reproducer.sql) — standalone SQL file
- [`run.sh`](run.sh) — automated shell driver (requires Docker)
