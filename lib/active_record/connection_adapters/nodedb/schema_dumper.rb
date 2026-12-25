require "active_record/schema_dumper"

module ActiveRecord
  module ConnectionAdapters
    module Nodedb
      # Custom Rails SchemaDumper for NodeDB collections.
      #
      # The base AR SchemaDumper emits `create_table` blocks per pg_class
      # entry. NodeDB uses CREATE COLLECTION + per-engine helpers, so we
      # walk `connection.collections` and emit the engine-aware migration
      # commands the adapter ships (create_document_strict, create_timeseries,
      # create_kv, etc).
      #
      # Skips internal collections (`schema_migrations`, `ar_internal_metadata`,
      # `ar_advisory_locks`).
      class SchemaDumper < ::ActiveRecord::SchemaDumper
        # AR makes ::SchemaDumper.new private; expose it on the subclass so
        # the adapter's `create_schema_dumper` factory can instantiate us.
        public_class_method :new

        # Engine -> migration helper name
        ENGINE_HELPER = {
          "document_strict" => "create_document_strict",
          "timeseries" => "create_timeseries",
          "kv" => "create_kv",
          "columnar" => "create_columnar",
          "spatial" => "create_spatial"
        }.freeze

        # ar_advisory_locks is created lazily by the migration advisory
        # lock itself, so a dumped block always collides on db:schema:load.
        INTERNAL_TABLES = %w[schema_migrations ar_internal_metadata ar_advisory_locks].freeze

        # Dev/test/spec runs share the default database, so collections
        # leaked by an interrupted suite run would get baked into schema.rb. Ignore
        # this stack's spec/smoke prefixes by default; apps add their own
        # via ActiveRecord::SchemaDumper.ignore_tables (strings or
        # regexps, honored below like the stock dumper).
        SPEC_LEAK_PATTERNS = [
          /\Abt_spec_/, /\Abt_dump_/, /\Acols_spec_/, /\Adequal_/,
          /\Amyapp_tmp_/, /\Anv_native_/, /\Aplain_dump_/,
          /\Asmoke_/, /\Atest_adapter_/, /\Atest_articles_/, /\Atest_ia_/,
          /\Atest_kv_/, /\Atest_metrics_/, /\Atest_posts_/, /\Atest_social_/,
          /\Atest_tdef_/, /\Atxn_delete_/, /\Avquery_bypass_/
        ].freeze

        # Override Rails' `tables(stream)` step — emit our own DSL for each
        # NodeDB collection, then each materialized view and row policy.
        def tables(stream)
          views = materialized_views
          # SHOW COLLECTIONS lists the target of each view, except a STREAMING
          # one, which can share its name with a collection.
          targets = views.filter_map { |view| view["name"] unless streaming?(view) }
          @dumped = []
          collections = @connection.collections.sort - INTERNAL_TABLES - targets
          collections.each do |name|
            next if skipped?(name)

            dump_collection(name, stream)
          end
          dump_views(views.reject { |view| skipped?(view["name"]) }, stream)
          dump_row_policies(stream)
        end

        private

        def skipped?(name)
          ignored?(name) || SPEC_LEAK_PATTERNS.any? { |p| p.match?(name) }
        end

        # An unreadable list must not stop the dump. Each view then goes into
        # schema.rb as a collection.
        def materialized_views
          @connection.execute_nodedb("SHOW MATERIALIZED VIEWS").sort_by { |view| view["name"] }
        rescue ActiveRecord::QueryAborted
          # A lost connection or a timeout is not a refusal.
          raise
        rescue ActiveRecord::StatementInvalid
          []
        end

        def streaming?(view)
          view["refresh_mode"] == "STREAMING"
        end

        # CREATE MATERIALIZED VIEW needs its source, so a view follows it. A
        # view gets a comment when schema.rb does not create its source.
        def dump_views(views, stream)
          streaming, pending = views.partition { |view| streaming?(view) }
          while (view = pending.find { |v| @dumped.include?(v["source"]) })
            pending.delete(view)
            @dumped << view["name"]
            stream.puts "  execute #{view_sql(view).inspect}"
            # SHOW INDEXES refuses a name that contains a space.
            dump_indexes(view["name"], stream) if UNQUOTED_NAME.match?(view["name"])
            stream.puts
          end

          pending.each do |view|
            stream.puts "  # #{view_label(view)} is not dumped: schema.rb does not create its source. After a schema load, run:"
            stream.puts "  #   execute #{view_sql(view).inspect}"
          end
          streaming.each do |view|
            stream.puts "  # #{view_label(view)} is not dumped: NodeDB does not report the query of a STREAMING view."
          end
        end

        # A comment only: NodeDB does not report the predicate of a policy.
        def dump_row_policies(stream)
          policies = probe { @connection.execute_nodedb("SHOW RLS POLICIES").to_a }
          policies.select { |policy| @dumped.include?(policy["collection"]) }
            .sort_by { |policy| policy.values_at("collection", "name") }
            .each do |policy|
              name, collection = policy.values_at("name", "collection").map(&:inspect)
              stream.puts "  # row policy #{name} on #{collection} is not dumped: NodeDB does not report its predicate."
              stream.puts "  # A schema load leaves the rows of #{collection} open until the app creates the policy again."
            end
        rescue ActiveRecord::QueryAborted
          raise
        rescue ActiveRecord::StatementInvalid
          stream.puts "  # Row policies are unknown: the server refuses to list them for this login."
          stream.puts "  # A schema load creates no policy. The app must create each one again."
        end

        def view_label(view)
          "materialized view #{view["name"].inspect} on #{view["source"].inspect}"
        end

        def view_sql(view)
          name, source, mode = view.values_at("name", "source", "refresh_mode").map { |v| @connection.quote_column_name(v) }
          sql = "CREATE MATERIALIZED VIEW #{name} ON #{source} AS #{view["query"]}"
          # FULL is the default. The server takes any text as a mode, in either quotes.
          sql += "\nWITH (REFRESH = #{mode})" unless view["refresh_mode"] == "FULL"
          sql
        end

        def dump_collection(name, stream)
          # SHOW COLLECTIONS lists tenant-homed collections daemon-wide,
          # but only a session bound to that tenant can DESCRIBE them —
          # and they don't belong in the default tenant's schema.rb.
          rows = begin
            probe { @connection.execute("DESCRIBE #{name}").to_a }
          rescue ActiveRecord::StatementInvalid
            return
          end
          engine = detect_engine(rows)
          vector_options = vector_engine_options(rows) if engine == "vector"
          return skip_vector_collection(name, stream) if engine == "vector" && !vector_options

          @dumped << name
          return dump_array(name, rows, stream) if engine == "array"

          helper = ENGINE_HELPER[engine] || "create_collection"
          user_columns = extract_user_columns(rows)

          if vector_options
            stream.puts "  # NodeDB does not report the metric, m, ef_construction, quantization, storage_dtype and"
            stream.puts "  # payload_indexes of #{name.inspect}. Add the ones you set to engine_options:."
          end

          stream.print "  #{helper} #{name.inspect}"
          stream.print ", engine: :#{engine}" if helper == "create_collection" && engine
          stream.print ", engine_options: {#{vector_options}}" if vector_options
          stream.print ", engine_options: {crdt: true}" if crdt?(name, rows)
          stream.print ", bitemporal: true" if bitemporal?(name)
          if user_columns.any?
            stream.puts " do |t|"
            user_columns.each do |field, type|
              type = serial_type(name, field, type)
              stream.puts %(    t.column #{field.to_sym.inspect}, #{type.inspect})
            end
            stream.puts "  end"
          else
            stream.puts
          end
          dump_indexes(name, stream)
          stream.puts
        end

        # For a query that can fail. An error aborts an open transaction, and a
        # nested transaction limits that to this query. Without it, DESCRIBE
        # then fails for each later collection, and the dump leaves them out.
        def probe(&query)
          @connection.transaction_open? ? @connection.transaction(requires_new: true, &query) : query.call
        end

        # The vector engine requires `vector_field` and `dim`, and NodeDB
        # reports neither. One VECTOR column gives both.
        def vector_engine_options(rows)
          vectors = rows.filter_map do |row|
            dim = row["type"][/\AVECTOR\s*\(\s*(\d+)\s*\)/i, 1]
            [row["field"], dim.to_i] if dim
          end
          return unless vectors.one?

          field, dim = vectors.first
          "vector_field: #{field.inspect}, dim: #{dim}"
        end

        def skip_vector_collection(name, stream)
          stream.puts "  # vector collection #{name.inspect} is not dumped: NodeDB does not report which column is its"
          stream.puts "  # vector_field, and it does not have exactly one VECTOR column. Create it in db/seeds.rb or a setup task."
          stream.puts
        end

        # Names a reload keeps as written when the DDL sends them unquoted.
        UNQUOTED_NAME = /\A[a-z_][a-z0-9_$]*\z/

        # Server names and fields go into schema.rb through #inspect, comments
        # included, so none can break out of its line. The index type is
        # written as reported.
        def dump_indexes(table, stream)
          btree = @connection.indexes(table).to_h { |index| [index.name, index] }
          @connection.show_indexes(table).sort_by { |row| row["index_name"] }.each do |row|
            name, type, field = row.values_at("index_name", "type", "fields")
            label = "#{type} index #{name.inspect} on #{table.inspect} (#{field.inspect})"

            case type
            when "btree"
              index = btree.fetch(name)
              # create_collection sends the name bare, so a reload folds its case.
              if index.columns.is_a?(Array) && UNQUOTED_NAME.match?(table)
                stream.puts "  add_index #{table.inspect}, #{index_parts(index).join(", ")}"
              else
                stream.puts "  # #{"unique " if index.unique}#{label} is not dumped: add_index takes one plain column of a lower-case table."
              end
            when "fulltext"
              if [name, table, field].all? { |value| UNQUOTED_NAME.match?(value) }
                stream.puts "  create_fulltext_index #{name.inspect}, on: #{table.inspect}, column: #{field.inspect}"
              else
                stream.puts "  # #{label} is not dumped: create_fulltext_index takes one column and lower-case names."
              end
            when "vector"
              dump_vector_index(name, table, field, label, stream)
            else
              stream.puts "  # #{label} is not dumped."
            end
          end
        end

        # What create_vector_index leaves to the server.
        VECTOR_INDEX_DEFAULTS = {"index_type" => "hnsw", "hnsw_m" => "16", "hnsw_ef_construction" => "200"}.freeze

        def dump_vector_index(name, table, field, label, stream)
          plain = [name, table, field].all? { |value| UNQUOTED_NAME.match?(value) }
          status = plain ? vector_index_status(table, field) : {}
          dim = status["dimensions"]&.to_i || "..."
          # The server reports `innerproduct` and accepts `inner_product`.
          metric = status["metric"]&.sub(/\Ainnerproduct\z/i, "inner_product")&.inspect || "..."
          call = "create_vector_index #{name.inspect}, on: #{table.inspect}, column: #{field.inspect}, dim: #{dim}, metric: #{metric}"
          set = status.slice(*VECTOR_INDEX_DEFAULTS.keys).to_a - VECTOR_INDEX_DEFAULTS.to_a
          return stream.puts("  #{call}") if status.any? && set.empty?

          reason = if !plain
            "create_vector_index takes one column and lower-case names. After a schema load, run"
          elsif status.empty?
            "NodeDB reports its metric only when it holds a vector. After a schema load, run"
          else
            "create_vector_index cannot set #{set.map { |key, value| "#{key} #{value.inspect}" }.join(", ")}. " \
              "To take the server defaults, run after a schema load"
          end
          stream.puts "  # #{label} is not dumped: #{reason}:"
          stream.puts "  #   #{call}"
        end

        # The server raises for an index that holds no vector yet.
        def vector_index_status(table, field)
          probe { @connection.execute_nodedb("SHOW VECTOR INDEX status ON #{table}.#{field}") }
            .to_h { |row| row.values_at("property", "value") }
        rescue ActiveRecord::QueryAborted
          raise
        rescue ActiveRecord::StatementInvalid
          {}
        end

        # DESCRIBE gives an array's dims (`INT64 DIM [0..9]`), attrs and
        # `__tile_extents`. It does not give the cell order, tile order,
        # GEOREF, attr metadata or WITH options, so the reload takes the
        # server defaults for those (HILBERT for both orders).
        def dump_array(name, rows, stream)
          dims, attrs = rows.reject { |r| r["field"].start_with?("__") }
            .partition { |r| r["type"].include?(" DIM ") }
          # Every server value goes into schema.rb as a Ruby literal: a key
          # through Symbol#inspect (`x:` or `"odd name":`), extents as integers.
          key = ->(r) { "#{r["field"].to_sym.inspect.delete_prefix(":")}:" }
          extents = rows.find { |r| r["field"] == "__tile_extents" }.fetch("type")
            .split(",").map { |n| Integer(n.strip, 10) }
          dim_list = dims.map { |r| "#{key.call(r)} #{r["type"].sub(" DIM ", " ").inspect}" }
          attr_list = attrs.map do |r|
            type = (r["nullable"] == "false") ? "#{r["type"]} NOT NULL" : r["type"]
            "#{key.call(r)} #{type.inspect}"
          end

          stream.puts "  # Cell order, tile order, GEOREF and WITH options are not in DESCRIBE: the server defaults apply."
          stream.puts "  create_array #{name.inspect},"
          stream.puts "    dims: {#{dim_list.join(", ")}},"
          stream.puts "    attrs: {#{attr_list.join(", ")}},"
          stream.puts "    tile_extents: #{extents.inspect}"
          stream.puts
        end

        # DESCRIBE exposes no bitemporal marker on current upstream, so
        # probe with the cheapest history read: it succeeds (0 rows) on a
        # bitemporal collection and errors "requires a bitemporal
        # collection" otherwise. Any error means "don't emit the flag".
        def bitemporal?(name)
          probe { @connection.execute("SELECT 1 FROM #{name} FOR SYSTEM_TIME AS OF 1 LIMIT 1") }
          true
        rescue ActiveRecord::StatementInvalid
          false
        end

        # Over pgwire the plan has a "Task 1: " prefix.
        CRDT_PLAN = /\A(?:Task \d+: )?Crdt\(/

        # No catalog reports the CRDT option. The plan of a write starts with its
        # engine, so plan a DELETE that matches no row. Any error means "don't
        # emit the option": EXPLAIN needs write permission on the collection.
        def crdt?(name, rows)
          return false unless rows.any? { |r| r["field"] == "__storage" && r["type"].start_with?("document_") }

          key = rows.find { |r| %w[t true].include?(r["primary_key"].to_s) }
          return false unless key

          sql = "EXPLAIN DELETE FROM #{@connection.quote_table_name(name)} " \
            "WHERE #{@connection.quote_column_name(key["field"])} = NULL"
          plan = probe { @connection.execute(sql).to_a }.first
          CRDT_PLAN.match?(plan.values.first)
        rescue ActiveRecord::QueryAborted
          raise
        rescue ActiveRecord::StatementInvalid
          false
        end

        SERIAL_TYPES = {"BIGINT" => "bigserial", "INT" => "serial"}.freeze

        # DESCRIBE types a serial column by the sequence the server made
        # for it: `BIGINT DEFAULT nextval('<table>_<column>_seq')`. A reload
        # into a database without that sequence makes the collection. Every
        # INSERT then fails. Dump the column as `bigserial` or `serial` again.
        # The server then makes the sequence. Only the end of the type or a
        # constraint can follow the default: an expression stays as typed.
        def serial_type(table, field, type)
          seq = Regexp.escape("#{table}_#{field}_seq")
          tail = /(?=\z|\s+(?i:NOT\s+NULL|NULL|PRIMARY\s+KEY)\b)/
          type.sub(/\A(BIGINT|INT) DEFAULT nextval\('#{seq}'\)#{tail}/) { SERIAL_TYPES.fetch($1) }
        end

        def detect_engine(rows)
          storage = rows.find { |r| r["field"] == "__storage" }&.fetch("type")
          # Schemaless is the default, so a reload needs no engine clause.
          storage unless storage == "document_schemaless"
        end

        def extract_user_columns(rows)
          # Drop:
          #  - the synthetic `id TEXT (false)` row (NodeDB internal — DESCRIBE
          #    types it plain TEXT; a reloaded collection must NOT redeclare it,
          #    and the synthetic id rejects inserts anyway)
          #  - any `__*` markers (__storage, __collection_type, __kv_key)
          #  - the synthetic `document JSON` row of a schemaless collection
          #
          # Keep a declared `id` row. DESCRIBE types the synthetic row
          # exactly `TEXT`, NOT NULL. It adds that row only when no `id` is
          # declared. A declared `id` keeps its DDL text until ALTER COLUMN
          # TYPE replaces it: "TEXT PRIMARY KEY", "... primary key" for the
          # default `create_table` key, "INT NOT NULL" for a non-key column.
          # Dropping it dumps a collection whose reload has no `id`. Every
          # INSERT naming `id` then fails with "unknown field 'id' not
          # present in strict schema".
          #
          # Strict, KV and timeseries collections get no synthetic id, so
          # their `id` row is always declared, even when it reads `TEXT`.
          declared_only = rows.any? { |r| r["field"] == "__storage" && %w[document_strict kv timeseries].include?(r["type"]) }
          schemaless = rows.any? { |r| r["field"] == "__storage" && r["type"] == "document_schemaless" }
          rows.filter_map do |row|
            field = row["field"].to_s
            type = row["type"].to_s
            next if field.start_with?("__")
            next if schemaless && field == "document" && type == "JSON"
            next if field == "id" && !declared_only && row["nullable"] == "false" && type == "TEXT"
            [field, type]
          end
        end
      end
    end
  end
end
