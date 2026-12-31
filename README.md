# activerecord-nodedb-adapter

> ## ⚠️ ALPHA — DO NOT USE IN PRODUCTION
>
> Version: **`0.1.0.alpha.37`**. Requires NodeDB **0.7.2**, upstream
> `main` at `6dc90172e` or newer, and
> `nodedb-ruby >= 0.1.0.alpha.23`.
>
> This adapter is **experimental and unaudited**. It has **never been used or
> tested in any production environment**. The migration DSL, model concerns,
> and underlying SQL emission may change without notice between alpha
> releases. NodeDB itself is also early-stage, with several parser quirks the
> adapter currently works around (see *Known issues* below).
>
> Run it on disposable data only. Do not point it at customer data, billing
> systems, anything regulated, or any system you cannot trivially rebuild from
> scratch.

ActiveRecord adapter for [NodeDB](https://nodedb.dev) — a distributed
multi-model database that exposes vector, graph, document, columnar,
timeseries, spatial, KV, and FTS engines through a single PostgreSQL-wire
binary on port 6432.

The adapter extends `ActiveRecord::ConnectionAdapters::PostgreSQLAdapter` and
adds idiomatic Rails APIs (model concerns, migration DSL) for each NodeDB
engine. Sits on top of [`nodedb-ruby`](../nodedb-ruby) for connection
handling and SQL building.

## Companion packages

| Repo | Role |
| ---- | ---- |
| [`mkhairi/nodedb-ruby`](https://github.com/mkhairi/nodedb-ruby) | core — pgwire connection, type map, SQL builders |
| [`mkhairi/activerecord-nodedb-adapter`](https://github.com/mkhairi/activerecord-nodedb-adapter) | **this gem** — Rails ActiveRecord adapter |
| [`mkhairi/sequel-nodedb-adapter`](https://github.com/mkhairi/sequel-nodedb-adapter) | Sequel adapter (experimental — Dataset CRUD + model plugins) |
| [`mkhairi/nodedb-on-rails`](https://github.com/mkhairi/nodedb-on-rails) | Rails 8 sample app exercising every NodeDB engine |

## Status

| Area              | State |
| ----------------- | ----- |
| AR base adapter   | Working — extends PostgreSQLAdapter, prepared statements on over pgwire |
| Migration DSL     | Working — `create_collection` (with `bitemporal:` flag), `create_vector_index`, `drop_collection` |
| Model concerns    | Vector, SparseVector, Graph (with `graph_path`, `graph_stats`), Timeseries, Spatial, KV, FTS, HybridSearch |
| Ops surface       | `show_stats` / `show_metrics` / `show_memory` / `show_roles` / `show_tenant` / `show_tenants` / `set_tenant` |
| Test suite        | 1274 examples against live NodeDB on `38d9d9f91` |
| Rails versions    | 8.1, checked on 8.1.4.1 |
| Ruby versions     | 4.0+ (developed on 4.0.1) |
| NodeDB versions   | **0.7.2**, `main` at `6dc90172e` or newer (suite last run 2026-12-29 on `38d9d9f91`) |
| Sample app        | [mkhairi/nodedb-on-rails](https://github.com/mkhairi/nodedb-on-rails) (Rails 8.1, full CRUD demo across every NodeDB engine + ops dashboard + personalized PageRank + bitemporal AuditLog) |

## Installation

Both this gem and `nodedb-ruby` are alpha and not yet on rubygems. Pull
from GitHub via Bundler's `github:` shorthand:

```ruby
gem "pg", "~> 1.5"
gem "nodedb-ruby",                 github: "mkhairi/nodedb-ruby",                 branch: "main"
gem "activerecord-nodedb-adapter", github: "mkhairi/activerecord-nodedb-adapter", branch: "main"
```

For SSH-only setups: `bundle config github.https false` (one-time).

Working sample: <https://github.com/mkhairi/nodedb-on-rails> — Rails 8.1
app exercising every NodeDB engine.

For monorepo development against local checkouts:

```ruby
gem "nodedb-ruby",                 path: "../nodedb-ruby"
gem "activerecord-nodedb-adapter", path: "../activerecord-nodedb-adapter"
```

Once the gems ship to rubygems, the standard form will work:

```ruby
gem "activerecord-nodedb-adapter"
gem "pg", "~> 1.5"
```

## Configuration

```yaml
# config/database.yml
default: &default
  adapter:  nodedb
  host:     localhost
  port:     6432
  database: myapp
  username: nodedb
  password: <%= ENV["NODEDB_PASSWORD"] %>
```

The daemon bootstraps a database named `default`. Use it, or create your
own with `bin/rails db:create`. It connects to `default` and runs
`CREATE DATABASE`. A database that exists is reported and skipped.
It was checked as the superuser. On any other error the task aborts.

`bin/rails db:drop` and `bin/rails db:reset` delete the database and its
data. In development they also delete the test database. An open session
does not block the drop. A missing database does not stop `db:drop`.
`bin/rails db:prepare` and `bin/rails db:migrate` create a missing database
in every environment and load `db/schema.rb` into it. `schema.rb` holds no
row policies, so create them before you let users in.

NodeDB does not drop `default`, so both tasks raise there. Rails stops at
the raise. A database that comes earlier in the config is already dropped,
and `db:reset` does not create it again.

`bin/rails db:purge` keeps the database and deletes what it holds, with the
data: collections, arrays, views, change streams, schedules, triggers, row
policies, continuous aggregates, retention policies with their tiers,
procedures, alerts, topics with their messages and synonym groups. It keeps
the `schema_migrations` and `ar_internal_metadata` collections. It also keeps
types, sequences and functions, because `schema.rb` can refer to them, so
creating one again raises "already exists". `bin/rails db:test:prepare`
purges the test database. When development and test use the same database,
this purge deletes the development data too. Rails runs it at the start of a
test run when the schema changed. The purge runs in full only for an admin.
`docs/KNOWN_ISSUES.md` has the limits.

To rebuild `default`, run `bin/rails db:purge`, then
`bin/rails db:schema:load`, then `bin/rails db:seed`. When development and
test both use `default`, set `SKIP_TEST_DATABASE=1` on the first two.
Without it, `db:schema:load` loads the schema twice and exits 1, although
the first load rebuilt the database. After `db:schema:load`, run your
`CREATE RLS POLICY`, trigger, change stream, schedule, continuous aggregate,
retention policy, procedure, alert, topic and synonym group statements again,
because `schema.rb` does not hold them. It holds materialized views, except a
`STREAMING` view and a view whose source it does not create. A loaded view is
empty until you run `REFRESH MATERIALIZED VIEW <name>`.
`docs/KNOWN_ISSUES.md` has the limits.

The standard `migration_error: :page_load` Rails default works — the
adapter ships NodeDB-aware `SchemaMigration` and `InternalMetadata`
classes (see *Schema migrations* below) so AR can track applied
migrations as a regular `schema_migrations` collection.

### `transport: native`

Setting `transport: native` in `database.yml` routes the connection
through a hand-rolled native client instead of libpq/pgwire — see
`docs/KNOWN_ISSUES.md` for parity status. That native socket is
plaintext TCP with no TLS support. If `database.yml` sets
`sslmode: require|verify-ca|verify-full`, or any of `sslcert`,
`sslkey`, `sslrootcert`, the adapter raises at connect rather than
silently downgrading to an unencrypted connection. Use the default
pgwire transport (libpq) when TLS is required.

Set `connect_timeout` and `read_timeout` (seconds) to bound a native
connection. With neither, a server that stops answering blocks the
caller. pgwire takes `connect_timeout` and libpq's `keepalives*`.

Without `port:`, pgwire uses 6432 and native uses 6433. On pgwire,
`PGPORT`, `PGSERVICE` and a libpq `service:` still apply. Native reads
none of them.

## Engines

### Vector search

```ruby
class Article < ApplicationRecord
  include NodeDB::Vector
  vector_column :embedding, dim: 384
end

Article.search_vector(:embedding, query_embedding, limit: 10)
# => [{ "id" => "a1", "surrogate" => 12, "distance" => 0.043 }, ...]

Article.where(tenant_id: 1).search_vector(:embedding, query_embedding)  # applies the scope

Article.nearest_vector(query_embedding, limit: 10)  # records with search_distance
```

The rows of `search_vector` hold the `id`, NodeDB's internal surrogate ID (`nil`
on `38d9d9f91` and newer) and the distance under the index `metric`. They leave out the document's other
fields. `nearest_vector` returns a relation of whole records. See
[`docs/vector.md`](docs/vector.md).

### Sparse vector search

```ruby
class Doc < ApplicationRecord
  include NodeDB::SparseVector
  sparse_vector_column :terms       # t.sparse_vector :terms, on a document_strict collection
end

Doc.create!(id: "a", topic: "db", terms: { 3 => 1.0, 7 => 0.5 })
hits = Doc.where(topic: "db").nearest_sparse(:terms, { 3 => 1.0 }, limit: 10)
hits.first.search_score  # => Float
```

The result is a relation of records, best match first. See
[`docs/sparse_vector.md`](docs/sparse_vector.md).

### Hybrid search

```ruby
class Doc < ApplicationRecord
  include NodeDB::Vector
  include NodeDB::FullTextSearch
  include NodeDB::HybridSearch
  vector_column :embedding, dim: 384
  fts_column :body
end

Doc.where(topic: "db").hybrid_search("raft quorum", embedding: query_embedding, limit: 10)
```

NodeDB fuses the vector rank and the text rank (`rrf_score`). The result is a
relation of records with `search_score`. See
[`docs/hybrid_search.md`](docs/hybrid_search.md).

### Graph

```ruby
class SocialNode < ApplicationRecord
  include NodeDB::Graph
end

SocialNode.graph_insert_edge(from: "alice", to: "bob", type: "follows",
                             properties: { since: 2020 })
SocialNode.graph_traverse(from: "alice", depth: 3)
# => ["bob", "carol", ...]
SocialNode.graph_traverse(from: "alice", depth: 3, type: ["follows", "likes"])
SocialNode.graph_path(from: "alice", to: "bob") # => ["alice", "bob"], or []
SocialNode.graph_delete_edge(from: "alice", to: "bob", type: "follows")

# PageRank — pass personalization: to bias the seed vector
SocialNode.graph_algo(:pagerank, damping: 0.85, iterations: 20)
SocialNode.graph_algo(:pagerank, personalization: { "alice" => 1.0 })

# Persistent O(1) edge-store counters, scoped to this model's collection
SocialNode.graph_stats
# => [{ "collection" => "social_nodes", "node_count" => 4,
#       "edge_count" => 2, "distinct_label_count" => 1,
#       "labels" => "[{\"count\":2,\"label\":\"follows\"}]" }]
SocialNode.graph_stats(verbose: true)   # one row per (collection, label)
SocialNode.graph_stats(as_of: 1.hour.ago.to_i * 1000)

# Tenant-wide form via the connection helper
ActiveRecord::Base.connection.graph_stats
```

### Timeseries

```ruby
class Metric < ApplicationRecord
  include NodeDB::Timeseries
end

Metric.since(1.hour.ago).where(host: "web-01")
Metric.select(Metric.time_bucket("5 minutes")).group("bucket")
Metric.group_by_bucket("5 minutes").average(:cpu)  # => { Time => Float }
```

### Spatial

```ruby
class Location < ApplicationRecord
  include NodeDB::Spatial
end

Location.within_distance(lat: 40.75, lon: -73.98, meters: 500)
Location.order_by_distance(lat: 40.75, lon: -73.98).limit(5)
Location.order_by_distance(lat: 40.75, lon: -73.98).count
Location.within_bbox(min_lon: -74.0, min_lat: 40.7, max_lon: -73.9, max_lat: 40.8)
```

### Key-Value

```ruby
class KvSession < ApplicationRecord
  include NodeDB::KV
  self.primary_key = :key
end

KvSession.kv_set("sess_abc", "token-xyz", ttl: 3600)
KvSession.kv_get("sess_abc")  # => "token-xyz"
```

`kv_get`, `kv_exists?` and `kv_delete` apply the scope. `kv_set` raises on a
scope with conditions.

### Full-text search

```ruby
class Post < ApplicationRecord
  include NodeDB::FullTextSearch
  fts_column :body, language: "english"
end

Post.fts_search("machine learning", limit: 20)
Post.fts_search("nural networks", fuzzy: true)
Post.where(tenant_id: 1).fts_search("machine learning")  # applies the scope
```

The result is a relation of records with `search_score`, best match first. See
[`docs/full_text_search.md`](docs/full_text_search.md).

### Bitemporal collections

NodeDB retains every committed version of each row in a `BITEMPORAL`
collection. Current-state reads and writes are plain ActiveRecord
(`create!` / `update!` / `destroy` all persist and version); the
`NodeDB::Bitemporal` concern exposes the system-time read surface:

```ruby
# migration
create_collection :audit_logs, engine: :document_strict, bitemporal: true do |t|
  t.text :id, primary_key: true
  t.text :actor
  t.text :recorded_at
end

class AuditLog < ApplicationRecord
  include NodeDB::Bitemporal
end
```

```ruby
AuditLog.where(actor: "alice")   # current state, plain AR
AuditLog.versions                # every committed version, oldest first,
                                 # each row carrying `_ts_system` (commit ms)
AuditLog.history("log-42")       # one record's version trail
AuditLog.as_of(1.hour.ago)       # read-only relation at that instant (Time or ms)
```

`versions` and `history` return `Array<Hash>`, because many versions share one
primary key. `as_of` returns a read-only relation. The three methods apply the
scope. In `versions` and `history`, the scope filters each version on its own
values. See [`docs/bitemporal.md`](docs/bitemporal.md).

### CRDT collections

`engine_options: {crdt: true}` makes a document collection a CRDT collection.
A second `create!` with the same id replaces the row without an error, and
`upsert` raises. See [`docs/crdt.md`](docs/crdt.md).

## Idiomatic querying

Hash-conditions, conditional counts, and qualified projections work
as-is on current upstream (the adapter's old qualified-SQL rewrite was
retired after the upstream fix):

```ruby
Article.where(title: "hello")             # works
Article.where(score: 5..10).count         # works
Article.find_by(title: "hello")           # works
Article.where("score >= ?", 5)            # raw fragments: keep columns unqualified
```

## Operational helpers

Server counters, memory budgets, roles, and tenant info over plain
connection methods:

```ruby
conn = ActiveRecord::Base.connection
conn.show_stats     # => [{ "name" => "queries_total", "value" => "42" }, ...]
conn.show_metrics   # extended Prometheus-style counters
conn.show_memory    # per-engine memory budget snapshot
conn.show_roles     # defined roles
conn.show_tenant(0) # current tenant snapshot
conn.nodedb_version # => "0.7.2" (parsed from SHOW server_version)
```

## Migrations

### Generic helper

```ruby
create_collection :articles                        # document (schemaless)
create_collection :metrics,  engine: :timeseries
create_collection :sessions, engine: :kv
create_collection :places,   engine: :spatial

create_vector_index :idx_emb, on: :articles,
  column: :embedding, metric: :cosine, dim: 384
drop_vector_index   :idx_emb
```

### Per-engine shorthands

```ruby
create_timeseries      :metrics
create_kv              :sessions
create_columnar        :events
create_spatial         :locations
create_document_strict :articles do |t|
  # block-form columns work for any engine
end
```

### ND arrays

An array holds cells addressed by coordinates, and each cell has typed
attributes. `DROP COLLECTION` does not remove an array: use `drop_array`.

```ruby
create_array :elevation,
  dims: { lon: 0..99, lat: 0..99 },       # Range -> INT64 [0..99]
  attrs: { height: :float64, label: "STRING NOT NULL" },
  tile_extents: [10, 10],
  cell_order: :hilbert                    # optional, server default
drop_array :elevation, if_exists: true
```

A dim also takes its type and bounds as a String, such as
`"FLOAT64 [0.0..1.0]"`. The schema dumper writes an array as
`create_array`. DESCRIBE does not report the cell order, tile order,
GEOREF or `WITH` options, so a schema load uses the server defaults for
those.

NodeDB refuses `CREATE ARRAY` in a transaction. Call
`disable_ddl_transaction!` in a migration that uses `create_array`.

### Rollback with `change`

Every `create_*` helper works in `change`. A rollback drops what the helper
made: the collection, the index or the array.

```ruby
class CreateArticles < ActiveRecord::Migration[8.1]
  def change
    create_document_strict :articles do |t|
      t.text   :id, primary_key: true
      t.vector :embedding, dim: 384
    end
    create_vector_index :idx_emb, on: :articles, column: :embedding, dim: 384
  end
end
```

`drop_collection`, `drop_vector_index`, `drop_fulltext_index`, `drop_array`
and `execute_nodedb` have no inverse. In `change`, a rollback raises
`ActiveRecord::IrreversibleMigration` before it runs any SQL. Use `up` and
`down` for these.

`create_rls_policy` rolls back too, and `drop_rls_policy` rolls back with
`using:`. `schema.rb` does not keep row policies. See
[`docs/row_policies.md`](docs/row_policies.md).

A dropped collection keeps its name until NodeDB purges it, so `db:migrate`
after `db:rollback` can raise. See
[`docs/KNOWN_ISSUES.md`](docs/KNOWN_ISSUES.md#requires-user-awareness).

### Engine-specific WITH options

Pass `engine_options:` to add engine settings to the `WITH (...)` clause:

```ruby
create_collection :items, engine: :vector,
  engine_options: { vector_field: "embedding", dim: 384, metric: "l2" } do |t|
  t.text   :id, primary_key: true
  t.vector :embedding, dim: 384
end
# CREATE COLLECTION items (...)
# WITH (engine='vector', vector_field='embedding', dim='384', metric='l2')
```

On builds before `79440ea82`, released 0.7.2 included, NodeDB does not use
`metric`, `m` and `ef_construction` when it builds the index of a vector-engine
collection. There, searches on this `l2` collection miss near rows as it grows.
Create the index before the first row is stored:

```ruby
create_vector_index :idx_items_emb,
  on: :items, column: :embedding, metric: :l2, dim: 384
```

See [`docs/KNOWN_ISSUES.md`](docs/KNOWN_ISSUES.md#requires-user-awareness).

NodeDB raises for a key that it does not know, and the error lists the allowed
keys. On a timeseries collection it raises for `retention:` and `compression:`
too. Builds before `65122e5b6`, released 0.7.2 included, ignore these keys and
raise no error, so check the spelling there. To expire rows, run `CREATE
RETENTION POLICY`.

`create_collection` takes `engine:`, `engine_options:`, `bitemporal:` and
`if_not_exists:`, and `id: false`, which does nothing. Any other option raises
`ArgumentError`. A rollback drops the collection, also when `if_not_exists:
true` found it already there.

### Strict-schema collections

For typed CRUD-style models, prefer the strict-schema engine. A schemaless
collection stores and returns every field, but NodeDB reports only the
declared columns. `create!` with another field raises
`ActiveModel::UnknownAttributeError` until the model declares the attribute.
Block-form columns work with every helper:

```ruby
create_document_strict :articles do |t|
  t.text    :id, primary_key: true
  t.text    :title
  t.text    :body
  t.integer :score
end
```

Natural keys on non-`id` columns work on current upstream:

```ruby
create_collection :products, engine: :document_strict, id: false do |t|
  t.text :sku, primary_key: true
  t.text :label
end
```

### Generators

```bash
rails g nodedb:collection articles title:text score:float embedding:vector{384} geom:geometry
rails g nodedb:collection audit_logs actor:text --engine=document_strict --bitemporal
rails g nodedb:vector_index articles embedding --dim=384 --metric=cosine
```

`nodedb:collection` emits a `create_collection` migration (vector
columns take the dim from the `field:vector{dim}` limit syntax);
`nodedb:vector_index` emits a reversible `create_vector_index` /
`drop_vector_index` migration named `idx_<collection>_<column>`.

### NodeDB column types

Migration blocks accept NodeDB-typed column methods alongside the
standard AR ones:

```ruby
create_document_strict :articles do |t|
  t.text     :id, primary_key: true
  t.text     :title
  t.vector   :embedding, dim: 384   # VECTOR(384)
  t.sparse_vector :terms            # SPARSEVECTOR
  t.geometry :geom                  # GEOMETRY
end
```

`t.vector` requires `dim:`. All three are shorthand for the raw-SQL column
form (`t.column :embedding, "VECTOR(384)"`), which keeps working.

Notes: `t.string` emits `varchar` and `t.datetime` emits `timestamp`
with no precision suffix, the spellings NodeDB accepts.

`create_table` without `engine:` makes `id` a `bigserial` key, which the
server numbers from a sequence. `create_document_strict` takes the same key
as `t.column :id, "bigserial primary key"`. For a text or UUID key, set the
value with a `before_create { self.id ||= SecureRandom.uuid }`.

On `columnar`, `kv`, `spatial`, `timeseries` and `vector`, a `create` without
an id raises. Rails runs it in a transaction and reads the new id with `RETURNING`,
and NodeDB rejects `RETURNING` in a transaction on these engines. Set the id
yourself there.

## Type casters

Columns declared `VECTOR(n)`, `GEOMETRY` or `JSON` cast automatically from
the schema: a vector reads as `Array<Float>`, and in-place edits to a JSON
value are saved. Declare an attribute for a column NodeDB does not declare,
such as a field of a schemaless collection. An `attribute :name, :json`
declaration casts the same way as a `JSON` column. On a schemaless
collection the adapter writes every declared attribute, so do not declare
one there that is meant to stay unsaved:

```ruby
class Article < ApplicationRecord
  attribute :embedding, :vector       # Array<Float>     <-> "[0.1, 0.2, ...]"
  attribute :payload,   :json         # Hash / Array     <-> JSON string
  attribute :geom,      :geometry     # String: write WKT or a GeoJSON Hash; a GEOMETRY column reads GeoJSON
end

Article.new(embedding: [0.1, 0.2, 0.3], payload: { source: "demo" })
```

Plus the connection-level quoting hook accepts Ruby values directly in raw
SQL:

```ruby
ActiveRecord::Base.connection.quote([0.1, 0.2, 0.3])
# => "'[0.1, 0.2, 0.3]'"

ActiveRecord::Base.connection.quote({ "k" => 1 })
# => "'{\"k\":1}'"
```

## Schema migrations

The adapter ships NodeDB-aware replacements for
`ActiveRecord::SchemaMigration` and `ActiveRecord::InternalMetadata`.
They auto-register on connection — Rails' standard migration tooling
works out of the box:

```ruby
# Create the tracking collections (idempotent)
connection_pool = ActiveRecord::Base.connection_pool
connection_pool.schema_migration.create_table   # CREATE COLLECTION schema_migrations ...
connection_pool.internal_metadata.create_table  # CREATE COLLECTION ar_internal_metadata ...

# Record an already-applied migration
connection_pool.schema_migration.create_version("20260101000000")

# Inspect
connection_pool.schema_migration.versions
# => ["20260101000000"]
```

`rails db:migrate`, `rails db:rollback`, and the dev-mode
`migration_error: :page_load` check all work against these collections. One
limit applies to `db:migrate` after `db:rollback`, see
[`docs/KNOWN_ISSUES.md`](docs/KNOWN_ISSUES.md).

Implementation notes:

- `CREATE COLLECTION schema_migrations (id TEXT PRIMARY KEY) WITH (engine='document_strict')`
- Lookup keys (versions, metadata keys) live in NodeDB's built-in `id`
  column. (Historical: non-`id` PKs used to collide upstream; fixed on
  current builds, the convention stays because it's harmless.)

## Per-call session settings

`with_settings { … }` sets NodeDB session variables for the duration of the
block, restoring them on exit. Useful for one-off tweaks (FTS fuzzy
distance, vector probe depth, query memory budgets) without polluting the
global connection state:

```ruby
ActiveRecord::Base.connection.with_settings(application_name: "import-job") do
  Article.insert_all(big_batch)
end
```

## Requirements

- Ruby 4.0+
- Rails 8.1 (checked on 8.1.4.1). 8.2 is not supported yet.
- **NodeDB 0.7.2**, upstream `main` at `6dc90172e` or newer, pgwire on
  port 6432 (and 6433 for the native transport). Until NodeDB 1.0, this
  gem supports only the latest NodeDB build.
  - NodeDB can change its on-disk format between builds. Start with a
    fresh data directory.
  - There is no `fts` engine — use `create_fts`.
  - Dev environments need `[auth] max_failed_logins = 0` in a TOML
    config; without it, persistent lockout state trips on routine
    probe sequences and surfaces as
    `FATAL: Password authentication failed`.

## Feature checklist

### Implemented
- [x] Connection adapter that registers under `adapter: nodedb`
- [x] Prepared statements over pgwire, on by default.
      `prepared_statements: false` turns them off. Native connections use
      the simple protocol, because the native shim has no `prepare`.
- [x] `database_version` via libpq's stock `PQserverVersion()` path — AR's
      PG version guards pass unmodified
- [x] `nodedb_version` introspection from `SHOW server_version`
- [x] Migration DSL: `create_collection`, `create_vector_index`,
      `drop_collection(if_exists:)`, `drop_vector_index`
- [x] Per-engine helpers: `create_timeseries`, `create_kv`, `create_columnar`,
      `create_spatial`, `create_document_strict`
- [x] `engine_options:` kwarg threads arbitrary settings into the WITH clause
- [x] Custom `SchemaCreation` for engine-aware DDL serialization
- [x] NodeDB-aware `SchemaMigration` + `InternalMetadata` so `rails db:migrate`,
      `db:rollback`, `db:migrate:status`, `db:seed`, and the dev-mode
      `migration_error: :page_load` check all work against `schema_migrations` /
      `ar_internal_metadata` collections
- [x] Advisory locks (`get_advisory_lock` / `release_advisory_lock`) for AR's
      concurrent-migration guard — one row per lock in the
      `ar_advisory_locks` collection, a second taker gets `false`
- [x] `Nodedb::SchemaDumper` emits engine-aware DDL into `db/schema.rb` —
      keeps explicit PRIMARY KEY columns, the `bitemporal: true` flag and the
      `crdt` option, skips internal collections, writes ND arrays as `create_array` and
      materialized views as `execute "CREATE MATERIALIZED VIEW ..."`,
      honors `ActiveRecord::SchemaDumper.ignore_tables`
- [x] Type casters: `attribute :col, :vector` / `:sparse_vector` / `:json` / `:geometry`
- [x] Quoting hooks: `Array<Numeric>` → VECTOR literal, `Hash` → JSON literal
- [x] `connection.with_settings { … }` block for scoped session vars
- [x] Model concerns: `NodeDB::Vector`, `SparseVector`, `Graph`, `Timeseries`,
      `Spatial`, `KV`, `FullTextSearch`, `HybridSearch`
- [x] `record.destroy` persists transactionally with no adapter override
- [x] `Graph.silence_libpq_noise` filter for harmless libpq stderr warnings
- [x] `create_fts(name, fulltext: [...])` — document_strict collection + `CREATE FULLTEXT INDEX` (NodeDB removed the `fts` engine)
- [x] `drop_collection` rescues missing-collection errors when `if_exists: true`
- [x] `create_collection ..., bitemporal: true` — NodeDB `BITEMPORAL` collection modifier; AR models read and write bitemporal collections, and the schema dumper round-trips the flag
- [x] `Model.graph_stats(verbose:, as_of:)` + `connection.graph_stats(collection:, verbose:, as_of:)` — `SHOW GRAPH STATS`, scoped form
- [x] `Graph#graph_algo(:pagerank, personalization: {...})` — personalized PageRank with Hash → JSON encoding (via nodedb-ruby `SQL::Graph.algo`)
- [x] `connection.show_stats / show_metrics / show_memory / show_roles / show_tenant / show_tenants / set_tenant` — operational SHOW surface; `show_tenants` lists every tenant, or those of a given name, ignoring case; tenant identifier args validated through a strict allowlist to avoid SQL-injection through the bare-identifier interpolation
- [x] Sample Rails 8 app with full CRUD walkthrough: [mkhairi/nodedb-on-rails](https://github.com/mkhairi/nodedb-on-rails)
- [x] Migration column methods: `t.vector :embedding, dim: 384`,
      `t.sparse_vector :terms` and `t.geometry :geom` work inside `create_collection` / `create_table`
      blocks (previously required `t.column :embedding, "VECTOR(384)"`)
- [x] `insert_all` / `insert_all!` / `upsert_all` — inherited PG batch
      paths verified on live NodeDB (single multi-row VALUES statement;
      conflict skip + upsert update honoured). Caveat: inside a transaction
      on KV, columnar, spatial, timeseries and vector collections, the
      result has no rows (NodeDB rejects RETURNING there)
- [x] Generators (`rails g nodedb:collection`, `nodedb:vector_index`)
- [x] CHANGELOG.md

### Pending
- [ ] Connection pool aware fixtures helper for RSpec
- [ ] gemspec push to RubyGems (currently installed from GitHub)

## Known issues

Moved to [`docs/KNOWN_ISSUES.md`](docs/KNOWN_ISSUES.md) — NodeDB-side
quirks grouped by user impact (adapter-compensated, requires awareness).
Per-bug reproductions and workaround history
live in the [issue tracker](https://github.com/mkhairi/activerecord-nodedb-adapter/issues?q=%22%5Bupstream%3ANodeDB%5D%22).
The full suite last passed on 2026-12-29 against upstream `38d9d9f91`. Of the
known issues, only those on row locks, rows without a vector, spatial filters,
`select("*")` on a join, queries around a join, sorted joins and `db:purge` were
retested on that build.

## License

Released under the **BSD 2-Clause License**. Full text: [LICENSE.md](LICENSE.md).

Independent third-party adapter. Not affiliated with, endorsed by, or
maintained by the NodeDB project. "NodeDB" is referenced solely to identify
the database this gem connects to.
