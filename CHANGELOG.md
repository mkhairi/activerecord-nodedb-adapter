# Changelog

All notable changes to `activerecord-nodedb-adapter` are recorded here.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/)
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

Pre-`1.0` alpha line: APIs may change between alpha releases without
deprecation. Bump `N` in `0.1.0.alpha.N` for any user-visible change.

## [Unreleased]

## [0.1.0.alpha.39] — 2027-01-02

Requires NodeDB 0.7.3 (`c2110d5d7`) or newer and `nodedb-ruby >= 0.1.0.alpha.23`.

### Changed

- **Breaking:** the adapter requires NodeDB 0.7.3 or newer. It no longer works
  around the errors of older builds. On those, `eager_load` with an order can
  return nil attributes, and a missing database can raise
  `ActiveRecord::StatementInvalid` in place of `ActiveRecord::NoDatabaseError`.
- **Breaking:** the rows of `search_vector` have no `"surrogate"` key. NodeDB does
  not return that value.
- **Breaking:** `distinct` on a ranked search raises the
  `ActiveRecord::StatementInvalid` of NodeDB, also from `pluck`, `pick` and
  `count(:column)`. Before, these raised `ArgumentError`. `count("DISTINCT column")`
  still does. With a subquery in `where`, `nearest_vector(...).distinct.pluck` now
  works.
- A record load raises `ArgumentError` for two columns of one name only when their
  values differ. `SELECT a.*, b.*` with equal rows, or with no rows, loads.

### Removed

- The constant `NULL` sort key on a join with an order.

## [0.1.0.alpha.38] — 2027-01-02

Tracks NodeDB upstream `main` at `c2110d5d7`. Requires NodeDB upstream
`main` at `6dc90172e` or newer and `nodedb-ruby >= 0.1.0.alpha.23`.

### Fixed

- Over pgwire, each bound integer, float, decimal and boolean carries its type.
  Before, a schemaless collection stored them as text. `where("n > ?", 10)` compared
  text, so it matched 5. On NodeDB `c2110d5d7`, `where(n: 5)` found no row whose `n`
  is a number. Typed columns were right.

  Rows that an older version wrote over pgwire still hold text. `where(ok: true)` no
  longer finds them, and on NodeDB `c2110d5d7` no number filter does. Convert each
  such field once, when you upgrade:

  ```sql
  UPDATE readings SET n = CAST(n AS BIGINT), f = CAST(f AS FLOAT), d = CAST(d AS DECIMAL), ok = CAST(ok AS BOOLEAN);
  ```

  A bound integer against a TEXT column, `where("code = ?", 5)`, now raises
  `operator does not exist: text = integer`. Against a TEXT primary key it raises
  nothing, and on NodeDB `c2110d5d7` a `count` is 0. Pass a String, or use the hash
  form, `where(code: 5)`, which converts it.

### Documentation

- The known issues name `7c735b314` as the build that fixes two vector entries:
  your own `vector_distance` sort with a filter by primary key, and `text_match`
  on the vector engine.

## [0.1.0.alpha.37] — 2026-12-30

Tracks NodeDB upstream 0.7.2 at `38d9d9f91`. Requires NodeDB upstream
`main` at `6dc90172e` or newer and `nodedb-ruby >= 0.1.0.alpha.23`.

### Added

- `show_tenants` without a name lists every tenant, as does
  `show_tenants(:all)`. A nil or blank name still raises `ArgumentError`.

### Changed

- **Breaking**: on NodeDB `65122e5b6` and newer, `distinct` on `nearest_vector` or
  `nearest_sparse` of one collection raises `ActiveRecord::StatementInvalid`, also
  with the primary key selected. NodeDB refuses the statement. Use `hits.uniq` or
  `hits.map(&:topic).uniq`. Measured on `document_strict` collections.
- **Breaking**: `nearest_vector` and `search_vector` leave out every row without a
  vector. Before, a schemaless, `kv` or `columnar` collection without a vector
  index returned them last, with a nil distance. A `nearest_vector` relation
  raises `ArgumentError` after `unscope(:where)`, `except(:where)` or `only`,
  because these remove the condition on the vector column.

### Fixed

- On NodeDB `38d9d9f91`, `nearest_vector` with a condition on the primary key
  only no longer returns rows without a vector that do not match, and
  `delete_all` no longer deletes them.
- `search_distance` is nil for a NaN distance. It was 0.0, which reads as an
  exact match.
- `db:purge` works on NodeDB `38d9d9f91`, which refuses to drop a collection that
  has a continuous aggregate, a retention policy or an alert. The purge drops
  these first.
- A vector column of a `document_strict` collection in a raw result no longer
  prints `unknown OID 1021` on NodeDB `38d9d9f91`. `cast_values` gives an Array.
- `ActiveRecord::NoDatabaseError` holds the connection pool on NodeDB `65122e5b6`
  and newer, which refuse a login to a missing database over pgwire. On these
  builds it is also raised for a config without `database:` and for a missing
  `postgres` database, and `database_exists?` returns false for both.
- `eager_load` with an order, `eager_load(...).first`, and `includes` with
  references and an order return the attributes and the associations. Before, the
  attributes were nil and the associations empty, without an error. A column of a
  join under an alias, such as `select("customers.name AS customer_name")`, keeps
  its value with an order too. NodeDB returns NULL there, so the adapter adds the
  sort key `NULL` to a join with an order, except with `distinct` or `group`.

### Documentation

- Known issues: `lock`, `lock!` and `with_lock` raise on NodeDB `38d9d9f91`.
  Older builds take no lock.
- Known issues: a sort by `vector_distance` in your own SQL needs
  `where.not(embedding: nil)` on NodeDB `38d9d9f91`.
- The notes on sorted joins, on a `from` around a join and on spatial filters
  name `38d9d9f91`, which fixes them.
- `surrogate` in a `search_vector` row is nil on NodeDB `38d9d9f91`.
- Known issues: a condition, an order or an aggregate on a `from` around a join
  gives nil on NodeDB `65122e5b6` too. The note named older builds only.
- The notes on self-joins, ranked sorts, `distinct`, `select("*")` on a join,
  unknown `engine_options:` keys and `db:purge` name the builds that they apply
  to: before `65122e5b6`, released 0.7.2 included.

## [0.1.0.alpha.36] — 2026-12-26

Tracks NodeDB upstream 0.7.2 at `79440ea82`. Requires NodeDB upstream
`main` at `6dc90172e` or newer and `nodedb-ruby >= 0.1.0.alpha.23`.

### Changed

- **Breaking**: `distinct` on `nearest_vector` or `nearest_sparse` raises
  `ArgumentError` when NodeDB returns duplicates. That needs a select list
  without the primary key, as in `hits.reselect(:topic).distinct`, because NodeDB
  ignores DISTINCT there. `count` and `size` raise too. `distinct.pluck` already
  raised.

### Fixed

- `count` and `size` of a `distinct` ranked search agree with its records. With a
  join and a select list without the primary key, they counted the keys.

### Documentation

- The notes on a failed unique index in a migration, the vector engine options,
  `sparse_score` and sparse vector text name the builds that they apply to:
  before `79440ea82`, released 0.7.2 included.
- Known issues: NodeDB ignores the direction and `DISTINCT` of a sort by
  `vector_distance` or `sparse_score`.
- Known issues: `select("*")` on a join with a subquery gives a nil id, and
  `pluck` on a `from` around such a join returns nil.

## [0.1.0.alpha.35] — 2026-12-26

Tracks NodeDB upstream 0.7.2 at `9d7f4d910`. Requires NodeDB upstream
`main` at `6dc90172e` or newer and `nodedb-ruby >= 0.1.0.alpha.23`.

### Added

- `nearest_vector(column = nil, embedding, limit:)` returns a relation of
  records, nearest first, with `search_distance`.
- `group_by_bucket(interval, column: :timestamp)` on a `NodeDB::Timeseries`
  model. It groups by `time_bucket`, so `count`, `sum`, `average`, `minimum`
  and `maximum` work without raw SQL. The keys are Times.
- `graph_path(from:, to:, type:, max_depth:)` returns the node ids of the
  shortest path, or `[]` when no path fits inside `max_depth:`. A `weight` other
  than 1.0 on a crossed edge makes it a weighted search.
- `graph_traverse` takes `type:`, one edge type or an Array or Set of them.
- `graph_insert_edge`, `graph_delete_edge`, `graph_traverse` and `graph_path`
  take a record of the same table as a node id and send its `id`. A record of
  another table or with a composite primary key raises `ArgumentError`.
- `create_rls_policy` and `drop_rls_policy` for NodeDB row policies. `change`
  can reverse both. A drop needs `using:` for that. See `docs/row_policies.md`.
- `schema.rb` writes a comment for each row policy of a dumped collection.
  NodeDB does not report the predicate, so a schema load creates no policy. A
  login that cannot list policies gets a comment that the server did not list
  them. Before, the dump left policies out without a word.

### Changed

- **Breaking**: `fts_search` returns a relation of records, best match first,
  with `search_score`. Before, it returned `[{"id" => "a"}]` in no ranked order.

  ```ruby
  # Before
  ids = Post.fts_search("solar").map { |row| row["id"] }
  posts = Post.where(id: ids)

  # After
  posts = Post.fts_search("solar")
  ids = posts.ids
  ```

  `row["id"]` still reads the id of a record. A relation is lazy, so an error
  from NodeDB raises when it loads. A `select` of the scope is kept.
- **Breaking**: `fts_search` raises `ArgumentError` for a scope with an order.
  Before, it kept the order.
- **Breaking**: the `column:` of `fts_search` must be declared with
  `fts_column`, and its letter case is exact. Without `column:`, the first
  declared column is searched.
- **Breaking**: on the relation of `nearest_sparse` and `hybrid_search`, `sum`,
  `average`, `minimum`, `maximum`, `group`, `distinct.pluck`, `distinct.pick`,
  `distinct.count(:column)`, `count("DISTINCT column")`, `unscope(:order)`,
  `except(:order)`, `only` without the order, and a merge into an ordered or
  offset relation raise `ArgumentError`. Before, some raised a NodeDB error. The
  others read or wrote rows outside the ranking, or returned duplicates. For
  `unscope`, `except`, `only` and a merge, the error raises when the relation
  runs. `fts_search` and `nearest_vector` do the same.
- **Breaking**: `preload` and `includes` of an association whose scope is
  `nearest_sparse` or `hybrid_search` raise `ArgumentError` for more than one
  owner. Before, one `limit:` counted the rows of all owners, so an owner got
  too few rows. `fts_search` and `nearest_vector` do the same.
- **Breaking**: `search_vector` accepts only a plain column name.
- **Breaking**: `NodeDB::Bitemporal.as_of` returns a read-only
  `ActiveRecord::Relation`, not an Array of hashes. A row is a model record, so
  values have the model types. `row["status"]` still works. Hash methods such
  as `fetch`, `dig` and `keys` do not exist on a record, and `<<` or `sort!`
  do not exist on the relation. `map(&:attributes)` gives hashes. In a
  condition such as `where(id: relation)` or `where("id IN (?)", relation)`,
  the relation raises `ArgumentError`, because NodeDB applies its time to the
  whole statement.
- **Breaking**: `as_of` applies a `select` of the scope. Before, it ignored it.
- **Breaking**: bulk writes on the `as_of` relation raise `ArgumentError`.
  `new`, `build`, `first_or_initialize` and `find_or_initialize_by` raise too.
  Writes on its records raise `ActiveRecord::ReadOnlyRecord`.
- **Breaking**: `as_of` runs its query when you read the relation, not when you
  call `as_of`. A server error raises at that point.
- **Breaking**: over the native transport, an `as_of` record of a schemaless
  collection returns numbers, booleans and arrays as Strings, as plain reads do.
  The hashes kept their types.
- **Breaking**: `limit:` of `search_vector` and `fts_search` must be a positive
  Integer. A String such as `"10"`, `nil` or `0` raises `ArgumentError`.
  Convert a request parameter with `Integer()` first.
- **Breaking**: `graph_insert_edge`, `graph_delete_edge` and `graph_traverse`
  raise `ArgumentError` for a `nil` or blank node id. Before, `nil` named a
  node `NULL`.
- **Breaking**: the edge type of `graph_insert_edge` and `graph_delete_edge`
  must be a non-blank String or Symbol. Before, `nil` named a type `NULL`.
- **Breaking**: `graph_insert_edge` raises `ArgumentError` for a `BigDecimal`
  or `Rational` `weight` that is not finite as a Float.
- **Breaking**: `graph_traverse` raises `ArgumentError` for a `depth` that is
  not a non-negative Integer. A String such as `"2"` raises too. Before, `nil`
  returned `[]`.
- **Breaking**: the spatial helpers raise `ArgumentError` for a coordinate,
  distance or box value that is not a finite number, and for an `as:` that is
  not a bare identifier. Before, `nil` and `""` became 0.0, and `"3.1abc"`
  became 3.1.
- **Breaking**: `attribute :name, :json` uses the adapter's JSON type, as a
  `JSON` column does. An assigned String that holds JSON is parsed. Before, a
  `TEXT` column or an undeclared field stored it as a JSON string. Stored text
  that is not valid JSON reads as the String. Before, it read as `nil`.
- **Breaking**: a schema read takes the collection name as written. For a
  collection stored as `notes`, `primary_key("Notes")`, `columns("Notes")` and
  `column_exists?("Notes", ...)` raise `ActiveRecord::StatementInvalid`, and
  `data_source_exists?("Notes")` over native is `false`, as it is over pgwire.
  `create_collection "Notes"` sends the name bare, so it stores `notes`.
  `drop_collection "Notes"` sends the name bare too, so it drops `notes`.
  `kv_collection?("Notes")` and `schemaless_collection?("Notes")` raise. A raw
  `INSERT INTO Notes` still works. A model with `self.table_name = "Notes"`
  now raises on `column_names`, `new`, `where` with a Hash, and `find_by_sql`
  that returns a row. Before, those worked, and its queries raised. Set
  `self.table_name = "notes"`.
- **Breaking**: loading records from an `order_by_distance` relation with
  `joins`, `left_joins`, `eager_load` or a `has_many :through` raises
  `ArgumentError`. Before, a joined `id` replaced the id of each record, so a
  write on it went to another row. A join with no column in common raises too.
  `ids`, `count`, `exists?`, `update_all` and `delete_all` work. Use `preload`
  to load an association.
- **Breaking**: a record load raises `ArgumentError` when the result has one
  column name twice with different values, or the whole column list twice.
  NodeDB returns the columns of both sides for a join of a collection to
  itself, so `Node.joins(:parent)` gave records with the id and values of the
  parent, and a write on one went to the parent row. Select the columns by
  name, use `preload` or `eager_load`, or set
  `enumerate_columns_in_select_statements = true` on the model. On a build
  before `9d7f4d910`, use `preload`, because the other three can return NULL
  values there. See `docs/KNOWN_ISSUES.md`. A computed or
  joined column under the name of a real column raises too, such as
  `select("places.*, owners.title AS title")`. Give it another alias.

### Fixed

- A Hash assigned to a geometry column is written as GeoJSON. Before, NodeDB
  rejected it with `not a GeoJSON geometry`.
- `pick` of an SQL expression on the relation of `nearest_sparse` and
  `hybrid_search` reads the best row. Before, it read the row that LIMIT 1 put
  first.
- A `dup` of the relation of `nearest_sparse` or `hybrid_search` keeps the
  checks of the relation. Before, it had none of them.
- `async_count` on the relation of `nearest_sparse` and `hybrid_search` counts
  the rows of the relation.
- `count`, `ids` and `pluck` work on an `order_by_distance` relation. Before,
  they raised. The order now repeats the distance expression. `count` includes
  rows with no geometry. `update_all` and `delete_all` work too, so a call
  that raised can now change rows. After `within_distance` or `within_bbox`,
  `count`, `ids`, `pluck`, `update_all` and `delete_all` still raise.
- A model on a collection with upper-case letters in its name loads its columns
  and primary key, so it reads and writes records. Before, the load raised, or
  read the columns of a lower-case collection of the same name.
- `data_source_exists?` over native finds a collection with upper-case letters
  in its name.
- An in-place change of a JSON column is saved over the native transport. This
  covers a nested Hash key, an Array `<<` and a `store_accessor` write. Before,
  `save!` sent no UPDATE and raised nothing. It also covers a column that the
  model declares with `attribute :name, :json`.
- An in-place change of a vector element is saved. Before, `save!` sent no
  UPDATE on both transports.
- A `BigDecimal` or `Rational` `weight` of `graph_insert_edge` is stored as a
  number. Before, NodeDB read it as 1.0, and `GRAPH PATH` took the wrong path.
  An edge stored earlier keeps the text weight. Insert an edge again to store
  its weight as a number.

### Documentation

- `docs/KNOWN_ISSUES.md` lists the joins that return wrong rows on builds
  before `9d7f4d910`.

## [0.1.0.alpha.34] — 2026-12-25

Tracks NodeDB upstream 0.7.2 at `9d7f4d910`. Requires NodeDB upstream
`main` at `6dc90172e` or newer and `nodedb-ruby >= 0.1.0.alpha.23`.

### Added

- `docs/crdt.md` lists which calls work on a CRDT collection.

### Fixed

- A unique violation in a transaction on a CRDT collection raises
  `ActiveRecord::RecordNotUnique`. It raised `ActiveRecord::SerializationFailure`,
  which tells a caller to retry, and the retry fails again.
- `schema.rb` keeps `engine_options: {crdt: true}`. Before, a load created a
  plain collection. The dump leaves the option out for a collection without a
  primary key, and for a user who cannot write to the collection.

### Documentation

- The known issues say that NodeDB ignores `metric`, `m` and `ef_construction`
  when it builds the index of a vector-engine collection. An `l2` search then
  misses near rows without an error. The workaround is to create the index
  before the first row is stored. The README example now does so.
- `SECURITY.md` says which releases get security fixes and how to report a
  vulnerability in private. It was an unfilled template.

## [0.1.0.alpha.33] — 2026-12-25

Tracks NodeDB upstream 0.7.2 at `6dc90172e`. Requires NodeDB upstream
`main` at `6dc90172e` or newer and `nodedb-ruby >= 0.1.0.alpha.23`.

### Security

- `fts_search` and `search_vector` ignored the scope they were called on.
  `Model.where(tenant_id: 1).fts_search(...)` returned rows of every tenant. A
  `default_scope` and `Model.none` were ignored too. The same is true for
  `as_of`, `versions`, `history`, `kv_get` and `kv_exists?`. `kv_delete`
  deleted rows outside the scope, and `kv_set` overwrote them. All earlier
  releases are affected. The helpers now apply the scope. Upgrade if a scope
  limits which rows a user can see.
- **Breaking**: these helpers raise `ArgumentError` on a scope with a limit, an
  offset, a join, a group, `having`, `distinct`, a custom `from`, a lock, a
  CTE, or `includes` with references. `kv_set` raises on a scope with
  conditions, which includes a `default_scope`, `none` and an STI subclass. Use
  `unscoped { ... }`, or `create!` with the tenant column.
- **Breaking**: `kv_delete` returns the number of deleted rows. It returned the
  raw result object.

### Breaking

- A rollback of a `change` migration that calls `drop_collection`,
  `drop_vector_index`, `drop_fulltext_index`, `drop_array` or
  `execute_nodedb` raises `ActiveRecord::IrreversibleMigration` and runs no
  SQL. Before, the rollback ran the statement again. Use `up` and `down`.
- `create_collection`, the engine helpers and `create_table` with `engine:`
  raise `ArgumentError` for an unknown option. Before, they ignored it. Pass
  engine settings in `engine_options:`. `id: false` stays valid.

### Changed

- Requires `nodedb-ruby >= 0.1.0.alpha.23`, which fixes errors and hangs of the
  `:native` transport.
- The schema dumper writes `create_vector_index` for a vector index that
  holds a vector. An empty index still gets a comment line, because NodeDB
  does not report its metric.
- `fts_search` and `as_of` keep the order of the scope.

### Added

- `create_collection` and the engine helpers take `if_not_exists: true`.
- `NodeDB::SparseVector`: `sparse_vector_column` reads and writes a
  `SPARSEVECTOR` column as a Hash, and
  `nearest_sparse(column, query, limit:)` returns a relation of records, best
  match first, with `search_score`. Without it a Hash was stored as text that
  NodeDB does not index. A value that is not a sparse vector raises
  `ArgumentError`. See `docs/sparse_vector.md`.
- `t.sparse_vector :terms` and `add_column :docs, :terms, :sparse_vector` in
  migrations.
- `NodeDB::HybridSearch`: `hybrid_search(query, embedding:, limit:)` ranks by
  vector distance and BM25 text score in one query, and returns a relation of
  records, best match first, with `search_score`. See `docs/hybrid_search.md`.
- A `SPARSEVECTOR` column reports `SPARSEVECTOR` as its `sql_type`. It was
  `text`.

### Fixed

- `with_advisory_lock` kept the held locks per fiber, for all connections. A
  lock on one database let a nested call with the same name run on another
  database, without a lock there. The adapter now keeps them per connection. A
  nested call in another fiber of the same thread no longer waits for its own
  lock.
- **A nested `with_advisory_lock` for the same name on another connection now
  waits**, also in the same thread and for the same database. Without
  `timeout_seconds:`, it waits until the lock is stale, one hour by default.
  Use the connection that holds the lock, or pass `timeout_seconds:`.
- A forked child that left a `with_advisory_lock` block removed the lock of its
  parent.
- `as_of` rounded a time to the nearest millisecond, and then showed a version
  that is newer than the time. It now rounds down.
- A rollback of a `change` migration drops what `create_collection`,
  `create_timeseries`, `create_kv`, `create_columnar`, `create_spatial`,
  `create_document_strict`, `create_fts`, `create_vector_index`,
  `create_fulltext_index` and `create_array` made. Before, the rollback ran
  the create again and raised `already exists`. This includes the migration
  that `rails g nodedb:collection` writes.
- The schema dumper writes `engine_options:` with `vector_field` and `dim` for
  a vector-engine collection, so `schema.rb` loads. A collection with two or
  more `VECTOR` columns gets a comment line.
- A schema dump inside an open transaction works. Before, the first collection
  without `bitemporal: true` aborted the transaction.

### Documentation

- The README no longer recommends `engine_options: { retention: "7d" }` on a
  timeseries collection. NodeDB ignores it.
- The `graph_*` helpers work on the whole collection and ignore the scope.

## [0.1.0.alpha.32] — 2026-12-25

Tracks NodeDB upstream 0.7.2 at `6dc90172e`. Requires NodeDB upstream
`main` at `6dc90172e` or newer and `nodedb-ruby >= 0.1.0.alpha.22`.

### Changed

- A failed `add_index(unique: true)` no longer leaves an index behind, so do
  not call `remove_index` after it. The change comes from the server.
- `within_distance` finds points across the antimeridian. The change comes
  from the server.
- The error for a `CREATE COLLECTION` over a dropped name in a transaction now
  says how to get the rows back or create the name again.

### Fixed

- `drop_vector_index` and `drop_fulltext_index` on a missing index no longer
  abort the open transaction, so the rest of a migration runs.
- Over the native transport, `table_exists?` and `data_source_exists?` of a
  missing name no longer abort a transaction that Rails opened. A transaction
  opened with a raw `BEGIN` is still aborted.

### Documentation

- A migration that runs `add_index(unique: true)` on duplicate values records
  its version and creates no index. `docs/KNOWN_ISSUES.md` says how to avoid
  this.
- After `db:rollback`, `db:migrate` raises for a migration that creates a
  collection or a table in a transaction. `docs/KNOWN_ISSUES.md` gives the
  ways out.

## [0.1.0.alpha.31] — 2026-12-24

Tracks NodeDB upstream 0.7.2 at `c813428a0`. Requires NodeDB upstream
`main` at `c813428a0` or newer and `nodedb-ruby >= 0.1.0.alpha.22`.

### Security

- `graph_algo` wrote option text into the SQL as it was, so text from user
  input was able to change the statement or add another one. The options are
  now quoted or checked, see Breaking. Every version up to
  `0.1.0.alpha.30` is affected.
  Upgrade if your app passes user input to `graph_algo`. This version requires
  `nodedb-ruby >= 0.1.0.alpha.22`, which holds the fix.

### Breaking

- `graph_algo` now quotes `from:`, `source:` and `edge_label:` itself. Pass the
  plain id or label, such as `from: "alice"`. A value that the caller quoted is
  quoted twice and matches no node, so remove the quotes.
- `personalization:` in `graph_algo` takes a Hash. A JSON String raises
  `ArgumentError`.
- Every other scalar option of `graph_algo` must be a number or a bare word:
  letters, digits, `_`, `.`, `+` and `-`, without `--`. Any other value raises
  `ArgumentError`.

### Documentation

- The graph, bitemporal and full-text pages and the README match NodeDB
  `c813428a0`. `docs/graph.md` lists the 13 algorithms the server runs, and
  the fuzzy SQL example uses `fuzzy => true`. The `AS OF SYSTEM TIME` limits
  on `count(*)`, `ORDER BY` and computed columns are gone.

## [0.1.0.alpha.30] — 2026-12-24

Tracks NodeDB upstream 0.7.2 at `c813428a0`. Requires NodeDB upstream
`main` at `c813428a0` or newer.

### Fixed

- `schema.rb` now holds a materialized view as an `execute` line with its
  `CREATE MATERIALIZED VIEW` statement, after its source. Before, it held an
  empty plain collection with the name of the view, so queries returned no
  rows and creating the view raised "already exists". Dump the schema again to
  get the new lines. A view is empty after a load until
  `REFRESH MATERIALIZED VIEW <name>`. A `STREAMING` view, and a view whose
  source `schema.rb` does not create, get a comment line.
  `docs/KNOWN_ISSUES.md` has the limits.

### Documentation

- The error that `db:drop` raises for `default` now says that `schema.rb`
  holds no row policies. After `db:purge` and `db:schema:load`, every row is
  visible until you create the policies again.

## [0.1.0.alpha.29] — 2026-12-23

Tracks NodeDB upstream 0.7.2 at `8cd9ba422`. Requires NodeDB upstream
`main` at `8cd9ba422` or newer.

### Changed

- **Breaking**: a missing database raises `ActiveRecord::NoDatabaseError` on both
  transports. Before, it raised `StatementInvalid` over pgwire and
  `ConnectionNotEstablished` over native. Code that rescues
  `ConnectionNotEstablished` for a missing database over native needs
  `NoDatabaseError`. `table_exists?` and `data_source_exists?` raise it too.
  Before, they returned `false` over pgwire. The message is now the Rails
  "Database not found: <name>" text. Code that matches `does not exist` in
  the message needs the class.
- **Breaking**: `db:purge` now also deletes continuous aggregates with their
  buckets, retention policies with their tiers, procedures, alerts, topics
  with their consumer groups and messages, and synonym groups. Before, they
  stayed, creating one again raised "already exists", and an aggregate kept
  the buckets of deleted rows. `db:test:prepare` purges the test database, and
  `schema.rb` does not create these objects again, so create them in the test
  setup. Types, sequences and functions stay, because `schema.rb` can refer to
  them. Objects of another database stay. A user that is not an admin does not
  delete all of them. `docs/KNOWN_ISSUES.md` has the limits.

### Fixed

- `db:drop` no longer aborts when a database of the config is missing.
  `db:prepare` and `db:migrate` create it and load `db/schema.rb`, in
  production too. Before, both aborted.

### Documentation

- `docs/KNOWN_ISSUES.md` lists what `schema.rb` leaves out. Row policies are
  among it, so run them again after `db:schema:load`.

## [0.1.0.alpha.28] — 2026-12-23

Tracks NodeDB upstream 0.7.2 at `8cd9ba422`. Requires NodeDB upstream
`main` at `8cd9ba422` or newer.

### Changed

- **Breaking**: `db:drop`, `db:drop:all`, `db:reset` and `db:migrate:reset`
  now delete data. `db:drop` drops each database of the current environment
  with its collections, also while a session is open on it. Before, it
  dropped nothing, Rails reported a drop, and `db:reset` failed on the old
  collections. For `default`, which NodeDB does not drop, these tasks raise
  and delete nothing there. Run `db:purge`, then `db:schema:load`, to
  rebuild it.
- Requires `nodedb-ruby >= 0.1.0.alpha.21`. On older releases, every load of
  a `within_bbox` relation raises.

### Fixed

- `Spatial.within_bbox` loads. Before, every load raised, because NodeDB has
  no `&&` operator. The filter is now `ST_Intersects`. A point on the edge of
  the box matches. A line or polygon matches by its real shape, not by its
  bounding box, so the result can hold fewer rows than PostGIS `&&`.
  `.count` and `.distinct` on the relation still raise in NodeDB. Use
  `.pluck(:id).size` to count. `docs/spatial.md` lists the limits.
- The helpers of `Vector`, `FullTextSearch`, `Graph`, `Spatial`, `Bitemporal`
  and `KV` use `with_connection`. A call on a thread with no leased
  connection returns its connection to the pool. Before, a call held the
  connection until the request ended, and raised with
  `ActiveRecord.permanent_connection_checkout = :disallowed`.
- `fts_column` and `vector_column` on a subclass no longer change its parent
  or sibling classes. Before, `fts_search` without `column:` searched the
  column that the first sibling declared.
- `Graph` helpers and `graph_stats` work when `$stderr` is a `StringIO`, as in
  RSpec's `output.to_stderr`. Before, they raised `TypeError`.

## [0.1.0.alpha.27] — 2026-12-23

Tracks NodeDB upstream 0.7.2 at `8cd9ba422`. Requires NodeDB upstream
`main` at `8cd9ba422` or newer.

### Changed

- A vector attribute raises `ArgumentError` for a nil, non-numeric, NaN or
  infinite element, for text that is not a JSON array, and for a value that
  is not an Array or a String. Before, a nil or non-numeric element was
  stored as `0.0`, and bad text or a value of another class as NULL.
- Breaking: `with_advisory_lock` and the other acquire calls raise
  `AdvisoryLockInTransaction` inside an open transaction, unless the caller
  already holds that lock. Before, two holders ran the block at once. Take
  the lock first, then open the transaction. Running the migrator inside an
  open transaction raises too. A test of locked code needs
  `use_transactional_tests = false`.

### Fixed

- `indexes` reports btree indexes. Before, it returned `[]`, so
  `index_exists?` was false and `remove_index` by column raised.
- `remove_index` by name sends the bare name. Before, NodeDB rejected the
  quoted one. A name that NodeDB cannot take bare raises `ArgumentError`.
- `schema.rb` keeps btree and fulltext indexes, and comments the others.
  Before, a database built by `db:schema:load` had no unique constraint. The
  next `db:migrate` adds index lines to `schema.rb`.
- A uniqueness validator skips its query for an unchanged value that a
  unique index covers, as Rails does on PostgreSQL.
- A column DEFAULT now reaches the model. With `partial_inserts` false, the
  Rails default, an INSERT sent NULL for every column the caller did not
  set. A nullable column stored NULL in place of its default, and a NOT NULL
  column raised. `Model.new` now shows a literal default. On kv, columnar,
  spatial, timeseries and vector storage, a function default such as `now()`
  shows after a `reload`.
- A pgwire config without `port:` connects to 6432, not to PostgreSQL's
  5432. On pgwire, `PGPORT`, `PGSERVICE` and `service:` still apply.
  `rails dbconsole` defaults to 6432 too.
- `transport: native` honours `connect_timeout` and `read_timeout`, and a
  failed connect or reconnect raises
  `ActiveRecord::ConnectionNotEstablished`.
- `insert_all`, and every write without prepared statements, keeps the bytes
  of a binary column. Before, NodeDB stored their `\x...` text. Binary
  columns now work over `transport: native`.

## [0.1.0.alpha.26] — 2026-12-18

Tracks NodeDB upstream 0.7.1 at `8fd197474`. Requires NodeDB upstream
`main` at `8fd197474` or newer.

### Changed

- `db:purge` drops each listed row policy with a plain `DROP RLS POLICY`,
  without `IF EXISTS`. NodeDB on `8fd197474` lists only the policies of
  the session's database, so a policy of another database no longer
  reaches the purge.

### Fixed

- Over `transport: "native"`, a server error now maps to the same
  ActiveRecord error as over pgwire. A duplicate key raises
  `ActiveRecord::RecordNotUnique`, not `ActiveRecord::StatementInvalid`,
  so `create_or_find_by` works over native.

## [0.1.0.alpha.25] — 2026-12-16

Tracks NodeDB upstream 0.7.1 at `1db539229`. Requires NodeDB upstream
`main` at `7e636b3ff` or newer, `nodedb-ruby >= 0.1.0.alpha.17`,
`activerecord >= 8.1, < 8.2.a` and Ruby 4.0 or later.

### Fixed

- A purge empties the database that Rails names. Before, it emptied the
  connected one. With separate databases, `db:test:purge` in development
  emptied the development database and left the test database as it was.
- `db:purge` no longer stops at a collection that has a materialized view, a
  change stream, a schedule, a trigger or a row policy. Before, NodeDB
  refused the drop with `2BP01`, also in `db:test:prepare`. The purge now
  removes every one of these from the database, also one that blocks no
  collection.
- `db:purge` drops a collection with a mixed-case name. Before, it
  stayed in place without a message.

## [0.1.0.alpha.24] — 2026-12-16

Tracks NodeDB upstream 0.7.1 at `7e636b3ff`. Requires NodeDB upstream
`main` at `7e636b3ff` or newer, `nodedb-ruby >= 0.1.0.alpha.17`,
`activerecord >= 8.1, < 8.2.a` and Ruby 4.0 or later.

### Changed

- Requires `nodedb-ruby >= 0.1.0.alpha.17`. `create_collection` with
  `engine: :fts` fails. Breaking: NodeDB has no `fts` engine. Use
  `create_fts`.

## [0.1.0.alpha.23] — 2026-12-16

Tracks NodeDB upstream 0.7.1 at `7e636b3ff`. Requires NodeDB upstream
`main` at `7e636b3ff` or newer, `nodedb-ruby >= 0.1.0.alpha.16`,
`activerecord >= 8.1, < 8.2.a` and Ruby 4.0 or later.

### Changed

- Requires NodeDB upstream `main` at `7e636b3ff` or newer. Until NodeDB 1.0,
  this gem supports only the latest NodeDB build. `graph_traverse` no longer
  reads the flat array of ids that old builds sent.
- Requires `nodedb-ruby >= 0.1.0.alpha.16`. On older releases,
  `search_vector` with `filter:` returns a `nil` `distance` on a schemaless
  collection with no vector index.
- `docs/KNOWN_ISSUES.md` drops the `create_vector_index` entry (#272).
  NodeDB `7e636b3ff` rejects a vector index on a missing collection with
  `42P01`, so a misspelled `on:` fails the migration.
- The README and `docs/vector.md` drop three stale limits (#271). `SEARCH`
  returns document fields, which `search_vector` leaves out. `SEARCH` runs in
  a subquery. `create_table` without `engine:` makes a `bigserial` `id`.
- `docs/vector.md` no longer says that `SEARCH` rejects a quoted collection
  name.

### Fixed

- `search_vector`, `fts_search`, the `kv_*` helpers and the bitemporal
  readers quote the collection name (#282). Before, NodeDB folded the name to
  lower case, and they raised `ActiveRecord::StatementInvalid` on a collection
  with upper-case letters in its name. `create_collection` still sends the
  name without quotes, so `create_collection :Posts` makes `posts`. A model on
  it must use `self.table_name = "posts"`, as plain queries already require.

- The schema dump keeps a declared `id` that is NOT NULL but not the key
  (#277), such as `id INT NOT NULL` beside `code TEXT PRIMARY KEY`. The
  dumper drops an `id` row only when DESCRIBE types it exactly `TEXT`, NOT
  NULL, as the server types its own. It never drops one on a strict, KV or
  timeseries collection, which get no server-made `id`. A keyless columnar,
  spatial or schemaless collection that declares `id` with another type,
  such as `id INT`, now keeps it in the dump too.

- The schema dump keeps the `id` of a `create_table` table (#270). Rails
  writes that key as `bigserial primary key`, in lower case. DESCRIBE types
  it `BIGINT DEFAULT nextval('<table>_id_seq') primary key`. The dumper
  matched `PRIMARY KEY` in upper case only and left the key out. A reload
  from that dump makes a collection with no `id`. `create!` then fails. The
  dump now writes a serial column as `bigserial` or `serial` again. A
  reload then makes the sequence and numbers new rows.

## [0.1.0.alpha.22] — 2026-12-14

Tracks NodeDB upstream 0.7.0-dev at `cab3268e4`. Requires NodeDB
upstream `main` at `cab3268e4` or newer, `nodedb-ruby >= 0.1.0.alpha.15`,
`activerecord >= 8.1, < 8.2.a` and Ruby 4.0 or later.

### Changed

- Requires `nodedb-ruby >= 0.1.0.alpha.15`. On older releases:
  - `Model.create!` fails on a `t.timestamps` table, and a bigserial `id`
    reflects as text.
  - A native read returns a timestamp as `[<microseconds>]` and reads a
    `t.decimal` value as `0.0`.
  - alpha.13 also returns a native geometry as its SRID (`4326`).

## [0.1.0.alpha.21] — 2026-12-14

Tracks NodeDB upstream 0.7.0-dev at `cab3268e4`. Requires NodeDB
upstream `main` at `cab3268e4` or newer, `nodedb-ruby >= 0.1.0.alpha.13`,
`activerecord >= 8.1, < 8.2.a` and Ruby 4.0 or later.

### Changed

- Requires NodeDB upstream `main` at `cab3268e4` or newer. `versions` and
  `history` read with `SELECT *` again on every collection. On older
  builds, a native read of a `document_strict` collection drops
  `_ts_system`, `_ts_valid_from` and `_ts_valid_until`.
- The vector docs give the new error for a schemaless collection with no
  vector index: `vector index on '<collection>' (<column>) does not
  exist`. A collection created again under a dropped name raises it too.

### Fixed

- `create_table` without `engine:` runs. AR's stock DDL spelled `t.string`
  as `character varying` and `t.timestamps` as `timestamp(6)`, and NodeDB
  rejects both. The adapter now writes `varchar` (`varchar(n)` with
  `limit:`) and a timestamp type with no precision suffix. NodeDB keeps
  microseconds without it. The same spellings apply in `create_collection`,
  the engine helpers and `add_column`.

## [0.1.0.alpha.20] — 2026-12-14

Tracks NodeDB upstream 0.7.0-dev at `05905cb68`. Requires NodeDB
upstream `main` at `05905cb68` or newer, `nodedb-ruby >= 0.1.0.alpha.13`,
`activerecord >= 8.1, < 8.2.a` and Ruby 4.0 or later.

### Added

- `create_array` and `drop_array` migration helpers for ND arrays. A dim
  takes an integer Range or its type and bounds as a String.

### Changed

- The schema dumper writes an ND array as `create_array` instead of a
  comment line, so `db:schema:load` recreates it. DESCRIBE does not report
  the cell order, tile order, GEOREF or `WITH` options: the reload uses
  the server defaults for those.

### Fixed

- `db:purge`, `db:test:prepare` and a stale-schema `db:prepare` left ND
  arrays in place: the purge sent `DROP COLLECTION`, which does not remove
  an array. The purge now sends `DROP ARRAY` for a collection that SHOW
  COLLECTIONS marks as an array. `db:reset` does not purge in Rails 8.1.

## [0.1.0.alpha.19] — 2026-12-13

Tracks NodeDB upstream 0.7.0-dev at `05905cb68`. Requires NodeDB
upstream `main` at `05905cb68` or newer, `nodedb-ruby >= 0.1.0.alpha.13`,
`activerecord >= 8.1, < 8.2.a` and Ruby 4.0 or later.

### Fixed

- `insert_all` and `upsert_all` work on a KV collection. `primary_keys`
  reports the column DESCRIBE flags as the key when a collection has no
  `id`. Rails finds its `ON CONFLICT` target there. A KV model no longer
  needs `self.primary_key = :key` for `find`, `update!` or `destroy`.
- `create!` works on KV, columnar and spatial collections, keyed `id` or
  not. NodeDB rejects `RETURNING` on those engines inside a transaction.
  The adapter leaves `RETURNING` off when the `INSERT` already sets the key.
- AR writes a `VECTOR(n)` column on a vector-engine collection. The
  engine rejects a string. The adapter now writes the vector as an
  `ARRAY[...]` literal, or binds it as a `float8[]` parameter.
- `insert_all` and `upsert_all` work inside a transaction on KV, columnar
  and spatial collections. The adapter leaves off a `RETURNING` of the
  primary key there, so the call returns no rows.
- `versions` and `history` keep `_ts_system`, `_ts_valid_from` and
  `_ts_valid_until` over the native transport on a `document_strict`
  collection. On `05905cb68`, native `SELECT * ... AS OF SYSTEM TIME NULL`
  names only the declared columns there. The adapter now names every
  column. A schemaless collection keeps `SELECT *`.
- The schema dumper wrote an ND array as `create_collection ... engine: :array`.
  `db:schema:load` cannot run that line. The dumper now writes a comment line
  that names the array, and skips it. (#264)

### Changed

- Requires Ruby 4.0 or later. Breaking: Bundler refuses the gem on Ruby 3.x.
- Requires Active Record 8.1. Rails 8.0 reached end of life on 2026-11-07.
  Breaking: Bundler refuses the gem with Active Record 8.0.
- Drops the `ostruct` runtime dependency. The adapter does not use
  `OpenStruct`. Breaking: an app that uses `OpenStruct` must add
  `ostruct` to its own Gemfile.
- Requires NodeDB upstream `main` at `05905cb68` or newer. There, each
  row of a multi-row KV write keeps its own `ttl`. `insert_all` and
  `upsert_all` pass the row values through. Older builds give every row
  one `ttl`, so a row can expire early.
- The vector docs describe the index `metric` as applied. On
  `05905cb68`, `search_vector` ranks and reports `distance` by the
  index metric. With no index on a schemaless collection, it raises
  `not found`. `docs/KNOWN_ISSUES.md` lists two cases that raise no
  error.
- Inside a transaction on KV, columnar, spatial, timeseries and vector
  collections, a raw `connection.insert` that sets the key returns `nil`.
  It raised before on columnar, spatial and vector collections keyed `id`.
- Requires `nodedb-ruby >= 0.1.0.alpha.13`. On alpha.12,
  `search_vector` with `filter:` fails with a parse error. alpha.13 emits
  `SELECT * ... WHERE (<filter>) ORDER BY vector_distance(...) LIMIT k`.

## [0.1.0.alpha.18] — 2026-12-08

Tracks NodeDB upstream 0.7.0-dev at `0a23cba1a`. Requires NodeDB
upstream `main` at `0a23cba1a` or newer, `nodedb-ruby >= 0.1.0.alpha.12`
and `activerecord >= 8.0, < 8.2.a`. On older builds, prepared statements
return stale or missing columns, with no error.

### Changed

- Prepared statements are now on by default over pgwire. NodeDB
  `0a23cba1a` returns every schemaless field from `SELECT *` and
  `RETURNING *`. It also refreshes a prepared statement's columns after
  DDL on any connection. `prepared_statements: false` in the database
  config turns them off. Native connections keep the simple protocol.
  (#243)
- `docs/KNOWN_ISSUES.md` drops the entries NodeDB `0a23cba1a` fixes.
  `update_all` and `delete_all` work on a relation with `order`, `limit`
  or `offset`. `RETURNING *` with binds works on a schemaless collection.
  `joins(...).update_all` still raises. Use
  `where(id: relation.select(:id)).update_all(...)` instead. (#243)

### Removed

- The hook that cleared a connection's prepared statements after DDL.
  NodeDB now refreshes them itself, including after DDL from another
  connection. (#243)

### Fixed

- `advisory_lock_exists?` and `release_advisory_lock` no longer raise
  before the first lock creates `ar_advisory_locks`. They return
  `false` and `true`. (#244)

## [0.1.0.alpha.17] — 2026-12-08

Tracks NodeDB upstream 0.7.0-dev at `c8d9071f0`. Requires NodeDB
upstream `main` at `c8d9071f0` or newer, `nodedb-ruby >= 0.1.0.alpha.12`
and `activerecord >= 8.0, < 8.2.a`. The requirements are unchanged from
alpha.16.

### Added

- `bin/rails db:create` creates the database. It connects to the
  bootstrapped `default` database and runs `CREATE DATABASE`. A database
  that exists is reported and skipped, over pgwire and native. It needs
  a build where `CREATE DATABASE` works, checked on `c8d9071f0` as the
  superuser. On any other error the task aborts. Over native,
  `bin/rails db:prepare` does not create a missing database. Run
  `bin/rails db:create` first. (#241)

### Fixed

- `bin/rails db:drop` no longer calls the database a singleton. (#240)

## [0.1.0.alpha.16] — 2026-12-08

Tracks NodeDB upstream 0.7.0-dev at `c8d9071f0`. Requires NodeDB
upstream `main` at `c8d9071f0` or newer, `nodedb-ruby >= 0.1.0.alpha.12`
and `activerecord >= 8.0, < 8.2.a`. The requirements are unchanged from
alpha.15.

### Fixed

- A model on a schemaless collection writes the attributes it declares
  with `attribute`. `DESCRIBE` reports only `id` there. So `create!` left
  those fields out of the `INSERT`. An `update!` of one of them sent no
  `UPDATE`. Both still returned success. Other engines keep stock
  behaviour. (#238)

## [0.1.0.alpha.15] — 2026-12-07

Tracks NodeDB upstream 0.7.0-dev at `c8d9071f0`. Requires NodeDB
upstream `main` at `c8d9071f0` or newer, `nodedb-ruby >= 0.1.0.alpha.12`
and `activerecord >= 8.0, < 8.2.a`.

### Changed

- Requires `nodedb-ruby >= 0.1.0.alpha.12`. On alpha.11,
  `graph_traverse` with `:inbound` or `:outbound` fails with a parse
  error. The default `:both` now returns inbound neighbours too.
  (#231)
- `graph_traverse` raises `ArgumentError` on an unknown direction. It
  also accepts `:in` and `:out`.
- `search_vector` raises `ArgumentError` on a nil, non-numeric, NaN,
  infinite or empty embedding. It no longer searches on `0.0`.
- `connection_pool >= 2.5.4` is required through `nodedb-ruby`.

### Fixed

- `since` and `until_time` keep milliseconds. Boundaries are exact.
- `transport: native`: a streamed response that ends in an error
  raises instead of returning truncated rows. A request that fails
  mid-read closes its socket.

### Security

- `time_bucket` no longer allows SQL injection through the interval or
  `as:`. It raises `ArgumentError` unless the interval holds only
  digits, letters and spaces and `as:` is a bare identifier. `1.5h` now
  raises.
- `transport: native`: `inspect` on the connection no longer prints the
  password.

## [0.1.0.alpha.14] — 2026-12-07

Tracks NodeDB upstream 0.7.0-dev at `c8d9071f0`. Requires NodeDB
upstream `main` at `c8d9071f0` or newer, `nodedb-ruby >= 0.1.0.alpha.11`
and `activerecord >= 8.0, < 8.2.a`.

### Added

- `prepared_statements: true` in the database config turns prepared
  statements on over pgwire. They stay off by default. Over the
  extended protocol, NodeDB drops undeclared schemaless fields from
  `SELECT *`. It also keeps a prepared statement's old columns after
  DDL. For a connection that opts in, DDL sent through any entry point
  clears that connection's statement pool. alpha.13 ignored this
  option, so a config that already sets it to `true` now takes effect.
  The native transport has no `prepare`: setting the option there
  raises `NoMethodError`. (#223, #228)

### Changed

- NodeDB builds up to `7d4db168f` are not supported: they have no
  `current_database()`, and `rails db:migrate` fails on them. (#229)
- `activerecord` is capped below 8.2. Rails 8.2 and its prereleases are
  excluded. (#206)
- A Hash assigned to a JSON attribute reads back with String keys, as in
  stock AR. (#205)

### Fixed

- `VECTOR(n)` columns read as `Array<Float>` and `GEOMETRY` columns go
  through the geometry caster. `attribute :embedding, :vector` and
  `:geometry` no longer raise `Unknown type`. In-place edits to JSON
  attributes are saved. (#205)
- `kv_set(ttl:)` writes the TTL in the same `INSERT ... ON CONFLICT`.
  A non-numeric TTL, or one of 0 or less, raises. (#214)
- `graph_traverse` works over the native transport. (#214)

### Removed

- The single-table qualifier rewrite (`perform_query` override).
  Upstream evaluates qualified `IN`, `NOT IN`, `BETWEEN` and `LIKE`
  itself. (#214)
- The `current_database` override. Upstream answers
  `SELECT current_database()` itself. (#229)

### Tooling

- The gem packages only tracked top-level docs. A daemon-less spec
  fails if `spec.files` would ship a gitignored file. (#207)

## [0.1.0.alpha.13] — 2026-11-07

Tracks NodeDB upstream 0.7.0-dev at `4b7784861`. Requires
`nodedb-ruby >= 0.1.0.alpha.11` and `activerecord >= 8.0`.

### Changed

- The minimum `activerecord` is 8.0. The qualified-predicate rewrite
  overrides `perform_query`, which first exists in 8.0.
- Attributes cast from the fixed PostgreSQL OIDs, so over pgwire an
  integer reads as an integer and a boolean as a boolean, not as strings.
- `versions` and `history` hide delete tombstones. Pass
  `include_tombstones: true` to see them.
- `create_collection(bitemporal: true)` emits `WITH (bitemporal=true)`. A
  collection created by an earlier version is not bitemporal and must be
  recreated.

### Fixed

- Qualified `IN`, `NOT IN`, `BETWEEN` and `LIKE` return rows through AR.
  The adapter strips a single-table statement's own qualifier. It leaves
  literals, comments, aliased statements and correlated subqueries alone.
  `docs/KNOWN_ISSUES.md` lists the shapes that stay exposed.
- `kv_set` overwrites an existing key through `INSERT ... ON CONFLICT`.
- `VECTOR` attributes cast from the `{0.1,0.2}` rendering.
- Fuzzy full-text search passes the named `fuzzy` option.
- `current_database` answers from the connection parameters, because
  upstream has no such function.
- `GRAPH TRAVERSE` passes its collection, and libpq noise for
  `DELETE EDGE` is filtered. The stderr pipe drains concurrently. (#135,
  #192)
- `CREATE VECTOR INDEX` emits its column clause. (#167)
- `create_table_and_set_flags` uses the id-keyed internal metadata. (#156)
- Native `ROLLBACK TO SAVEPOINT` no longer clears transaction state, and
  the native transport refuses to connect when `sslmode` demands TLS.
  (#133, #134)
- The schema dumper keeps an explicit `id` primary key, round-trips
  through `db:schema:load`, and omits the synthetic schemaless `document`
  column. (#152, #153)

### Removed

- Workarounds for upstream defects fixed since the last release. (#148,
  #157)

### Tooling

- CI tests Ruby 4.0 and clones `nodedb-ruby` from its release tag. (#139)

## [0.1.0.alpha.12] — 2026-07-08

Tracks NodeDB upstream `main` at `8e84501a`. Requires
`nodedb-ruby >= 0.1.0.alpha.9`.

### Fixed

- `graph_delete_edge` passes the `IN <collection>` clause current
  upstream requires (was failing with a parse error; previously
  untested). (#128)
- `#columns` no longer returns the primary-key column twice —
  DESCRIBE row normalization now goes through
  `NodeDB::Schema.normalize`. (#129)

### Tooling

- Daemon-less GitHub Actions CI (Ruby 3.2 + 3.4; :integration
  skips). (#130)
- standardrb baseline, all offenses fixed, CI-gated. (#131)

## [0.1.0.alpha.11] — 2026-07-08

Tracks NodeDB upstream `main` at `8e84501a` (unchanged since alpha.10).

### Added

- Migration column methods: `t.vector :embedding, dim: 384` and
  `t.geometry :geom` in `create_collection` / `create_table` blocks
  via `Nodedb::TableDefinition` (raw-SQL string types; the
  `t.column :emb, "VECTOR(384)"` form keeps working). (#124)
- Generators: `rails g nodedb:collection NAME field:type
  field:vector{dim} --engine= --bitemporal` emits a
  `create_collection` migration; `rails g nodedb:vector_index
  COLLECTION COLUMN --dim= --metric=` emits a reversible
  vector-index migration. (#125)
- Adapter answers `valid_type?` true for `:vector` / `:geometry`
  (class + instance), unblocking Rails generator attribute
  validation. (#125)

### Documentation

- Batch inserts pinned by spec: `insert_all` / `insert_all!` /
  `upsert_all` work through the inherited PostgreSQL single-statement
  VALUES paths on current upstream (conflict skip + upsert update
  honoured); `returning:` data is always empty — NodeDB sends no
  RETURNING payload. (#126)

## [0.1.0.alpha.10] — 2026-07-07

Tracks NodeDB upstream `main` at `8e84501a` (post-v0.3.0). A large
upstream fix wave resolved eight tracked bugs (BUG-023/027/028/029/
031/032/034/036 — including the critical document restart-durability
loss) plus the qualified-WHERE and GROUP-BY-alias evaluator defects,
letting this release delete both remaining query-rewrite workarounds.
The adapter no longer intercepts query results at all.

### Removed

- BUG-025 single-table WHERE dequalification rewrite — upstream
  evaluates table-qualified refs correctly; AR's qualified SQL runs
  unmodified (#119).
- BUG-030 GROUP BY realias delegator and the `perform_query` override
  that carried both rewrites — upstream honours group-key aliases and
  SELECT-list column order; AR grouped calculations work unmodified
  (#121). Unaliased aggregates in hand-written GROUP BY SQL still
  return empty cells — alias them.

### Known upstream regressions (no adapter workaround)

- BUG-037: scalar aggregates without GROUP BY return per-shard partial
  rows — `Model.count` / `.sum` unreliable; assert via scans (#114).
- BUG-038: `AS OF SYSTEM TIME NULL` + `WHERE` returns zero rows —
  `Bitemporal.history` / `.as_of` with conditions come back empty
  (#115).
- BUG-039: TIMESTAMP `<` / `<=` / `BETWEEN` predicates match zero rows
  (#116).
- BUG-040: timeseries collections lose and duplicate points across
  daemon restarts (#117).
- BUG-041: DESCRIBE lists the PK column twice; mostly masked, visible
  when iterating `connection.columns` (#118).

See `docs/KNOWN_ISSUES.md` (refreshed for `8e84501a`) for the full
rollup.

## [0.1.0.alpha.9] — 2026-07-04

Tracks NodeDB upstream `main` at `f8a4df44` (post-v0.3.0). Two upstream
reworks landed this cycle: protocol-neutral response shaping (native
transport now at result-shape parity with pgwire) and transactional
DELETE/PUT via a shared point-write core (bitemporal collections
writable through ActiveRecord).

### Added

- `NodeDB::Bitemporal` concern — `as_of(time)`, `versions`,
  `history(pk)` over the `AS OF SYSTEM TIME` read surface (#104).
- Application-level advisory locks (upstream closed the
  `pg_advisory_lock` family as won't-fix): `ar_advisory_locks`
  collection mutex with atomic PK-INSERT acquisition, owner-checked
  release, and TTL stale-steal (`advisory_lock_ttl` config, default
  3600 s) — cross-process `db:migrate` safety restored (#99). Block
  API on top: `with_advisory_lock` / `with_advisory_lock!` with
  ensure-release, `timeout_seconds` polling, thread-local reentrancy,
  `advisory_lock_exists?`, and `NODEDB_ADVISORY_LOCK_PREFIX`
  namespacing (#100).

### Fixed

- `Vector#search_vector` consumes the projected
  `id`/`_surrogate`/`distance` SEARCH columns (upstream removed the
  single `result` JSON-blob cell); results now expose `"id"` (#92).
- GROUP BY calculations: upstream drops group-key column aliases
  (BUG-030), collapsing `group(...).sum/count` onto a `nil` key — the
  adapter re-aliases result columns from the SELECT list (#93).
- `max_identifier_length` no longer queried from the server (#88).
- `database_version` derived from `current_setting('server_version_num')`
  (#71); single-table WHERE dequalification for BUG-025 (#77).

### Removed

- BUG-018 native document-blob normaliser (`expand_document_blob`) —
  native results project real columns upstream (#94).
- BUG-008 `exec_delete` autocommit re-issue — transactional DELETE
  persists with no PK phantom upstream (#102).
- BUG-020 tenant-wide graph_stats fallback (#81); BUG-022 ops-helper
  fail-soft (#68).

### Documentation

- Bug log tracks the latest upstream only; resolved docs pruned
  (008, 018, 024, 026 this cycle). New: BUG-027/028/029/030/031/032/033/034
  with raw reproductions; per-engine guides refreshed, bitemporal +
  columnar guides added; Known issues moved to `docs/KNOWN_ISSUES.md`.

## [0.1.0.alpha.8] — 2026-06-07

NodeDB v0.3.0 (commit `25040fdf`) compatibility release. Surfaces the
new server-side features (persistent graph-stats, operational SHOW
commands, BITEMPORAL collections) and patches a security finding from
the background commit review.

Requires `nodedb-ruby >= 0.1.0.alpha.5`.

### Added
- **`Model.graph_stats(verbose:, as_of:)`** + **`connection.graph_stats(collection:, verbose:, as_of:)`** — surfaces NodeDB v0.3.0's persistent O(1) edge-store counters via `SHOW GRAPH STATS [<collection>] [VERBOSE] [AS OF SYSTEM TIME <ms>]`. Compact form yields one row with `collection`, `node_count`, `edge_count`, `distinct_label_count`, `labels` (JSON-encoded `{label, count}` array); verbose form yields one row per `(collection, label)` pair. The model-level helper currently fetches the tenant-wide form and filters in Ruby on `table_name` (see BUG-020 — scoped form returns zeros upstream). (#55)
- **Operational SHOW helpers on `NodedbAdapter`**: `show_roles`, `show_stats`, `show_metrics`, `show_memory`, `show_tenant(id_or_name)`, `show_tenants(name_filter)`, plus the superuser-only `set_tenant(value)` (accepts `nil` / `:default` / `"default"` / Integer / String). All return `Array<Hash>` or a single `Hash`. (#58)
- **`create_collection ..., bitemporal: true`** — passes NodeDB v0.3.0's `BITEMPORAL` modifier through to the column-list parens. Note: v0.3.0's bitemporal SELECT path still emits document rows in the raw `{data,id}` blob shape over both transports (BUG-018 territory) so the AR Relation experience is degraded — documented inline in the method comment. (#60)

### Security
- **`show_tenant` and `show_tenants` argument validation.** PR #58 interpolated user-supplied String tenant names directly into the SHOW command tail; NodeDB consumes the name as a bare identifier and applies no SQL-string quoting on the parser side, so naive interpolation was a HIGH-severity SQLi vector flagged by the background commit review. Inputs are now matched against `/\A[A-Za-z0-9_][A-Za-z0-9_\-]*\z/` (private `validate_tenant_identifier!`); non-matching strings raise `ArgumentError`. The `Integer` path is unchanged (already safe). (#59)

### Documentation
- **BUG-020 — `SHOW GRAPH STATS '<collection>'` scoping returns zero counters.** New `docs/bugs/020-show-graph-stats-scoping-zeros.md` capturing repro, expected behaviour, adapter workaround, and retirement criteria; cross-linked from `docs/bugs/README.md`. Tracking issue #57. (#56)
- **Bug log refreshed to v0.3.0.** `docs/bugs/README.md` header, transport-parity table, and the status / workarounds cells for BUG-008, BUG-014, BUG-019. (#54)

### Bug retest summary (v0.3.0, commit `25040fdf`)
| Bug | Status | Workaround |
| --- | ------ | ---------- |
| 002 / 003 | OPEN | hardcoded version (`160000`) + `SHOW server_version` |
| 007 | RESHAPED by 019 | `DESCRIBE` bypass |
| 008 | PARTIAL — psql persists `INT NOT NULL PK` DELETE in txn; AR `document_strict` + text-PK `record.destroy` still no-ops on both pgwire and native | `exec_delete` override **kept** |
| 011 / 012 | OPEN (hard error on `ST_GeomFromText`) | sample app uses `document_strict` + Ruby haversine |
| 014 | PARTIAL — advisory locks parsed, still return zero rows (not boolean) | no-op stub pair **kept** |
| 015 | OPEN — DROP+CREATE retention window still resurrects rows | sample-app `bin/setup` reconcile |
| 016 | OPEN — even without explicit PK, 2nd INSERT collides on empty `id` (`_rowid` fix does not resolve it) | built-in `id` PK on `SchemaMigration` / `InternalMetadata` **kept** |
| 018 | OPEN — native KV `KeyError "value"` + vector `TypeError nil` unchanged | no adapter workaround |
| 019 | OPEN — all four vquery shapes still rejected by the in-process evaluator | unconditional bypass **kept** |
| 020 (new) | OPEN — `SHOW GRAPH STATS '<col>'` returns zeros | tenant-wide + Ruby filter |

Adapter suite: 56 examples, 0 failures.

## [0.1.0.alpha.7] — 2026-05-24

### Fixed
- **BUG-019 — pg_catalog vquery bypass.** NodeDB upstream rewrote the
  pgwire pg_catalog handlers to go through an in-process `vquery`
  evaluator (commits `eed703c6` / `2330063a`, 2026-05-23). The
  evaluator's column set and expression vocabulary are narrower than
  what AR emits during connection setup and schema reflection — it
  rejects `::regclass` casts, joins across virtual tables,
  `ANY(current_schemas(false))` predicates, and references to
  `pg_type.typelem`. AR closed the broken connection mid-handshake
  and NodeDB counted the close as an auth failure, masking the root
  cause as `FATAL: Password authentication failed`. The native-only
  bypasses already in `NodedbAdapter` (BUG-018 territory) now apply
  on every transport:
  - `load_additional_types` — unconditional no-op (was native-only).
    Base types come from `initialize_type_map`'s static section.
  - `tables` / `data_sources` — `collections` (SHOW COLLECTIONS) on
    every transport.
  - `primary_keys` — `["id"]` when the collection has an `id`
    column, else `[]`.
  - `pk_and_sequence_for` — `nil` (NodeDB has no sequences).
  - `indexes`, `foreign_keys`, `check_constraints` — `[]`.
  - `add_pg_decoders` keeps the native-only skip — vquery's
    materialised `pg_type` columns are sufficient for the decoder
    fast-path.

### Documentation
- New `docs/bugs/019-vquery-pg-catalog-narrow-shapes.md` capturing the
  expression shapes the evaluator rejects, the auth-failure masking,
  the dev-only `max_failed_logins = 0` config workaround for
  upstream's tightened lockout enforcement (`f9e19d84`), and the
  retirement criteria.
- `docs/bugs/README.md` refreshed for the 2026-05-24 build (commit
  `2aaec0fd`). BUG-007 marked **RESHAPED** by BUG-019 — pg_attribute
  still goes through the adapter's `DESCRIBE` fallback so the change
  is transparent to callers.

## [0.1.0.alpha.6] — 2026-05-18

### Added
- `create_fts(name, fulltext: [...])` migration helper — builds a
  `document_strict` collection then a `CREATE FULLTEXT INDEX` per
  `fulltext:` column (named `<collection>_<column>_ft`).
- `create_fulltext_index(name, on:, column:)` /
  `drop_fulltext_index(name)` schema statements. Drop emits the generic
  `DROP INDEX` (NodeDB has no `DROP FULLTEXT INDEX`) and is idempotent.

### Changed
- **FTS engine removed upstream** (post-`v0.2.1` build, commit
  `a178aa5b`). `create_collection engine: :fts` now maps to
  `document_strict` (via `nodedb-ruby` ≥ 0.1.0.alpha.4) instead of
  emitting an invalid `WITH (engine='fts')`.
- `nodedb-ruby` dependency floor raised to `>= 0.1.0.alpha.4` (FTS
  index builders + `:fts`→`document_strict` mapping live there).

### Removed
- **BUG-010 / BUG-013 workarounds retired.** `text_match()` now filters
  rows server-side and fuzzy mode returns a flat projection on the
  2026-05-18 upstream build. `NodeDB::FullTextSearch#fts_search` no
  longer projects/filters `bm25_score`, no longer JSON-unwraps fuzzy
  rows, and no longer orders by bm25 (it was `0.0`/`nil` on small
  corpora). It issues `SELECT id … WHERE text_match()` and returns
  `[{ "id" => }]` (the `"score"` key is gone — bm25 was never a
  meaningful relevance signal here).

### Tests
- New `spec/full_text_search_spec.rb`: `create_fts` builds the
  collection + index; `text_match` returns only matching rows
  (BUG-010 regression guard); empty result on no match;
  `drop_fulltext_index` idempotent. Suite 34 → 38.

## [0.1.0.alpha.5] — 2026-05-18

### Fixed
- **Native graph traverse regression.** A post-`v0.2.1` upstream build
  returns `GRAPH TRAVERSE` as a single `result` cell holding a
  `{"nodes":[...],"edges":[...]}` object. The PR #49 document-blob
  normaliser's "single Hash → columns" branch promoted that object into
  `nodes`/`edges` columns, so `NodeDB::Graph#graph_traverse`'s
  `fetch("result")` missed and traversal returned `[]` over
  `transport: native`. Graph-shaped `result` payloads (`nodes`/`edges`
  keys) now pass through the normaliser untouched. pgwire unaffected.

### Changed
- BUG-018 doc + transport-parity matrix refreshed against the
  2026-05-18 upstream build (commit `a178aa5b`): native FTS
  search/fuzzy now **PASS** (upstream now projects `bm25_score`),
  native spatial still PASS, graph fixed adapter-side. Native
  feature_smoke 14/19 → **17/19**; pgwire 21/21. KV read + vector
  search remain the open native gap. BUG-002 / BUG-014 / BUG-015
  rechecked, unchanged.

### Tests
- `native_pg_compat_spec`: cover both `["result"]` shapes — JSON
  array-of-objects expands to columns; a `{nodes,edges}` graph payload
  passes through untouched (regression guard). Suite 32 → 34.

## [0.1.0.alpha.4] — 2026-05-16

### Added
- **Opt-in native transport.** Set `transport: native` in the database
  config to talk to NodeDB over its binary MessagePack protocol
  (port 6433, via `nodedb-ruby`'s `NodeDB::Native::Connection`) instead
  of pgwire/libpq. A `NativePGCompat` shim exposes the slice of the
  PG::Connection / PG::Result API that Rails 8.1's PostgreSQLAdapter
  uses, so models, schema, CRUD, transactions and the BUG-008
  `record.destroy` workaround all work over native. Default transport is
  unchanged (`:pg`, port 6432) — existing apps and the pgwire suite are
  untouched.

### Notes
- On native, pg catalog reflection (`pg_class`/`pg_type`/`pg_index`) is
  unavailable; schema reflection falls back to NodeDB `DESCRIBE` /
  `SHOW COLLECTIONS` and model attribute casting is schema-driven (as it
  already was). Per-result PG OIDs aren't available over native, so ad-hoc
  SQL values come back as strings — model attributes still cast via the
  collection schema.
- Requires `nodedb-ruby >= 0.1.0.alpha.3` (native client).

## [0.1.0.alpha.3] — 2026-05-15

### Removed
- **BUG-004 workaround retired.** `drop_collection(if_exists: true)` now
  emits `DROP COLLECTION IF EXISTS` directly via
  `NodeDB::SQL::Collection.drop_if_exists` instead of rescuing a "does not
  exist" `StatementInvalid`. Both code paths verified against NodeDB
  v0.2.1.

### Changed
- **BUG-008 status walked back from RESOLVED to PARTIAL.** Re-retest
  discovered NodeDB v0.2.1's DELETE-in-txn fix is conditional on column
  schema: works for implicit `NOT NULL`, still silently drops the row
  when the PK column is declared with explicit `NOT NULL` — which is
  exactly what ActiveRecord emits. `exec_delete` override **stays** and
  is now documented as load-bearing on v0.2.1+. Bug doc + tracking issue
  updated.
- `graph_traverse` unwraps NodeDB v0.2.x's new
  `{"nodes":[{"id":...,"depth":N}], "edges":[...]}` response shape back
  into the documented `Array<String>` of node IDs, with the starting
  node filtered out. v0.1.x array-of-IDs payloads still pass through.

### Fixed
- Graph specs (`spec/graph_spec.rb`) updated to assert against the v0.2.x
  payload shape via the new `graph_traverse` unwrap path.

### Added
- Specs covering `drop_collection(if_exists: true)` for both missing and
  existing collection paths.
- Spec covering `record.destroy` under the BUG-008 conditional fix —
  asserts the `exec_delete` override still produces the expected
  "DELETE persists" semantics on collections AR's DDL emits.

## [0.1.0.alpha.2] — 2026-05-15

### Added
- Per-engine migration helpers: `create_timeseries`, `create_kv`,
  `create_columnar`, `create_spatial`, `create_document_strict`; plus
  `drop_vector_index`. ([#19])
- `connection.with_settings { ... }` — block-scoped NodeDB session
  variables. ([#20])
- Quoting hooks: `Array<Numeric>` → VECTOR literal, `Hash` → JSON
  literal. ([#21])
- `engine_options:` kwarg threaded through `create_collection` into the
  `WITH (...)` clause. ([#22])
- NodeDB-aware `SchemaMigration` + `InternalMetadata` so
  `rails db:migrate` / `db:rollback` / `db:migrate:status` / `db:seed`
  and the dev-mode `migration_error: :page_load` check all work against
  `schema_migrations` / `ar_internal_metadata` collections. ([#24])
- Type casters registered at connection bootstrap:
  `attribute :col, :vector` / `:json` / `:geometry`. ([#18])
- `Nodedb::SchemaDumper` — engine-aware `db/schema.rb` output. ([#26])
- `Nodedb::DatabaseTasks` registry so Rails 8 `db:*` rake tasks run
  cleanly. ([#37])

### Fixed
- `Graph.silence_libpq_noise` filter for harmless libpq stderr noise on
  `INSERT EDGE` / `GRAPH ...` command tags. ([#5])
- `record.destroy` now persists under NodeDB BUG-008
  (DELETE-in-transaction silently dropped); `exec_delete` re-issues the
  DELETE outside the AR-opened transaction. ([#10])
- KV column refs no longer rejected — bypass AR's automatic
  table-qualified column quoting that NodeDB rejects. ([#11])
- FTS row filtering: drop rows where `bm25_score` is nil/zero
  (BUG-010 workaround). ([#15])
- FTS fuzzy mode: keep zero scores and unwrap the single `result` column
  that NodeDB returns as wrapped JSON (BUG-013 workaround). ([#17])
- `rails db:migrate` / `db:rollback` end-to-end against NodeDB. ([#30])

### Changed
- README and bug log refreshed for NodeDB v0.2.1 retest:
  - **Resolved upstream:** BUG-004 (`DROP COLLECTION IF EXISTS`),
    BUG-008 (DELETE-in-txn), BUG-009 (`INSERT 0 N` command tag form),
    BUG-017 (`SHOW server_version` stuck at 0.1.0).
  - **CHANGED:** BUG-011 — spatial `ST_GeomFromText` now hard-errors
    instead of silently storing literal text. Spatial engine still
    unusable for real coordinates.
  - **PARTIAL:** BUG-014 — `pg_try_advisory_lock` /
    `pg_advisory_unlock` parsed but return empty rows; adapter no-op
    stub still required.
  - Adapter workarounds for BUG-004 / 008 / 009 / 017 remain in tree for
    compatibility with older NodeDB binaries; retire when adapter drops
    pre-0.2.1 support (likely at beta). ([#40], [#41])
- New bug docs: BUG-014, BUG-015 (DROP+CREATE retention window),
  BUG-016 (`document_strict` non-`id` PK collision). ([#35])
- `CLAUDE.md` slimmed to defer to the workspace root for shared
  branch/PR/commit conventions. ([#29])

### Docs
- Installation snippets switched to Bundler `github:` shorthand. ([#28])
- Sample app references point at
  [`mkhairi/nodedb-on-rails`](https://github.com/mkhairi/nodedb-on-rails). ([#36])
- Type casters, per-engine helpers, `with_settings`, and
  `engine_options:` covered in the README usage section. ([#23])
- BUG-017 reproduction, expected behaviour, and adapter impact
  documented in `docs/bugs/017-*.md`. ([#39])

### Internal
- Relative path references corrected after the move into `./gems/`. ([#7])

## [0.1.0.alpha.1] — 2026-05-09

Initial alpha. Rails ActiveRecord adapter for NodeDB, extending
`PostgreSQLAdapter`.

### Added
- Connection adapter registered under `adapter: nodedb`.
- Simple-query mode (NodeDB lacks extended-query `RowDescription`).
- `database_version` stub returning `160000` so AR's PostgreSQL guards
  pass.
- `nodedb_version` introspection via `SHOW server_version`.
- Initial migration DSL: `create_collection`, `create_vector_index`,
  `drop_collection(if_exists:)`.
- Model concerns: `NodeDB::Vector`, `Graph`, `Timeseries`, `Spatial`,
  `KV`, `FullTextSearch`.
- Advisory-lock stubs (`get_advisory_lock` / `release_advisory_lock`
  return `true`) — BUG-014 workaround.
- Upstream bug log seeded.

[0.1.0.alpha.7]: https://github.com/mkhairi/activerecord-nodedb-adapter/compare/v0.1.0.alpha.6...v0.1.0.alpha.7
[0.1.0.alpha.6]: https://github.com/mkhairi/activerecord-nodedb-adapter/compare/v0.1.0.alpha.5...v0.1.0.alpha.6
[0.1.0.alpha.5]: https://github.com/mkhairi/activerecord-nodedb-adapter/compare/v0.1.0.alpha.4...v0.1.0.alpha.5
[0.1.0.alpha.4]: https://github.com/mkhairi/activerecord-nodedb-adapter/compare/v0.1.0.alpha.3...v0.1.0.alpha.4
[0.1.0.alpha.3]: https://github.com/mkhairi/activerecord-nodedb-adapter/compare/v0.1.0.alpha.2...v0.1.0.alpha.3
[0.1.0.alpha.2]: https://github.com/mkhairi/activerecord-nodedb-adapter/compare/v0.1.0.alpha.1...v0.1.0.alpha.2
[0.1.0.alpha.1]: https://github.com/mkhairi/activerecord-nodedb-adapter/releases/tag/v0.1.0.alpha.1

[#5]: https://github.com/mkhairi/activerecord-nodedb-adapter/pull/5
[#7]: https://github.com/mkhairi/activerecord-nodedb-adapter/pull/7
[#10]: https://github.com/mkhairi/activerecord-nodedb-adapter/pull/10
[#11]: https://github.com/mkhairi/activerecord-nodedb-adapter/pull/11
[#15]: https://github.com/mkhairi/activerecord-nodedb-adapter/pull/15
[#17]: https://github.com/mkhairi/activerecord-nodedb-adapter/pull/17
[#18]: https://github.com/mkhairi/activerecord-nodedb-adapter/pull/18
[#19]: https://github.com/mkhairi/activerecord-nodedb-adapter/pull/19
[#20]: https://github.com/mkhairi/activerecord-nodedb-adapter/pull/20
[#21]: https://github.com/mkhairi/activerecord-nodedb-adapter/pull/21
[#22]: https://github.com/mkhairi/activerecord-nodedb-adapter/pull/22
[#23]: https://github.com/mkhairi/activerecord-nodedb-adapter/pull/23
[#24]: https://github.com/mkhairi/activerecord-nodedb-adapter/pull/24
[#26]: https://github.com/mkhairi/activerecord-nodedb-adapter/pull/26
[#28]: https://github.com/mkhairi/activerecord-nodedb-adapter/pull/28
[#29]: https://github.com/mkhairi/activerecord-nodedb-adapter/pull/29
[#30]: https://github.com/mkhairi/activerecord-nodedb-adapter/pull/30
[#35]: https://github.com/mkhairi/activerecord-nodedb-adapter/pull/35
[#36]: https://github.com/mkhairi/activerecord-nodedb-adapter/pull/36
[#37]: https://github.com/mkhairi/activerecord-nodedb-adapter/pull/37
[#39]: https://github.com/mkhairi/activerecord-nodedb-adapter/pull/39
[#40]: https://github.com/mkhairi/activerecord-nodedb-adapter/pull/40
[#41]: https://github.com/mkhairi/activerecord-nodedb-adapter/pull/41
