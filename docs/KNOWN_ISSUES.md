# Known issues

NodeDB-side quirks and limits, grouped by what they mean for adapter
users. Per-bug reproductions and workaround details live in the
[issue tracker](https://github.com/mkhairi/activerecord-nodedb-adapter/issues?q=%22%5Bupstream%3ANodeDB%5D%22)
(titles prefixed `[upstream:NodeDB] BUG-NNN` — each issue is the
canonical record; retests and workaround changes land there as
comments). This list tracks the **latest upstream
only** — resolved issues are pruned (git history and the CHANGELOG
keep the record).

Last retested: **2026-12-07** (nodedb 0.7.0-dev). BUG-075 to BUG-080,
BUG-087 to BUG-089 and the KV `create!` entry were retested against
upstream `main` at `7d4db168f`, the other entries against `fb077ae98`. Everything tracked before `fb077ae98` is fixed and
pruned except the entries below.

One user-visible note: over **HTTP**, a projection whose output columns
share a name emits `{"id": …, "id_1": …}`, because a JSON object cannot
repeat a key. pgwire and native are positional and still report both
columns as `id`, so the adapter is unaffected.

## Adapter compensates transparently

You write idiomatic AR; the adapter swallows the workaround:

- **Advisory locks are unimplemented** (upstream won't-fix on the
  pgwire surface: the `pg_advisory_*` family raises "function does not
  exist" and `pg_locks` is absent). The adapter implements the
  migration mutex application-level: an `ar_advisory_locks`
  `document_strict` collection whose TEXT PRIMARY KEY makes
  acquisition an atomic INSERT. Cross-process `db:migrate` safety is
  restored (concurrent runs raise `ConcurrentMigrationError`), and a
  `with_advisory_lock(name, timeout_seconds:)` /
  `with_advisory_lock!` block API (modeled on the with_advisory_lock
  gem) is available for app-level coordination: guaranteed release
  via ensure, bounded waiting, thread-local reentrancy,
  `advisory_lock_exists?`, and `NODEDB_ADVISORY_LOCK_PREFIX`
  namespacing. Caveat: not session-scoped — a crashed holder's lock
  is stolen after `advisory_lock_ttl` seconds (config, default 3600).
- **BUG-064 — `current_database()` missing** — AR's stock
  `SELECT current_database()` raises `PG::UndefinedFunction`, which
  aborts `rails db:migrate` before any migration runs. The adapter
  answers `current_database` from the connection's own dbname instead
  of asking the server. Remove once upstream implements the function.
- **Delete tombstones in bitemporal history** — NodeDB records a delete as
  a version that repeats the old values. `versions` and `history` hide it.
  Pass `include_tombstones: true` to see it.
- **`schema_migrations` / `ar_internal_metadata`** — NodeDB-aware
  subclasses use `CREATE COLLECTION` + raw unqualified SQL (the
  metadata collection is keyed on NodeDB's mandatory `id` column);
  `rails db:migrate`, `db:schema:load`, and `db:prepare` work
  normally.
- **GRAPH TRAVERSE / INSERT EDGE quirks** — JSON-array row parsed and
  `IN 'collection'` threaded automatically by the `Graph` concern;
  harmless libpq stderr noise filtered by `Graph.silence_libpq_noise`.

## Requires user awareness

- **Timeseries columns must be declared** —
  `create_collection(engine: :timeseries)` declares only `timestamp` and
  `value`, and NodeDB rejects any other column with `42703`. Use
  `create_timeseries` with a block to declare the fields you write. The
  helpers assume the `TIME_KEY` column is named `timestamp`.
- **`DELETE` on a timeseries collection raises an error** — expire rows with
  `CREATE RETENTION POLICY`, or clear them with `TRUNCATE`.
- **AR `create!` fails on a KV model that declares its key** — with
  `self.primary_key = :key`, AR adds `RETURNING "key"` to the `INSERT`
  and runs it in a transaction. NodeDB rejects `RETURNING` on a KV
  collection inside an explicit transaction. Write KV rows with `kv_set`.
- **Native transport decode gaps** — a timestamp arrives as
  `[<microseconds>]` and a geometry as its SRID (`4326`), with no
  coordinates. pgwire returns a `Time` and GeoJSON. Native connections
  also run without prepared statements, because the shim has no
  `prepare`. Native decoding is on hold until an official client ships.
- **Prepared statements are off by default** — `prepared_statements: true`
  in the database config turns them on over pgwire. Two NodeDB gaps then
  apply. An explicit `exec_query(..., prepare: true)` prepares a statement
  even when they are off, so the gaps apply to it too.
  - **BUG-089 — `SELECT *` drops undeclared schemaless fields** — over the
    extended protocol, NodeDB returns only the declared columns of a
    schemaless collection. `find` and `where` lose the other fields, with
    no error.
  - **BUG-088 — prepared statements keep their old columns after DDL** —
    NodeDB raises no "cached plan" error, so AR never re-prepares a
    statement after a schema change. The adapter clears the prepared
    statements of the connection that runs the DDL. Other pooled
    connections and other processes keep the old columns until they
    reconnect. After a drop and recreate they return removed columns as
    NULL and hide the new ones. Restart app processes after a migration,
    or run `ActiveRecord::Base.connection_pool.connections.each(&:clear_cache!)`
    to clear one process's pool.
- **BUG-087 — extended-protocol `RETURNING *` on a schemaless collection
  fails** — an `INSERT`, `UPDATE` or `DELETE ... RETURNING *` raises when
  the returned row holds an undeclared field, and the write is not
  applied. AR sends raw SQL with binds over the extended protocol whatever
  `prepared_statements` says, so `exec_query` with binds hits it. List
  the columns in `RETURNING`. AR's own writes are unaffected.

## Open, no workaround

- **BUG-078 — AR bulk writes on ordered, limited, offset or joined
  relations raise** — `update_all` and `delete_all` on a relation with
  `order`, `limit`, `offset` or `joins` emit `("t"."id") IN (SELECT ...)`,
  and NodeDB rejects a parenthesized column before `IN (SELECT ...)`. On
  AR 8.1, `joins(...).update_all` emits `UPDATE ... FROM ... JOIN`
  instead, which NodeDB also rejects. Load the ids first:
  `where(id: relation.ids).delete_all`. `where(id: other_relation)`
  with `update_all` or `delete_all` works.
- **BUG-057 — `ROLLBACK AND CHAIN` unsupported** ("unsupported: statement
  type: ROLLBACK AND CHAIN") — surfaces when AR retries a failed nested
  transaction. `COMMIT AND CHAIN` is also unsupported. A translation shim
  (`ROLLBACK; BEGIN`) is a possible future adapter addition. Retested on
  `fb077ae98`.
