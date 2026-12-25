# Timeseries Engine

NodeDB's timeseries engine is optimised for append-heavy time data: ILP ingest,
continuous aggregation, PromQL, and time-bucketed queries.

## Setup

```ruby
# Migration. The scopes below read a TIME_KEY column named `timestamp`.
create_timeseries :metrics do |t|
  t.column :timestamp, "TIMESTAMP TIME_KEY"
  t.column :host, :text
  t.column :cpu, :float
end

# Model
class Metric < ApplicationRecord
  include NodeDB::Timeseries
  self.primary_key = nil  # timeseries collections have no surrogate PK
end
```

## Queries

```ruby
# Filter by time range
Metric.since(1.hour.ago)
Metric.until_time(Time.current)
Metric.since(1.hour.ago).until_time(30.minutes.ago)

# Combine with standard AR scopes
Metric.since(1.day.ago).where(host: "web-01").order(:timestamp)

# One calculation per bucket. See group_by_bucket below.
Metric.since(1.day.ago).group_by_bucket("1 hour").average(:cpu)

# time_bucket — returns a SQL fragment for use in select/group
Metric.select(Metric.time_bucket("5 minutes"))
      .select("host, AVG(cpu) AS avg_cpu")
      .group("bucket, host")
      .order("bucket")
```

## group_by_bucket

`group_by_bucket(interval, column: :timestamp)` returns a relation that is
grouped by `time_bucket`. Call a calculation on it: `count`, `sum`,
`average`, `minimum` or `maximum`. The result is a Hash with a `Time` key for
each bucket. The key is in UTC with `ActiveRecord.default_timezone = :utc`,
the Rails default. It is not a `TimeWithZone`. Call `in_time_zone` to show it.

```ruby
Metric.group_by_bucket("1 hour").average(:cpu)
# => { 2026-05-09 10:00:00 UTC => 0.5, 2026-05-09 09:00:00 UTC => 0.8 }

Metric.group(:host).group_by_bucket("5 minutes").count
# => { ["web-01", 2026-05-09 10:00:00 UTC] => 1, ... }
```

- The order of the keys is not fixed. Use `.sort.to_h` for time order. It
  raises when a key is `nil` or holds a `nil`, so remove those keys first.
- A bucket with no rows has no key. `{}` means that no row matches.
- Loading the relation itself raises, because it selects every column.
- `column:` must hold a time: a `TIMESTAMP` column, or a `BIGINT` column of
  epoch milliseconds. NodeDB reads the name in lower case, so `"TS"` names
  the column `ts`. A column that is declared with upper-case letters raises.
  A number column that holds no time gives wrong keys and no error.
- A NULL value has the key `nil`. On released 0.7.2, a NULL `TIMESTAMP` in a
  timeseries collection reads as 1970-01-01 and goes into that bucket.
- The interval follows the `time_bucket` rule below. NodeDB rejects an
  interval that it cannot read, such as `"1 month"` or `"0"`.

## SQL emitted (simplified)

```sql
-- since(Time.utc(2026, 5, 9, 9)) compares epoch milliseconds
SELECT * FROM metrics WHERE timestamp > 1778317200000
SELECT time_bucket('5 minutes', timestamp) AS bucket, host, AVG(cpu) AS avg_cpu
  FROM metrics GROUP BY bucket, host ORDER BY bucket
```

## time_bucket options

```ruby
Metric.time_bucket("1 hour")                  # time_bucket('1 hour', timestamp) AS bucket
Metric.time_bucket("5 minutes", as: :window)  # time_bucket('5 minutes', timestamp) AS window
```

The interval holds only digits, letters and spaces, with at least one
digit or letter. `as:` is a bare identifier. Anything else raises `ArgumentError`.
The same interval rule applies to `group_by_bucket`, and its `column:` is a
bare identifier.
