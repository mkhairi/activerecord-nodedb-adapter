# Vector Search

NodeDB's vector engine supports HNSW indexing with SQ8/PQ quantization
and cosine, dot-product, and Euclidean distance metrics.

## Setup

```ruby
# Migration
create_collection :articles
create_vector_index :idx_articles_emb,
  on: :articles, column: :embedding, metric: :cosine, dim: 384

# Model
class Article < ApplicationRecord
  include NodeDB::Vector
  vector_column :embedding, dim: 384
end
```

A schemaless collection needs a vector index before `search_vector`
runs. With no index, `search_vector` raises
`ActiveRecord::StatementInvalid` with `vector index on '<collection>'
(<column>) does not exist`. With `filter:`, or on a scope with conditions,
it raises no error. It returns the squared L2 distance and a `nil` `surrogate`. An index created
after the rows exist covers those rows. A `document_strict` collection
with a declared `VECTOR(n)` column needs no index (checked in psql).

## Writing vectors

A `VECTOR(n)` column takes a Ruby array of numbers. `create!` and
`update!` write it on a schemaless, `document_strict` or vector-engine
collection. `insert_all` writes it on the last two.

```ruby
create_collection :items, engine: :vector, id: false,
  engine_options: {vector_field: "embedding", dim: 3} do |t|
  t.text :id, primary_key: true
  t.vector :embedding, dim: 3
end

Item.create!(id: "a", embedding: [0.1, 0.2, 0.3])
```

A value that is not a vector raises `ArgumentError` at assignment: a `nil`,
non-numeric, NaN or infinite element, text that is not a JSON array, or a
value that is not an Array or a String. Blank text is `nil`.

The vector engine accepts only an array. The adapter writes the value
as an `ARRAY[...]` literal, or binds it as a `float8[]` parameter. Every
`INSERT` on a vector-engine collection must set the vector field.

## Nearest records

```ruby
hits = Article.where(tenant_id: 1).nearest_vector(query_embedding, limit: 10)
hits.map { |article| [article.id, article.title, article.search_distance] }

Article.nearest_vector(:embedding, query_embedding, limit: 10)
```

`nearest_vector(column = nil, embedding, limit:)` returns a relation of records,
nearest first. `column` is optional when the model declares one `vector_column`.
Its letter case is exact. A bad argument raises `ArgumentError`. An embedding of
the wrong dimension raises `ActiveRecord::StatementInvalid` when the relation
loads.

`search_distance` is a Float:

| Collection | Distance |
|---|---|
| With a vector index | The `metric` of the index |
| Without an index | Squared L2 |

A row without a vector is not in the result. `nearest_vector` adds a condition
for this. `unscope(:where)`, `except(:where)` and `only` remove it, and the
relation then raises `ArgumentError`. `unscope(where: :column)` works.

An empty relation means that no row in the scope has a vector to compare.

A model with its own `search_distance` attribute keeps it, and the distance is
then in `article[:nodedb_search_distance]`. A schemaless collection reports only
`id`, so the search selects the attributes that the model declares.

The search applies the scope it is called on. A scope with an order, a limit, an
offset, a join, a group, `having`, `distinct`, a custom `from`, a lock, a CTE, or
`includes` with references raises `ArgumentError`. A `select` in the scope is
kept. The rules for later calls are the same as for
[`nearest_sparse`](sparse_vector.md#scopes-and-later-calls).

A join after the search raises `ActiveRecord::StatementInvalid` when the joined
table has a column of the same name as the vector column.
A join on a `has_many` association repeats a record for each joined row, and
`limit:` counts those rows.

## Nearest-neighbour search

```ruby
Article.search_vector(:embedding, query_embedding, limit: 10)
# => [{ "id" => "a1", "surrogate" => 12, "distance" => 0.043 }, ...]

# With a filter (safe SQL fragment, no user input; keep columns unqualified)
Article.search_vector(:embedding, query_embedding, limit: 5, filter: "published = true")
```

`search_vector` returns an Array of `{ "id", "surrogate", "distance" }`
hashes: the document id, the internal surrogate id and the distance. NodeDB
`38d9d9f91` and newer do not return the surrogate id, so it is `nil` there. A
row without a vector is not in the result. On a
schemaless collection, NodeDB's `SEARCH ... USING VECTOR()` result also
carries the document's other fields. The hashes leave them out. Look up
content with a follow-up query when needed.

`search_vector` accepts only a plain column name. `limit:` must be a positive
Integer.

### Scopes

`search_vector` applies the conditions of the scope it is called on: `where`,
`none`, a `default_scope` and the type of an STI subclass. `filter:` is joined
to them with `AND`. The distance replaces the order of the scope.

`filter:` is raw SQL. Never build it from user input. An unbalanced parenthesis
in it can leave the scope.

```ruby
Article.where(tenant_id: 1).search_vector(:embedding, query_embedding, limit: 5)
```

A scope with a limit, an offset, a join, a group, `having`, `distinct`, a
custom `from`, a lock, a CTE, or `includes` with references raises
`ArgumentError`. Use the `limit:` argument for a limit. A `select` in the scope
is ignored.

`search_vector` quotes the collection name and emits the column name
without quotes. NodeDB folds an unquoted name to lower case, so
`search_vector` does not find a column with upper-case letters in its
name.

## SQL emitted

```sql
SEARCH "articles" USING VECTOR(embedding, ARRAY[0.1, 0.2, ...], 10)
SELECT *, vector_distance(embedding, ARRAY[0.1, 0.2, ...]) AS distance FROM "articles" WHERE ((published = true)) ORDER BY vector_distance(embedding, ARRAY[0.1, 0.2, ...]) LIMIT 5
```

NodeDB rejects a `SEARCH` statement with a trailing `WHERE`, so a search with
`filter:`, or on a scope with conditions, emits the `SELECT` that `SEARCH`
rewrites into.

## Index options

| Option | Values | Default |
|--------|--------|---------|
| `metric` | `:cosine`, `:dot`, `:euclidean` | `:cosine` |
| `dim` | integer | required |

`search_vector` ranks by the index `metric` and returns its
`distance`:

- **`:cosine`:** the cosine distance.
- **`:dot`:** the negative inner product.
- **`:euclidean`:** the squared L2 distance.
