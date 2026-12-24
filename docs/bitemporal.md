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
AuditLog.as_of(1.hour.ago)
```

The rows come back as hashes.

`as_of` rounds a time down to the millisecond. It also takes an integer, such
as a `_ts_system` value.

### Scopes

The three helpers apply the conditions of the scope they are called on:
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
`ArgumentError`. A `select` in the scope is ignored, so `as_of` on an order by
one of its aliases raises `ActiveRecord::StatementInvalid`.

## Drop and recreate

DROP + CREATE under the same name is safe on current upstream: the
recreated collection starts empty and the old version history stays
buried.

Upstream bug records are in the
[issue tracker](https://github.com/mkhairi/activerecord-nodedb-adapter/issues?q=%22%5Bupstream%3ANodeDB%5D%22);
a working demo is in the
[nodedb-on-rails](https://github.com/mkhairi/nodedb-on-rails)
sample app (audit-log page).
