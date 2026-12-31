# Known issues

NodeDB-side quirks and limits, grouped by what they mean for adapter
users. Per-bug reproductions and workaround details live in the
[issue tracker](https://github.com/mkhairi/activerecord-nodedb-adapter/issues?q=%22%5Bupstream%3ANodeDB%5D%22)
(titles prefixed `[upstream:NodeDB] BUG-NNN` — each issue is the
canonical record; retests and workaround changes land there as
comments). This list tracks the **latest upstream
only** — resolved issues are pruned (git history and the CHANGELOG
keep the record).

Last suite run: **2026-12-31** (`main` at `7c735b314`). The full suite
passed on it. Of the entries, only those on your own `vector_distance` sort and
on `text_match` with the vector engine were retested on that build. Those on row
locks, spatial filters, `select("*")` on a join, queries around a join, sorted
joins and `db:purge` were last retested on `38d9d9f91`. The notes below name the older builds of each entry's
own retest. Upstream `main` at
`8fd197474` fixes BUG-097 and BUG-098. `7e636b3ff` fixed BUG-095, so its
note is pruned. `cab3268e4` fixed
BUG-092 and BUG-094. `05905cb68` fixed BUG-086, BUG-090, BUG-091 and
BUG-093. The `joins(...).update_all` entry was retested on `0a23cba1a`. The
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
- **A join with an order** — NodeDB returns NULL in the renamed columns of a
  join, without an error, when each sort key is a column that is not selected
  under its own name. Measured on released 0.7.2, `6dc90172e`, `9d7f4d910`,
  `79440ea82` and `65122e5b6`. `38d9d9f91` returns the values. `eager_load` renames every column, so its records
  had nil attributes and empty associations. The adapter adds a constant last
  sort key to a join with an order, except with `distinct` or `group`:
  `ORDER BY "orders"."total" ASC, NULL`. The order of the rows stays the same.
  Your own SQL needs the key too, in
  `find_by_sql` and in `from("orders JOIN customers ON ...")`.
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
- **The vector engine ignores `metric`, `m` and `ef_construction` when it
  builds its index, on builds before `79440ea82`, released 0.7.2 included** —
  these builds always use cosine, M 16 and EF 200.
  With `metric: "l2"`, a search is correct at first and then misses near rows,
  without an error. This starts when NodeDB seals a segment, by default at
  65,536 rows. Create the index yourself, with the same metric, before the
  first row is stored:

  ```ruby
  create_collection :items, engine: :vector,
    engine_options: {vector_field: "embedding", dim: 384, metric: "l2"} do |t|
    t.text :id, primary_key: true
    t.vector :embedding, dim: 384
  end
  create_vector_index :idx_items_emb,
    on: :items, column: :embedding, metric: :l2, dim: 384
  ```

  `create_vector_index` does not set `M` or `EF_CONSTRUCTION`. For those, run
  `execute "CREATE VECTOR INDEX idx_items_emb ON items (embedding) METRIC L2 M
  32 EF_CONSTRUCTION 400 DIM 384"` instead. To check a collection that holds
  rows, run `SHOW VECTOR INDEX status ON items.embedding` and compare `metric`,
  `hnsw_m` and `hnsw_ef_construction`. NodeDB cannot change them once the index
  holds vectors: create a new collection with the index and copy the rows.
  Found on `6dc90172e`. `79440ea82` builds the index with the options that you
  give.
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
  collection, NodeDB `38d9d9f91` and newer also refuse to drop that collection.
  The purge then raises, and the message names the object. The collections that
  come later in the list stay.
- **`drop_table` and `drop_collection` can raise** — NodeDB `38d9d9f91` and newer
  refuse to drop a collection that has a continuous aggregate, a retention policy
  or an alert. The message names each one. Drop these first. Older builds,
  released 0.7.2 included, drop the collection and leave these in place.
- **`db:purge` keeps types, sequences and functions** — `schema.rb` can refer
  to them and does not create them. Creating one again raises "already
  exists". A sequence keeps its value. The sequence of a `serial` column goes
  with its collection.
- **`db:purge` keeps an alert whose name contains a double quote or a control
  character** — NodeDB cannot drop it. On builds before `65122e5b6`, released
  0.7.2 included, the same holds for a procedure whose name contains a space.
  The purge prints a warning and goes on. NodeDB `38d9d9f91` and newer refuse to
  drop the collection of such an alert, so the purge raises after the warning.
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
- **`add_index(unique: true)` on duplicate values in a migration, on builds
  before `79440ea82`, released 0.7.2 included** — NodeDB
  raises at COMMIT and creates no index, but keeps the rest of the
  migration. Rails records the version, so a second `db:migrate` does
  nothing, and a `db:rollback` of that version raises because the index does
  not exist. After this error, remove the duplicates and add the index in a
  new migration. Released 0.7.2 is different: it still lists the index, but the
  index checks no write. Remove it before you add it again.
  To prevent the error, add a unique index to a table with rows in a
  migration of its own, and call `disable_ddl_transaction!` in it. The error
  then leaves the version unrecorded, and `db:migrate` can run again.
  Other statements before `add_index` in that migration stay applied.
  On `79440ea82`, `add_index` itself raises. Without `disable_ddl_transaction!`
  the whole migration rolls back, and `db:migrate` can run again after you
  remove the duplicates.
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
  `count` also raises on `order_by_distance`. On builds before `38d9d9f91`,
  released 0.7.2 included, `ids` and `pluck` raise there too.
  [spatial.md](spatial.md#limits) lists the other limits.
- **Row locks** — `lock`, `lock!` and `with_lock` raise
  `ActiveRecord::StatementInvalid` on NodeDB `38d9d9f91` and newer. Older builds,
  released 0.7.2 included, take no lock and raise no error. Use a transaction and
  retry it on SQLSTATE 40001, optimistic locking with `lock_version`, or
  `with_advisory_lock` around the transaction. The adapter raises for an advisory
  lock inside an open transaction.
- **A sort by `vector_distance` in your own SQL can return and delete other
  rows** — with a filter by primary key only, NodeDB `38d9d9f91` also returns the
  rows whose vector is NULL, when the key does not match them. `delete_all` on
  such a relation deletes them. `7c735b314` and newer return only the rows that
  match. On `38d9d9f91`, add the condition
  `where.not(embedding: nil)`. `nearest_vector` and `search_vector` leave these
  rows out. Leave the condition out for the vector engine, as the next entry tells.
- **`where(embedding: nil)` on the vector engine matches every row** — so
  `delete_all`, `destroy_all` and `update_all` on it change every row.
  `where.not(embedding: nil)` matches no row. Neither raises an error. Seen on
  released 0.7.2, `65122e5b6`, `38d9d9f91` and `7c735b314`, for the vector column
  only. Do not use these conditions: each row of this engine has a vector.
  `nearest_vector` and `search_vector` are not affected.
- **`hybrid_search` on the vector engine returns a nil vector** — the records and
  their order are right, but the vector attribute is nil. Seen on the same builds.
  Call `reload` on a record to read its vector, or use a `document_strict`
  collection. Builds before `38d9d9f91`, released 0.7.2 included, also ignore the
  text rank there.
- **`text_match` on the vector engine** — NodeDB `38d9d9f91` returns NULL for the
  vector and the distance, and the order is wrong. `search_vector` with such a
  `filter:` returns no rows. `nearest_vector` with such a condition returns
  records with a nil vector and a nil `search_distance`, in a wrong order. On
  older builds `search_vector` matches no row, and `nearest_vector` raises on
  released 0.7.2. `7c735b314` and newer return the right values and order. On the
  other builds, use a `document_strict` collection.
- **A join of a collection to itself** — on builds before `65122e5b6`, released
  0.7.2 included, NodeDB returns the columns of both sides for `"t".*`, unless
  the collection is schemaless. `65122e5b6` returns the columns of `"t"` only.
  The adapter raises `ArgumentError` when a record load has the whole column list
  twice, or one column name twice with different values. `SELECT a.*, b.*` and
  `select("*")` raise on every build. On the older builds, for
  `Node.joins(:parent)`, select the columns by name, use `preload` or
  `eager_load`, or set `self.enumerate_columns_in_select_statements = true` on
  the model. Do not set it on a model of a schemaless collection: it leaves
  out the fields that the model does not declare.
- **Joins on builds before `9d7f4d910`, released 0.7.2 included** — a join of
  a collection to itself can return wrong rows, without an error. The same
  query can be right on one collection or connection and wrong on another:
  - `eager_load`, columns by name, `ids` and `pluck` can return NULL ids and
    values. `count` was right in each test.
  - `"t".*` with an added column can load wrong records and not raise. With an
    expression, such as `select("nodes.*, 1 AS extra")`, the ids and values are
    NULL. With a column of the parent, the records hold the ids of the parents,
    so a write goes to the parent row.
  - `delete_all`, and `update_all` with a limit, can change no row. They
    changed no wrong row in the tests.
  - `preload` reads the right rows.

  A join with `distinct` or with an added computed column returns NULL in the
  extra columns, and a record load then raises. Select the columns by name for
  a join of two collections. `9d7f4d910` returns the right rows for all of
  these, except that `"t".*` holds both sides on builds before `65122e5b6`.
- **A sort by `vector_distance` or `sparse_score` in your own SQL** — on
  `65122e5b6` the direction applies, and `distinct` on one collection raises
  `ActiveRecord::StatementInvalid`. Builds before it, released 0.7.2 included,
  ignore the direction and `DISTINCT`, without an error. Measured on
  `document_strict` collections, on `65122e5b6`, `79440ea82` and released 0.7.2.
  On the older builds, `DESC` on a distance returns the nearest rows, `ASC` on a
  sparse score returns the highest scores, and `distinct` keeps the duplicates.
  A subquery gives the right order and distinct rows on every build. For a
  distance, compute the value in the subquery and sort outside it:

  ```ruby
  scored = Item.select("id, topic, vector_distance(emb, ARRAY[0.0, 0.0]) AS d")
  Item.from(scored, :items).order("d DESC").limit(10)
  Item.from(scored, :items).distinct.order(:d).pluck(:topic, :d)
  ```

  For a sparse score, sort the subquery by `sparse_score(...) DESC` and give it
  a limit that covers the rows, then sort outside it. NodeDB refuses
  `sparse_score` in a subquery that has no sort. Without the limit, the subquery
  holds at most 10 rows on builds before `65122e5b6`, released 0.7.2 included,
  without an error.
- **`select("*")` on a join with a subquery or a CTE** names the columns `c.id`
  and `orders.id`, so the record has a nil id. For a join with a subquery,
  `65122e5b6` names both columns `id`, and the record load raises
  `ArgumentError` when they differ. Select the columns by name:
  `select("orders.id AS id, orders.customer_id AS customer_id")`.
- **A query around a join**, such as
  `Order.from(Order.joins(:customer), :orders)`, reads NULL for each column that
  it names, without an error, when it has a condition, an order or an aggregate.
  `38d9d9f91` returns the values. Measured on `65122e5b6`: `pluck` gives nil, `sum` 0, `maximum` nil and
  `exists?(id: ...)` false, and `group(...).count` has one nil key. A record
  load is right. So are `count`, `pluck` and `ids` without a condition or an order.
  On older builds, released 0.7.2 included, a join with a subquery gives nil from
  a plain `pluck` too. Select the columns by name in the query that holds the
  join: `Order.from(Order.joins(:customer).select(:id, :total), :orders)`.
- **Native connections run without prepared statements** — the native
  shim has no `prepare`.
- **`joins(...).update_all` raises** — on AR 8.1 it emits
  `UPDATE ... FROM ... JOIN`, and NodeDB rejects a `JOIN` in an
  `UPDATE ... FROM` source. Scope the update through a subquery instead:
  `where(id: relation.select(:id)).update_all(...)`. `joins(...).delete_all`
  works.
