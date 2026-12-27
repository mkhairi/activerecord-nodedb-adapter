# Sparse Vector Search

A sparse vector holds a weight for a few of many dimensions, such as one
dimension per vocabulary word. NodeDB ranks rows by the dot product of the
stored vector and the query.

## Setup

```ruby
# Migration
create_document_strict :docs do |t|
  t.text :id, primary_key: true
  t.text :topic
  t.sparse_vector :terms
end

# Model
class Doc < ApplicationRecord
  include NodeDB::SparseVector
  sparse_vector_column :terms
end
```

The search needs a `SPARSEVECTOR` column on a `document_strict` collection. No
index call is necessary. For any other column or engine NodeDB returns no rows
and no error, so `nearest_sparse` raises `ArgumentError` there.

`add_column :docs, :terms, :sparse_vector` adds the column to a collection with
rows. NodeDB indexes each row that you write after that. `schema.rb` holds the
column.

## Writing

```ruby
Doc.create!(id: "a", topic: "db", terms: {3 => 1.0, 7 => 0.5})
Doc.create!(id: "b", topic: "db", terms: "{3: 0.2}")
Doc.find("a").terms  # => {3 => 1.0, 7 => 0.5}
```

A key is an Integer from 0 to 4294967295, or its decimal text. A weight is a
finite number in the 32-bit float range. Anything else raises `ArgumentError`
at assignment, and so does a duplicate dimension. An in-place change of the
Hash is saved.

`79440ea82` raises for text that is not a sparse vector. Builds before it,
released 0.7.2 included, accept any text in the column. They leave a row whose
text they cannot parse out of the index, without an error. A model without
`sparse_vector_column` writes a Hash as such text. The attribute reads it as
`nil`. Find these rows with `Doc.where.not(terms: nil).reject(&:terms)`, and
write them again.

## Searching

```ruby
hits = Doc.where(topic: "db").nearest_sparse(:terms, {3 => 1.0}, limit: 10)
hits.map { |doc| [doc.id, doc.search_score] }  # => [["a", 1.0], ["b", 0.2000...]]
```

`nearest_sparse` returns a relation of records, best match first. A row that
shares no dimension with the query is not in the result. A query with no
weight that is not zero raises `ArgumentError`.

`search_score` is a Float. It raises
`ActiveModel::MissingAttributeError` on a record that no search returned. A
model with its own `search_score` attribute keeps it, and the score is then in
`doc[:nodedb_search_score]`.

## Scopes and later calls

The search applies the scope it is called on: `where`, `none`, a
`default_scope` and the type of an STI subclass. A scope with an order, a
limit, an offset, a join, a group, `having`, `distinct`, a custom `from`, a
lock, a CTE, or `includes` with references raises `ArgumentError`.

- **`where` after the search** filters before the ranking. It cannot return
  rows outside the scope.
- **`count`, `size`, `exists?`, `any?`, `first`, `second`, `last`, `take`,
  `pick`, `pluck`, `ids`** agree with the records of the relation.
- **`exists?(id)`, `find` and `find_by`** filter before the ranking, as `where`
  does. They can match a row that `limit:` leaves out.
- **`limit`** after the search replaces `limit:`.
- **`unscope(:limit)`** returns every row of the scope that the search matches,
  ranked. With `hybrid_search` NodeDB raises. With `nearest_sparse`, builds
  before `65122e5b6`, released 0.7.2 included, return at most 10 rows, without an
  error. Use a larger `limit` there.
- **`update_all`, `delete_all` and `destroy_all`** write only to the rows of the
  relation.
- **`order`** after the search sorts ties only.
- **`offset`, `reorder`, `find_each` and `in_batches`** raise `ArgumentError`
  on every build. On builds before `79440ea82`, released 0.7.2 included, NodeDB
  ranks only `limit:` rows, so a later page is short. Use a larger `limit:`.
- **`unscope(:order)`, `except(:order)`, `only(:where, :limit)` and a merge into
  an ordered or offset relation** raise `ArgumentError` when the relation runs.
- **`sum`, `average`, `minimum` and `maximum`** raise `ArgumentError`, because
  they read rows outside the ranking. Use `hits.sum { ... }`.
- **`group`** raises `ArgumentError`.
- **`distinct.pluck`, `distinct.pick`, `distinct.count(:column)` and
  `count("DISTINCT column")`** raise `ArgumentError`. Use `hits.pluck(...).uniq`.
- **`distinct`** after `nearest_vector` or `nearest_sparse` raises
  `ActiveRecord::StatementInvalid` on `65122e5b6`, from `count`, `ids` and
  `exists?` too. Use `hits.uniq` or `hits.map(&:topic).uniq`. Builds before it,
  released 0.7.2 included, keep the records. When the select list leaves out the
  primary key, as in `hits.reselect(:topic).distinct`, they can return equal
  rows. The load, `count` and `size` then raise `ArgumentError`, and `ids` still
  reads the keys. After `nearest_vector` with a join, or with a subquery in
  `where`, NodeDB applies `distinct` on every build. Measured on
  `document_strict` collections.
- **`reverse_order`** raises `ActiveRecord::IrreversibleOrderError`.
- **`or`** joins two searches that differ only in their conditions. With a plain
  relation it raises `ArgumentError`.
- **Two searches must not be merged.** Both orders stay, and the second `limit:`
  wins.
- **`Other.joins(:docs).merge(hits)`** with `nearest_vector` gives `Other`
  records with the columns of `Doc`, `id` included. With the other searches
  NodeDB raises.
- **A search as the scope of a `has_many` or `has_one`** works for one owner.
  `preload` and `includes` of several owners raise `ArgumentError`, because one
  statement applies `limit:` to the rows of all owners. Read the association of
  each owner.
- **`eager_load` and `joins` of that association** drop the ranking and `limit:`,
  as Rails does for each scope with a limit. With `nearest_vector`,
  `nearest_sparse` and `hybrid_search` they return every row of the owner. With
  `fts_search` NodeDB raises.
- **`has_many :through`** over that association drops `limit:` too. With
  `nearest_vector` it returns rows, nearest first. With the other searches
  NodeDB raises.
- **`unscope(:select)`** drops the score, and the records can carry extra fields
  from the server.
- **The relation as a subquery** needs one column. `Doc.where(id: hits)`
  raises `ActiveRecord::StatementInvalid`. `Doc.where(id: hits.reselect(:id))`
  gives the rows of `hits`, without their order, and so does `delete_all` on it.
- **`select`** before or after the search keeps the score. `select("*")` raises
  `ActiveRecord::StatementInvalid`, because NodeDB cannot compute a score
  next to `*`.

## SQL emitted

```sql
SELECT "docs"."id", "docs"."topic", "docs"."terms",
       sparse_score("terms", '{3: 1.0}') AS nodedb_search_score
FROM "docs" WHERE "docs"."topic" = 'db'
ORDER BY sparse_score("terms", '{3: 1.0}') DESC LIMIT 10
```

In your own SQL, write the column without its table. On builds before
`79440ea82`, released 0.7.2 included, `sparse_score("docs"."terms", ...)`
returns no rows and no error.
