# Row policies

A row policy limits the rows that a NodeDB login can see or change. The server
applies it to each query of that login.

**A superuser login bypasses policies.** Give the app a login that is not a
superuser.

Only a superuser or a `tenant_admin` login can create, drop or list policies.
The migration login must be one of them. A `tenant_admin` login does not bypass
policies.

## Create and drop

```ruby
class AddNotesPolicy < ActiveRecord::Migration[8.1]
  def change
    create_rls_policy "own rows", on: :notes, using: "owner = $auth.username"
  end
end
```

`create_rls_policy(name, on:, using:, for: :all, restrictive: false, if_not_exists: false)`

| Argument        | Meaning                                                  |
|-----------------|----------------------------------------------------------|
| `using:`        | The predicate. A blank value raises `ArgumentError`.     |
| `for:`          | `:read`, `:write` or `:all`.                             |
| `restrictive:`  | `true`: a row must pass this policy too.                 |
| `if_not_exists:`| `true` keeps an existing policy with this name.          |

`using:` is SQL and goes to the server as written. Pass developer input only.
Never build it from request data.

`drop_rls_policy(name, on:, if_exists: false)` removes a policy. NodeDB refuses
`DROP COLLECTION` while a policy is on the collection, so drop the policy first.

With `table_name_prefix` or `table_name_suffix`, Rails adds them to the policy
name and not to `on:`. Pass the full collection name in `on:`.

Names keep their case. `on: "Notes"` does not match the collection `notes`.

## Rollback

`create_rls_policy` rolls back in `change`. The rollback drops the policy, also
when `if_not_exists: true` kept an older one. `drop_rls_policy` rolls back only
with `using:`. Pass `for:` and `restrictive:` too, as the policy had them.
Without them, the rollback creates a permissive policy for `:all`.

```ruby
def change
  drop_rls_policy "own rows", on: :notes, using: "owner = $auth.username", for: :read
end
```

## `schema.rb`

NodeDB does not report the predicate of a policy, so `schema.rb` cannot create
it. The dump writes a comment for each policy:

```ruby
  # row policy "own rows" on "notes" is not dumped: NodeDB does not report its predicate.
  # A schema load leaves the rows of "notes" open until the app creates the policy again.
```

`db:schema:load` and `db:test:prepare` create no policy. Create each policy
again after a load, for example in a setup task with `if_not_exists: true`.

The dump of a login that cannot list policies writes this:

```ruby
  # Row policies are unknown: the server did not list them for this login.
  # A schema load creates no policy. The app must create each one again.
```

## One connection pool per tenant login

`$auth.username` is the login of the connection. Give each tenant a login, and
one pool for each login.

```sql
CREATE USER acme WITH PASSWORD '...' ROLE readwrite;
```

```yaml
# config/database.yml
production:
  primary: &primary
    adapter: nodedb
    host: localhost
    database: default
    username: app_owner   # runs the migrations
    password: <%= ENV["NODEDB_PASSWORD"] %>
  acme:
    <<: *primary
    username: acme
    password: <%= ENV["ACME_NODEDB_PASSWORD"] %>
    database_tasks: false
  globex:
    <<: *primary
    username: globex
    password: <%= ENV["GLOBEX_NODEDB_PASSWORD"] %>
    database_tasks: false
```

```ruby
class TenantRecord < ApplicationRecord
  self.abstract_class = true

  connects_to shards: {
    acme: {writing: :acme},
    globex: {writing: :globex}
  }
end

class Note < TenantRecord
end

TenantRecord.connected_to(shard: :acme) { Note.all.to_a }
```

Rails uses the first shard outside `connected_to`. Wrap each request and job in
`connected_to`, with a shard that comes from the authenticated user.

A model that does not inherit `TenantRecord` uses the `primary` login. A
superuser there sees every row.

Put a login that owns no rows first, so code outside `connected_to` reads
nothing.
