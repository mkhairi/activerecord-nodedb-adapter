module ActiveRecord
  module ConnectionAdapters
    module Nodedb
      module SchemaStatements
        # CREATE COLLECTION — NodeDB's analogue to CREATE TABLE.
        # engine: :document (default), :timeseries, :kv, :columnar,
        #         :spatial, :document_strict.
        # NodeDB has no `fts` engine: use create_fts for a collection
        # + fulltext index.
        #
        # `bitemporal: true` adds NodeDB's `bitemporal=true` option to
        # the WITH clause. The collection then tracks valid-time
        # and system-time intervals; query the live version with the
        # default SELECT or a historical view with
        # `SELECT ... AS OF SYSTEM TIME <ms>`. Bitemporal SELECTs project
        # real columns on both transports (plain reads compose with AR
        # Relations; AS OF history scans come back as hashes).
        #
        # `if_not_exists: true` leaves an existing collection as it is.
        #
        # `engine_options:` adds engine settings to the WITH clause. NodeDB
        # raises for a key that it does not know. Builds before `65122e5b6`,
        # released 0.7.2 included, ignore it.
        #
        # `id: false` does nothing. Any other option raises ArgumentError.
        #
        # Example:
        #   create_collection :articles do |t|
        #     t.text :title
        #     t.vector :embedding, dim: 384
        #     t.timestamps
        #   end
        #
        #   create_collection :orders, engine: :document_strict, bitemporal: true do |t|
        #     t.text :sku, primary_key: true
        #     t.numeric :total
        #   end
        def create_collection(collection_name, engine: nil, engine_options: {}, bitemporal: false, if_not_exists: false, **options, &block)
          check_collection_options!(options)
          td = create_table_definition(collection_name.to_s)
          td.instance_variable_set(:@engine, engine)
          block&.call(td)

          col_strings = td.columns.map { |c| schema_creation.accept(c) }
          sql = NodeDB::SQL::Collection.create(
            "#{"IF NOT EXISTS " if if_not_exists}#{collection_name}",
            engine: engine,
            columns: col_strings,
            engine_options: engine_options,
            flags: bitemporal ? [:bitemporal] : []
          )
          execute_nodedb(sql)
        end

        # Engine-typed shorthands. Each builds a `WITH (engine='<engine>')`
        # collection through `create_collection` so the same block-form column
        # DSL works (`t.text :name`, etc).
        #
        # Pattern lifted from timescaledb-ruby's `create_hypertable` and
        # clickhouse-activerecord's per-engine helpers.
        def create_timeseries(name, **options, &block)
          create_collection(name, engine: :timeseries, **options, &block)
        end

        def create_kv(name, **options, &block)
          create_collection(name, engine: :kv, **options, &block)
        end

        def create_columnar(name, **options, &block)
          create_collection(name, engine: :columnar, **options, &block)
        end

        def create_spatial(name, **options, &block)
          create_collection(name, engine: :spatial, **options, &block)
        end

        def create_document_strict(name, **options, &block)
          create_collection(name, engine: :document_strict, **options, &block)
        end

        # Full-text search. NodeDB removed the `fts` engine; FTS is a
        # document_strict collection plus a CREATE FULLTEXT INDEX per
        # searchable column.
        #
        #   create_fts :posts, fulltext: [:body] do |t|
        #     t.column :id, "TEXT PRIMARY KEY"
        #     t.text :title
        #     t.text :body
        #   end
        #
        # Emits the collection, then one fulltext index per `fulltext:`
        # column named "<collection>_<column>_ft".
        def create_fts(name, fulltext:, **options, &block)
          create_collection(name, engine: :document_strict, **options, &block)
          Array(fulltext).each do |col|
            index = "#{name}_#{col}_ft"
            next if options[:if_not_exists] && index_name_exists?(name, index)

            create_fulltext_index(index, on: name, column: col)
          end
        end

        def create_fulltext_index(index_name, on:, column:)
          execute_nodedb(
            NodeDB::SQL::FTS.create_index(
              name: index_name.to_s, collection: on.to_s, column: column.to_s
            )
          )
        end

        # The generic DROP INDEX removes a fulltext index. Dropping the parent
        # collection removes its indexes too.
        def drop_fulltext_index(index_name)
          execute_nodedb("DROP INDEX IF EXISTS #{index_name}")
        end

        # CREATE VECTOR INDEX on a collection column.
        #
        # Example:
        #   create_vector_index :idx_articles_emb, on: :articles,
        #     column: :embedding, metric: :cosine, dim: 384
        def create_vector_index(index_name, on:, column:, dim:, metric: :cosine)
          sql = "CREATE VECTOR INDEX #{index_name} " \
                "ON #{on} (#{column}) " \
                "METRIC #{metric.to_s.upcase} DIM #{dim.to_i}"
          execute_nodedb(sql)
        end

        # Drop a vector index. Mirror of create_vector_index.
        def drop_vector_index(index_name)
          execute_nodedb("DROP VECTOR INDEX IF EXISTS #{index_name}")
        end

        # CREATE ARRAY: an ND array of cells addressed by coordinates. Each
        # `dims:` value is an integer Range, written as `INT64 [lo..hi]`, or
        # the type and bounds as a String (`"FLOAT64 [0.0..1.0]"`). Each
        # `attrs:` value is a type: a Symbol is upcased, a String is sent
        # as written (`"STRING NOT NULL"`). The server defaults
        # `cell_order:` and `tile_order:` to HILBERT.
        #
        #   create_array :elevation,
        #     dims: { lon: 0..99, lat: 0..99 },
        #     attrs: { height: :float64, label: :string },
        #     tile_extents: [10, 10]
        def create_array(name, dims:, attrs:, tile_extents:, cell_order: nil, tile_order: nil)
          dim_sql = dims.map do |dim, spec|
            spec.is_a?(Range) ? "#{dim} INT64 [#{Integer(spec.min)}..#{Integer(spec.max)}]" : "#{dim} #{spec}"
          end
          attr_sql = attrs.map { |attr, type| "#{attr} #{type.is_a?(Symbol) ? type.to_s.upcase : type}" }
          sql = "CREATE ARRAY #{name} DIMS (#{dim_sql.join(", ")}) ATTRS (#{attr_sql.join(", ")}) " \
                 "TILE_EXTENTS (#{Array(tile_extents).map { |n| Integer(n) }.join(", ")})"
          sql << " CELL_ORDER #{cell_order.to_s.upcase}" if cell_order
          sql << " TILE_ORDER #{tile_order.to_s.upcase}" if tile_order
          execute_nodedb(sql)
        end

        # DROP COLLECTION leaves an array in place. The server has no PURGE
        # form of DROP ARRAY.
        def drop_array(name, if_exists: false)
          execute_nodedb("DROP ARRAY #{"IF EXISTS " if if_exists}#{name}")
        end

        def drop_collection(collection_name, if_exists: false)
          sql = if if_exists
            NodeDB::SQL::Collection.drop_if_exists(collection_name.to_s)
          else
            NodeDB::SQL::Collection.drop(collection_name.to_s)
          end
          execute_nodedb(sql)
        end

        # DROP INDEX takes a bare name in its own letter case, and no quotes.
        PLAIN_INDEX_NAME = /\A[A-Za-z_][A-Za-z0-9_$]*\z/

        # Every index of every type, as SHOW INDEXES reports it. A missing
        # collection has none.
        def show_indexes(table_name) # :nodoc:
          select_all("SHOW INDEXES ON #{quote_table_name(table_name)}", "SCHEMA").to_a
        end

        def index_name_exists?(table_name, index_name)
          show_indexes(table_name).any? { |row| row["index_name"] == index_name.to_s }
        end

        def remove_index(table_name, column_name = nil, **options)
          if options[:if_exists]
            # A name alone can belong to a fulltext or vector index, which
            # `indexes` does not list.
            by_name = column_name.nil? && options[:column].nil? && options[:name]
            return unless by_name ? index_name_exists?(table_name, options[:name]) : index_exists?(table_name, column_name, **options)
          end

          name = index_name_for_remove(table_name.to_s, column_name, options.except(:if_exists)).to_s
          # `DROP INDEX if` is a syntax error that does not name the index.
          if !PLAIN_INDEX_NAME.match?(name) || name.casecmp?("if")
            raise ArgumentError, "NodeDB cannot drop index #{name.inspect} on #{table_name}: " \
              "DROP INDEX takes only a plain unquoted name"
          end

          execute_nodedb("DROP INDEX #{name}")
        end

        # CREATE RLS POLICY: the server shows and changes only the rows that
        # match `using:`. A superuser login bypasses policies.
        #
        # `using:` is SQL and goes to the server as written. Pass developer
        # input only. `for:` is :read, :write or :all. A `restrictive: true`
        # policy must pass in addition to the permissive ones.
        #
        #   create_rls_policy "own rows", on: :notes, using: "owner = $auth.username"
        def create_rls_policy(name, on:, using:, for: :all, restrictive: false, if_not_exists: false)
          operation = binding.local_variable_get(:for)
          unless %i[read write all].include?(operation)
            raise ArgumentError, "create_rls_policy for: must be :read, :write or :all, not #{operation.inspect}"
          end
          raise ArgumentError, "create_rls_policy using: must not be blank" if using.blank?

          execute_nodedb("CREATE RLS POLICY #{"IF NOT EXISTS " if if_not_exists}" \
            "#{quote_column_name(name)} ON #{quote_table_name(on)} " \
            "FOR #{operation.upcase} USING (#{using})#{" RESTRICTIVE" if restrictive}")
        end

        # `using:`, `for:`, `restrictive:` and `if_not_exists:` do nothing here.
        # A rollback needs the first three to create the policy again.
        def drop_rls_policy(name, on:, using: nil, for: nil, restrictive: nil, if_exists: false, if_not_exists: nil)
          execute_nodedb("DROP RLS POLICY #{"IF EXISTS " if if_exists}" \
            "#{quote_column_name(name)} ON #{quote_table_name(on)}")
        end

        # List all collections in the current database.
        def collections
          execute_nodedb(NodeDB::SQL::Collection.show).map { |r| r["name"] }
        end

        private

        def check_collection_options!(options)
          unknown = options.reject { |key, value| key == :id && value == false }
          return if unknown.empty?

          given = unknown.map { |key, value| "#{key}: #{value.inspect}" }.join(", ")
          raise ArgumentError, "unknown collection option #{given}. " \
            "Valid options: engine:, engine_options:, bitemporal:, if_not_exists:, id: false. " \
            "Engine settings go in engine_options:, as in engine_options: {vector_field: \"embedding\", dim: 3}"
        end
      end
    end
  end
end
