# Known issues

NodeDB-side quirks and limits, grouped by what they mean for adapter
users. Per-bug reproductions and workaround details live in the
[issue tracker](https://github.com/mkhairi/activerecord-nodedb-adapter/issues?q=%22%5Bupstream%3ANodeDB%5D%22)
(titles prefixed `[upstream:NodeDB] BUG-NNN` — each issue is the
canonical record; retests and workaround changes land there as
comments). This list tracks the **latest upstream
only** — resolved issues are pruned (git history and the CHANGELOG
keep the record).

The adapter needs NodeDB 0.7.3 or newer. This list leaves out what 0.7.3 fixes.

Last suite run: **2027-01-02**, on released 0.7.3. The full suite passed on it. The entries on `distinct`, sorts by a search function,
spatial filters, row locks and joins were retested on 2026-12-31, on the 0.7.3
candidate at `0c33d782e`.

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
  via ensure, bounded waiting, reentrancy per connection,
  `advisory_lock_exists?`, and `NODEDB_ADVISORY_LOCK_PREFIX`
  namespacing. A nested call for a held lock runs only on the same connection
  and in the same thread. On another connection it waits, and without
  `timeout_seconds:` it waits until the lock is stale. Caveat: not session-scoped — a crashed holder's lock
  is stolen after `advisory_lock_ttl` seconds (config, default 3600).
  Take the lock before you open a transaction. Inside one, the adapter
  raises `AdvisoryLockInTransaction` unless the caller already holds that
  lock, because NodeDB checks the lock row only at COMMIT. Running the
  migrator inside an open transaction raises too. `advisory_locks: false`
  in the database config turns its lock off. A test that wraps each
  example in a transaction must turn that off
  (`self.use_transactional_tests = false`) for locked code.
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

- **`schema.rb` does not hold every index** — it holds `add_index` for
  btree indexes of a lower-case table, and `create_fulltext_index` for
  lower-case, one-column fulltext indexes. It holds `create_vector_index` for
  a vector index that holds a vector at the time of the dump. NodeDB does not
  report the metric of an empty one, so that index gets a comment line. The
  dump of the same schema can then differ between a database with rows and one
  without. A vector index with its own `INDEX_TYPE`, `M` or `EF_CONSTRUCTION`
  gets a comment line too. Sparse, spatial and sorted
  indexes get a comment line only. `db:migrate` on an empty database loads
  `schema.rb` and marks its migrations as run, so a `create_*` call in a
  migration does not run there. Run these calls from `db/seeds.rb` or a setup
  task. A btree index on a nested field such as `$.a.b` gets a comment line
  too. A mixed-case collection is not in `schema.rb` at all.
- **`schema.rb` does not hold every vector-engine collection** — NodeDB does
  not report the `WITH` options of the vector engine. The dumper takes
  `vector_field` and `dim` from the `VECTOR(n)` column. A collection with two
  or more of them gets a comment line. `metric`, `m`, `ef_construction`,
  `quantization`, `storage_dtype` and `payload_indexes` are never in
  `schema.rb`, so a load uses the server defaults, such as `cosine`.
- **The index options of a vector-engine collection are fixed** — NodeDB cannot
  change `metric`, `m` and `ef_construction` once the index holds vectors.
  Create a new collection with the options that you want, and copy the rows.
- **`schema.rb` can miss the CRDT option** — no catalog reports it, so the
  dumper reads it from the plan of a `DELETE` that it does not run. For a
  collection without a primary key, and for a user who cannot write to the
  collection, the dump leaves out `engine_options: {crdt: true}` without a
  message. A load then creates a plain collection. Dump as a user who can
  write, and declare a primary key.
- **`schema.rb` does not hold row policies** — every task that loads
  `schema.rb` leaves them out: `db:schema:load`, `db:setup`, `db:reset`, and
  `db:prepare` or `db:migrate` on a missing or empty database when
  `db/schema.rb` exists. After it, every row is visible to every user of the
  tenant who can read the collection. `db:prepare` and `db:migrate` create a
  missing database in every environment, production included. Create the
  policies again before you let users in. With `SCHEMA=none`, both tasks find
  no schema file and run the migrations, so policies created in migrations
  exist. Outside production Rails then writes the dump to `./none`.
  `schema.rb` also leaves out triggers, procedures,
  continuous aggregates, change streams and schedules.
- **`schema.rb` does not hold every materialized view** — it holds a view as
  an `execute` line when it also creates the source of the view. Otherwise it
  holds a comment line: for a source that is a mixed-case collection, ignored
  or dropped, and for a view on such a view. A `STREAMING` view gets a comment
  line too, because NodeDB does not report its query. Only the `ON` source
  counts: a view whose query joins another collection that `schema.rb` does
  not create still loads, and `REFRESH MATERIALIZED VIEW` then raises `query
  planning failed`. A view that joins a later view loads too, and a refresh
  before that view is refreshed gives no rows and no error. Indexes on a view
  whose name is not plain lower-case are left out.
- **`schema.rb` does not hold the owner of a materialized view** — the user
  who loads the schema owns the views. To keep another owner, create the view
  as that user.
- **A loaded materialized view is empty** — NodeDB does not fill a view when
  it creates it. Run `REFRESH MATERIALIZED VIEW <name>` after you load the
  data, the source of a view on a view first.
- **A `schema.rb` from `0.1.0.alpha.29` or older holds a view as a plain
  collection** — a load creates an empty collection with its name, and
  `CREATE MATERIALIZED VIEW` then raises "already exists". Dump the schema
  again from a database that has the view. In a database that has the
  collection, run `DROP COLLECTION <name> PURGE` before you create the view.
- **`db:purge` deletes more than collections** — it also deletes continuous
  aggregates with their buckets, retention policies with their tiers,
  procedures, alerts, topics with their messages and synonym groups.
  `db:test:prepare` purges the test database, and `schema.rb` does not create
  these again. Create them in the test setup. For a user that is not an
  admin, the purge leaves each of these that NodeDB refuses to drop, without a
  message. When one of them is an aggregate, a retention policy or an alert on a
  collection, NodeDB also refuses to drop that collection.
  The purge then raises, and the message names the object. The collections that
  come later in the list stay.
- **`drop_table` and `drop_collection` can raise** — NodeDB refuses to drop a
  collection that has a continuous aggregate, a retention policy or an alert. The
  message names each one. Drop these first.
- **`db:purge` keeps types, sequences and functions** — `schema.rb` can refer
  to them and does not create them. Creating one again raises "already
  exists". A sequence keeps its value. The sequence of a `serial` column goes
  with its collection.
- **`db:purge` keeps an alert whose name contains a double quote or a control
  character** — NodeDB cannot drop it. The purge prints a warning and goes on.
  NodeDB refuses to drop the collection of such an alert, so the purge raises
  after the warning.
  `db:drop` removes the database with the alert. NodeDB does not drop its
  `default` database.
- **`WHERE` predicates and `COLLATE NOCASE` are lost** — NodeDB reports
  neither. A partial unique index reloads as a full one, so a reload can
  reject rows.
- **Multi-column indexes and `rename_index`** — NodeDB rejects both.
- **`remove_index` takes plain names only** — letters, digits, `_` and `$`,
  and not the word `if`. Another name raises `ArgumentError`.
- **`upsert_all` and `insert_all` with `unique_by:`** — NodeDB rejects a
  conflict target other than the primary key.
- **A superuser with tenants** — NodeDB shows a superuser the unique indexes
  of every tenant. `indexes` raises when another tenant holds a table of the
  same name, and a btree index name of your table is unique in some of those
  tables and not in all. The same error reaches a `schema.rb` dump,
  `index_exists?`, `remove_index` by column, `insert_all`, `upsert_all` and a
  uniqueness validation on update. Connect as a user of one tenant.
- **`db:migrate` after `db:rollback` for a migration that creates a
  collection or a table** — a drop keeps the name until NodeDB purges it,
  seven days by default. In a transaction, NodeDB refuses to create that name
  again: `CREATE COLLECTION over soft-deleted collection cannot run inside a
  transaction block`. Create the collection in a migration of its own with
  `disable_ddl_transaction!`, or run `DROP COLLECTION <name> PURGE` as an
  admin first. Both ways delete the dropped rows. To get the dropped rows back,
  run `UNDROP COLLECTION <name>` instead. The collection then exists, and
  `db:migrate` raises `already exists`. Skip the create in that migration
  when `collections.include?("<name>")`.
- **Index reflection inside a transaction** — `SHOW INDEXES` sees uncommitted
  DDL, `pg_constraint` and `pg_class` do not. This includes a migration.
  Until COMMIT, a new unique index reports `unique: false`. A unique name
  that you drop and add again as non-unique still reports `true`. For a
  table created in the transaction, `indexes` raises when it has a btree
  index. Call `disable_ddl_transaction!` in a migration that reads indexes.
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
- **A CRDT collection replaces a row without an error** — `create!` and
  `insert_all!` with an id that exists replace the whole row, and columns that
  you do not give become NULL. Use a new id for each row.
- **A CRDT collection refuses some writes** — `insert`, `insert_all`, `upsert`,
  `upsert_all`, `increment!`, `update_counters` and `create!` without an id
  raise. `update_all` and `delete_all` raise without a condition on the primary
  key. See [crdt.md](crdt.md).
- **`count`, `distinct` and `size` on an unloaded relation raise on
  `within_bbox` and `within_distance`** — NodeDB rejects an aggregate or a
  DISTINCT over a spatial filter. Use `.pluck(:id).size`. After a filter,
  `count` also raises on `order_by_distance`.
  [spatial.md](spatial.md#limits) lists the other limits.
- **Row locks** — `lock`, `lock!` and `with_lock` raise
  `ActiveRecord::StatementInvalid`. Use a transaction and
  retry it on SQLSTATE 40001, optimistic locking with `lock_version`, or
  `with_advisory_lock` around the transaction. The adapter raises for an advisory
  lock inside an open transaction.
- **A record load with the columns of two rows raises** — for
  `SELECT a.*, b.*` or `select("*")` on a join, the adapter raises
  `ArgumentError` when two columns of one name differ in a row. The record gets
  the id of the wrong row otherwise. Select `"t".*`, or the columns by name.
- **`distinct` with a sort by `vector_distance` or `sparse_score`** — on one
  collection, it raises `ActiveRecord::StatementInvalid`. For a distance,
  compute the value in a subquery and sort outside it:

  ```ruby
  scored = Item.select("id, topic, vector_distance(emb, ARRAY[0.0, 0.0]) AS d")
  Item.from(scored, :items).distinct.order(:d).pluck(:topic, :d)
  ```

  For a sparse score, sort the subquery by `sparse_score(...) DESC`, then apply
  `distinct` outside it. NodeDB refuses `sparse_score` in a subquery that has no
  sort.
- **`select("*")` on a join with a subquery or a CTE** — for a CTE, NodeDB names
  the columns `c.id` and `orders.id`, so the record has a nil id. For a subquery,
  it names both columns `id`, and the record load raises `ArgumentError` when they
  differ. Select the columns by name:
  `select("orders.id AS id, orders.customer_id AS customer_id")`.
- **Native connections run without prepared statements** — the native
  shim has no `prepare`.
- **`joins(...).update_all` raises** — on AR 8.1 it emits
  `UPDATE ... FROM ... JOIN`, and NodeDB rejects a `JOIN` in an
  `UPDATE ... FROM` source. Scope the update through a subquery instead:
  `where(id: relation.select(:id)).update_all(...)`. `joins(...).delete_all`
  works.
