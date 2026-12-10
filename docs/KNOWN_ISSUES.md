# Known issues

NodeDB-side quirks and limits, grouped by what they mean for adapter
users. Per-bug reproductions and workaround details live in the
[issue tracker](https://github.com/mkhairi/activerecord-nodedb-adapter/issues?q=%22%5Bupstream%3ANodeDB%5D%22)
(titles prefixed `[upstream:NodeDB] BUG-NNN` — each issue is the
canonical record; retests and workaround changes land there as
comments). This list tracks the **latest upstream
only** — resolved issues are pruned (git history and the CHANGELOG
keep the record).

Last retested: **2026-12-10** (nodedb 0.7.0-dev). Upstream `main` at
`05905cb68` fixes BUG-086, BUG-090, BUG-091 and BUG-093, so their notes
are pruned. BUG-092 is partly fixed there, and the vector index entry
covers the rest. The native `AS OF SYSTEM TIME NULL` gap was found on
`05905cb68`. The
`joins(...).update_all` entry was retested on `0a23cba1a`. The
`RETURNING` transaction entry was found there on 2026-12-09. The other
entries were retested against `fb077ae98`. Everything tracked before
`fb077ae98` is fixed and pruned except the entries below.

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
- **Delete tombstones in bitemporal history** — NodeDB records a delete as
  a version that repeats the old values. `versions` and `history` hide it.
  Pass `include_tombstones: true` to see it.
- **`schema_migrations` / `ar_internal_metadata`** — NodeDB-aware
  subclasses use `CREATE COLLECTION` + raw unqualified SQL (the
  metadata collection is keyed on NodeDB's mandatory `id` column);
  `rails db:migrate`, `db:schema:load`, and `db:prepare` work
  normally. Over native, `db:prepare` does not create a missing
  database.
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
- **NodeDB rejects `RETURNING` inside a transaction on KV, columnar,
  spatial, timeseries and vector** — Rails transactional tests run each
  example in one. The adapter leaves `RETURNING` off when the `INSERT`
  sets the key, so `create!` works. Inside a transaction on these engines:
  - `insert_all` and `upsert_all` return no rows. A caller cannot see
    which rows `insert_all` skipped.
  - A raw `connection.insert` that sets the key returns `nil`.
  - A `returning:` list other than the primary key raises.
- **Native transport decode gaps** — a timestamp arrives as
  `[<microseconds>]` and a geometry as its SRID (`4326`), with no
  coordinates. pgwire returns a `Time` and GeoJSON. Native connections
  also run without prepared statements, because the shim has no
  `prepare`. On `05905cb68`, a native `SELECT * ... AS OF SYSTEM TIME
  NULL` on a `document_strict` collection names only the declared
  columns, so a raw read loses the `_ts_*` values. `versions` and
  `history` name their columns and keep them. Native decoding is on
  hold until an official client ships.
- **`joins(...).update_all` raises** — on AR 8.1 it emits
  `UPDATE ... FROM ... JOIN`, and NodeDB rejects a `JOIN` in an
  `UPDATE ... FROM` source. Scope the update through a subquery instead:
  `where(id: relation.select(:id)).update_all(...)`. `joins(...).delete_all`
  works.
- **Vector search on a schemaless collection needs a vector index** —
  with no index, `search_vector` raises `ActiveRecord::StatementInvalid`
  with `not found`. The message does not name the missing index. Create
  the index with `create_vector_index`. Two cases raise no error:
  - With `filter:`, it returns the rows in squared L2 order. `distance`
    and `surrogate` are `nil`.
  - A collection created again under a dropped name returns `[]`. That
    happens when the dropped collection had a vector index.

  A `document_strict` collection with a declared `VECTOR(n)` column
  needs no index (checked in psql).
