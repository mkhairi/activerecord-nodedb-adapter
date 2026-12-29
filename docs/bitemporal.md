# Bitemporal Collections

NodeDB's `BITEMPORAL` modifier keeps every committed version of every
row in a `document_strict` collection. Current-state reads are plain
ActiveRecord; time-travel reads use the `AS OF SYSTEM TIME` scan
suffix.

## Setup

```ruby
# Migration
create_collection :audit_logs, engine: :document_strict, bitemporal: true do |t|
  t.text :id, primary_key: true
  t.text :actor
  t.text :action
  t.text :recorded_at
end
```

## Reads

```ruby
# Current state — plain ActiveRecord
AuditLog.where(actor: "alice")
AuditLog.count

conn = ActiveRecord::Base.connection

# Full version history: every committed version, each row carrying
# `_ts_system` (commit timestamp in ms)
conn.select_all("SELECT * FROM audit_logs AS OF SYSTEM TIME NULL").to_a

# Rows current at a past instant (ms epoch)
conn.select_all("SELECT * FROM audit_logs AS OF SYSTEM TIME #{1.hour.ago.to_i * 1000}").to_a
```

`AS OF SYSTEM TIME` is a FROM-clause suffix. `WHERE`, `ORDER BY`,
`GROUP BY` and computed columns work in the SQL.

## Writes

Plain ActiveRecord on current upstream: `create!` / `update!` /
`destroy` persist and version normally. Prefer the `NodeDB::Bitemporal` concern for
time-travel reads:

```ruby
class AuditLog < ApplicationRecord
  include NodeDB::Bitemporal
  validates :actor, :action, :recorded_at, presence: true
end

AuditLog.versions        # full audit trail, oldest first
AuditLog.history("l-42") # one record's trail
AuditLog.as_of(1.hour.ago).where(actor: "alice").count
```

`versions` and `history` return hashes. `as_of` returns a read-only relation.

### `as_of`

`where`, `order`, `limit`, `offset`, `count`, `sum`, `pluck`, `find`, `exists?`,
`find_each` and `in_batches` on the relation read the old state.

Every bulk write on the relation raises `ArgumentError`: updates, deletes,
inserts, upserts, counters, `create`, `new`, `build`, `first_or_initialize`,
`find_or_initialize_by` and the `find_or_create_by` family. `merge`, `or` and
`unscope(:readonly)` keep that.

### Where the guard does not hold

A class method that you call on the relation, and a `scoping` block, run on the
model. There `update_all` and `delete_all` raise. These calls do not pass through
the relation, and they write current rows:

- `create`, and `new` with `save`
- `update_counters`, `increment_counter`, `decrement_counter`, `reset_counters`

These calls give a relation without the guard:

- `unscoped`
- `default_scoped`, which also reads current rows
- `except(:extending)` followed by a merge into another relation, such as
  `AuditLog.all.merge(old.except(:extending))`

### Reads of current rows

- `merge` into a relation of another model drops the time, as in
  `Item.joins(:order).merge(Order.as_of(time))`.
- `preload`, `includes` without references, and associations read the other
  table at the current time.
- `unscope(:from)`, `except(:from)`, `only(:where)` and a later `from` drop the
  time. Writes on the relation still raise. `default_scoped` drops both.
- `reload`, `lock!` and `with_lock` read the current row. NodeDB `38d9d9f91` and
  newer refuse the last two.

### Queries that the server rejects

These raise `ActiveRecord::StatementInvalid`:

- `joins`, `left_joins`, `eager_load` and `includes` with references
- `lock`

### Subqueries

NodeDB applies one `AS OF` to the whole statement. So an `as_of` relation in a
hash condition, such as `where(id: relation)`, `where.not` or `rewhere`, raises
`ArgumentError`. Load the values first:

```ruby
ids = AuditLog.as_of(time).where(actor: "alice").pluck(:id)
AuditLog.where(id: ids) # current rows
```

A plain relation as a subquery inside an `as_of` relation reads at the time of
the outer relation.

The check covers hash conditions and the values of a string condition in
`where`, `where.not` and `having`, such as `where("id IN (?)", relation)`. Do
not pass an `as_of` relation to `find_by_sql`, `update_all`, `with`, `from` or
`arel`, and do not put its `to_sql` into SQL text. No error stops these calls in
Ruby. The server rejects the statement, or reads all of it at the old time.

### Records

A record from `as_of` raises `ActiveRecord::ReadOnlyRecord` for `save`,
`update`, `destroy`, `delete`, `touch`, `update_column`, `increment!` and
`toggle!`. After `reload`, the record stays read-only.

Associations write current rows. To read another model at the same time, call
`as_of` on it:

```ruby
time = 1.hour.ago
logs = AuditLog.as_of(time).to_a
actors = Actor.as_of(time).where(id: logs.map(&:actor))
```

`as_of` rounds a time down to the millisecond. It also takes an integer, such
as a `_ts_system` value.

### Scopes

The three methods apply the conditions of the scope they are called on:
`where`, `none`, a `default_scope` and the type of an STI subclass.

```ruby
AuditLog.where(actor: "alice").as_of(1.hour.ago)
AuditLog.where(actor: "alice").versions
```

In `versions` and `history`, the scope filters each version on its own values.
A record that changed from `actor: "alice"` to `actor: "bob"` gives only the
versions with `alice`. So a trail on a scope can have gaps.

`as_of` keeps the order of the scope. `versions` and `history` ignore it and
stay oldest first.

A scope with a limit, an offset, a join, a group, `having`, `distinct`, a
custom `from`, a lock, a CTE, or `includes` with references raises
`ArgumentError`. You can add a limit after `as_of`.

`as_of` applies a `select` of the scope. `versions` and `history` ignore it.

## Drop and recreate

DROP + CREATE under the same name is safe on current upstream: the
recreated collection starts empty and the old version history stays
buried.

Upstream bug records are in the
[issue tracker](https://github.com/mkhairi/activerecord-nodedb-adapter/issues?q=%22%5Bupstream%3ANodeDB%5D%22);
a working demo is in the
[nodedb-on-rails](https://github.com/mkhairi/nodedb-on-rails)
sample app (audit-log page).
