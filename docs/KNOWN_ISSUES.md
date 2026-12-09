# Known issues

NodeDB-side quirks and limits, grouped by what they mean for adapter
users. Per-bug reproductions and workaround details live in the
[issue tracker](https://github.com/mkhairi/activerecord-nodedb-adapter/issues?q=%22%5Bupstream%3ANodeDB%5D%22)
(titles prefixed `[upstream:NodeDB] BUG-NNN` — each issue is the
canonical record; retests and workaround changes land there as
comments). This list tracks the **latest upstream
only** — resolved issues are pruned (git history and the CHANGELOG
keep the record).

Last retested: **2026-12-08** (nodedb 0.7.0-dev). The
`joins(...).update_all` entry was retested against upstream `main` at
`0a23cba1a`, where BUG-078 and BUG-087 to BUG-089 are fixed and pruned.
The vector `metric` entry was found on `0a23cba1a`. The vector index,
KV `ttl` and `RETURNING` transaction entries were found there on
2026-12-09. The other entries were retested against `fb077ae98`.
Everything tracked before `fb077ae98` is fixed and pruned except the
entries below.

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
- **A multi-row KV write gives every row one `ttl`** — NodeDB applies
  the last non-NULL `ttl` in the statement to every row, so a row can
  expire early (BUG-093). `insert_all` and `upsert_all` raise
  `ArgumentError` when the rows carry different `ttl` values. Split the
  call so each batch shares one `ttl`, or write each key with `kv_set`.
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
  `prepare`. Native decoding is on hold until an official client ships.
- **`joins(...).update_all` raises** — on AR 8.1 it emits
  `UPDATE ... FROM ... JOIN`, and NodeDB rejects a `JOIN` in an
  `UPDATE ... FROM` source. Scope the update through a subquery instead:
  `where(id: relation.select(:id)).update_all(...)`. `joins(...).delete_all`
  works.
- **A vector index `metric` has no effect on search** —
  `search_vector` emits `SEARCH ... USING VECTOR`, which ranks by squared
  L2 for every metric. `distance` is the squared L2 distance, so
  `metric: :cosine` and `:dot` give the same results as `:euclidean`.
  With unit-length embeddings the order matches cosine. For cosine order
  on other vectors, query
  `ORDER BY vector_cosine_distance(embedding, ARRAY[...]) LIMIT k`
  through `select_all`.
- **Vector search on a schemaless collection needs its index first** —
  with no vector index, `search_vector` returns `[]` and raises no error.
  An index created after rows exist leaves those rows out of search
  until NodeDB restarts or an `UPDATE` rewrites them. Stored rows stay
  intact. Create the index before inserting rows. On a populated
  collection, restart NodeDB after `create_vector_index`. Before the
  restart, purge or undrop every soft-dropped `document_strict`
  collection. A soft-dropped one with rows written in a transaction
  blocks startup (BUG-086). A `document_strict` collection with a
  declared `VECTOR(n)` column returns its rows in both cases (psql only).
