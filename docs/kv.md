# Key-Value Engine

NodeDB KV provides O(1) lookups, TTL, sorted indexes, and SQL queryability.

## Setup

```ruby
# Migration
create_collection :kv_sessions, engine: :kv

# Model
class KvSession < ApplicationRecord
  include NodeDB::KV
  self.primary_key = :key
  self.table_name  = "kv_sessions"
end
```

## Operations

```ruby
# Set a value (with optional TTL in seconds)
KvSession.kv_set("sess_abc", "user_id:42", ttl: 3600)

# Get a value
KvSession.kv_get("sess_abc")  # => "user_id:42"

# Check existence
KvSession.kv_exists?("sess_abc")  # => true

# Delete. Returns the number of deleted rows
KvSession.kv_delete("sess_abc")  # => 1

# Standard AR queries still work (KV is SQL-queryable)
KvSession.where("key LIKE 'sess_%'").count
```

## Scopes

`kv_get`, `kv_exists?` and `kv_delete` apply the conditions of the scope they
are called on: `where`, `none`, a `default_scope` and the type of an STI
subclass. They ignore its order.

```ruby
KvSession.where(tenant_id: 1).kv_get("sess_abc")     # nil for a key of another tenant
KvSession.where(tenant_id: 1).kv_delete("sess_abc")  # 0 for a key of another tenant
```

`kv_set` raises `ArgumentError` on a scope with conditions. The upsert cannot
check that an existing key belongs to the scope. A `default_scope`, `none` and
an STI subclass have conditions too. There are two ways to write:

```ruby
# Raises ActiveRecord::RecordNotUnique when any tenant has the key
KvSession.where(tenant_id: 1).create!(key: "sess_abc", value: "user_id:42")

# Overwrites the key of any tenant
KvSession.unscoped { KvSession.kv_set("sess_abc", "user_id:42") }
```

`unscoped` keeps the type condition of an STI subclass, so call `kv_set` on
the base class.

A scope with a limit, an offset, a join, a group, `having`, `distinct`, a
custom `from`, a lock, a CTE, or `includes` with references raises
`ArgumentError` in all four helpers. A `select` in the scope is ignored.

## SQL emitted

```sql
INSERT INTO "kv_sessions" (key, value, ttl) VALUES ('sess_abc', 'user_id:42', 3600)
  ON CONFLICT (key) DO UPDATE SET value = 'user_id:42'
SELECT key, value FROM "kv_sessions" WHERE "kv_sessions"."key" = 'sess_abc' LIMIT 1
DELETE FROM "kv_sessions" WHERE "kv_sessions"."key" = 'sess_abc'
```

`ttl:` is in seconds and must be positive. A `kv_set` without `ttl:`
clears an existing TTL.

`kv_set` writes one key per statement. A multi-row `INSERT` or
`UPSERT`, and `insert_all` or `upsert_all`, keeps each row's own `ttl`.
A `where(ttl: n)` scope sets one `ttl` on every row. Inside a
transaction, `insert_all` and `upsert_all` return no rows. NodeDB
rejects `RETURNING` on a KV write there.
