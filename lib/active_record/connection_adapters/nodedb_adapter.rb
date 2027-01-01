require "active_record/connection_adapters/postgresql_adapter"
require "nodedb"
require_relative "nodedb/column"
require_relative "nodedb/arel_visitor"
require_relative "nodedb/database_statements"
require_relative "nodedb/schema_statements"
require_relative "nodedb/schema_creation"
require_relative "nodedb/table_definition"
require_relative "nodedb/schema_dumper"
require_relative "nodedb/command_recorder"
require_relative "nodedb/schema_migration"
require_relative "nodedb/internal_metadata"
require_relative "nodedb/connection_pool_patch"
require_relative "nodedb/native_pg_compat"
require_relative "nodedb/session_settings"
require_relative "nodedb/advisory_locks"
require_relative "nodedb/type/vector"
require_relative "nodedb/type/sparse_vector"
require_relative "nodedb/type/geometry"
require_relative "nodedb/type/json"
require_relative "nodedb/row_scope"
require_relative "nodedb/vector"
require_relative "nodedb/graph"
require_relative "nodedb/timeseries"
require_relative "nodedb/bitemporal"
require_relative "nodedb/spatial"
require_relative "nodedb/kv"
require_relative "nodedb/full_text_search"
require_relative "nodedb/search_score"
require_relative "nodedb/sparse_vector"
require_relative "nodedb/hybrid_search"

module ActiveRecord
  module ConnectionAdapters
    class NodedbAdapter < PostgreSQLAdapter
      ADAPTER_NAME = "NodeDB"

      include Nodedb::DatabaseStatements
      include Nodedb::SchemaStatements
      include Nodedb::SessionSettings
      include Nodedb::AdvisoryLocks

      # NodeDB version string reported by SELECT version()
      NODEDB_VERSION_RE = /NodeDB\s+([\d.]+)/i

      PGWIRE_PORT = 6432

      # libpq's own default is 5432, so a config without `port:` sent the
      # login to a local PostgreSQL. PGPORT, PGSERVICE and `service:` still
      # apply. libpq reads an empty port as 5432, so empty counts as unset.
      def initialize(...)
        super
        @connection_parameters.delete(:port) if @connection_parameters[:port].to_s.empty?
        return if @connection_parameters[:service] || %w[PGPORT PGSERVICE].any? { |k| !ENV[k].to_s.empty? }

        @connection_parameters[:port] ||=
          native_transport? ? NodeDB::Native::Connection::DEFAULT_PORT : PGWIRE_PORT
      end

      # psql has the same 5432 default. A configured port overrides this.
      def self.dbconsole(config, options = {})
        ENV["PGPORT"] = PGWIRE_PORT.to_s if ENV["PGPORT"].to_s.empty?
        super
      end

      def adapter_name
        ADAPTER_NAME
      end

      # Override: NodeDB uses CREATE COLLECTION, not CREATE TABLE, for
      # document/schemaless collections. Standard CREATE TABLE is still valid
      # for strict-schema tables.
      def create_table(table_name, **options, &block)
        if options[:engine]
          # Rails adds the two private options in a migration for Rails 7.0 or older.
          create_collection(table_name, **options.except(:_uses_legacy_table_name, :_skip_validate_options), &block)
        else
          super
        end
      end

      # Migration blocks get NodeDB column methods (t.vector, t.geometry).
      def create_table_definition(name, **options)
        Nodedb::TableDefinition.new(self, name, **options)
      end

      # NodeDB rejects PostgreSQL's `character varying`. It accepts
      # `varchar` and `varchar(n)`. `sparse_vector` is for `add_column` and
      # `t.column`.
      def self.native_database_types # :nodoc:
        @nodedb_native_database_types ||= super.merge(string: {name: "varchar"}, sparse_vector: {name: "SPARSEVECTOR"})
      end

      # Timestamp types whose precision suffix NodeDB rejects.
      PRECISION_LESS_TYPES = %w[datetime timestamp timestamptz].freeze

      # NodeDB rejects a precision suffix such as `timestamp(6)`. Rails
      # gives every datetime column precision 6, so leave the suffix off.
      # NodeDB keeps microseconds without it.
      def type_to_sql(type, precision: nil, **options) # :nodoc:
        precision = nil if PRECISION_LESS_TYPES.include?(type.to_s)
        super
      end

      # Let Rails generators accept NodeDB column types
      # (GeneratedAttribute.valid_type? consults the adapter class).
      def self.valid_type?(type)
        type == :vector || type == :sparse_vector || type == :geometry || super
      end

      def valid_type?(type)
        type == :vector || type == :sparse_vector || type == :geometry || super
      end

      # NodeDB server version extracted from SELECT version().
      def nodedb_version
        @nodedb_version ||= begin
          v = query_value("SHOW server_version")
          NODEDB_VERSION_RE.match(v.to_s)&.[](1) || "unknown"
        end
      end

      # True when DESCRIBE reports schemaless document storage, false for
      # every other engine. A DESCRIBE error raises.
      def schemaless_collection?(table_name)
        query(describe_sql(table_name), "SCHEMA").any? do |row|
          row[0].to_s == "__storage" && row[1].to_s == "document_schemaless"
        end
      end

      # True when DESCRIBE reports KV storage.
      def kv_collection?(table_name)
        collection_storage(table_name) == "kv"
      end

      # True when DESCRIBE reports the vector engine, nil when it names none.
      def vector_collection?(table_name)
        collection_storage(table_name)&.==("vector")
      end

      # NodeDB rejects RETURNING inside an explicit transaction on the
      # storages in NO_RETURNING_IN_TRANSACTION. There, leave off a RETURNING
      # of the primary key, default or explicit. The call returns no rows.
      # Any other list reaches NodeDB.
      def build_insert_sql(insert)
        insert_all = insert.send(:insert_all)
        key_returning = transaction_open? && insert_all.returning &&
          Array(insert_all.returning).map(&:to_s) == insert_all.primary_keys
        storage = collection_storage(insert.model.table_name) if key_returning

        sql = super
        return sql unless key_returning && NO_RETURNING_IN_TRANSACTION.include?(storage)

        sql.delete_suffix(" RETURNING #{insert.returning}")
      end

      # pgwire runs prepared statements. The native shim has no `prepare`,
      # so native connections default to the simple protocol. An explicit
      # `prepared_statements:` in the database config still wins.
      private def default_prepared_statements
        !native_transport?
      end

      # NodeDB doesn't answer `SHOW max_identifier_length` on any
      # transport — pgwire errors with "unrecognized configuration
      # parameter", which crashes AR's grouped calculations
      # (group(:x).sum(:y) calls this to build column aliases). Use
      # PostgreSQL's default.
      def max_identifier_length
        63
      end

      def supports_extensions?
        false
      end

      # Advisory locks (migrator contract + with_advisory_lock block API)
      # live in Nodedb::AdvisoryLocks.

      # NodeDB returns standard information_schema views over pgwire;
      # fall back gracefully for schema introspection.
      def schema_creation
        Nodedb::SchemaCreation.new(self)
      end

      # Dump db/schema.rb using the NodeDB-aware dumper that emits engine
      # helpers (create_document_strict, create_timeseries, …) instead of
      # AR's standard create_table.
      def create_schema_dumper(options)
        Nodedb::SchemaDumper.new(self, options)
      end

      # PostgreSQL's fixed OIDs for the base types NodeDB returns. AR normally
      # learns these from pg_type in load_additional_types, which is a no-op
      # here, so without them every attribute casts as a plain String.
      BASE_TYPE_OIDS = {
        16 => "bool", 17 => "bytea", 20 => "int8", 21 => "int2", 23 => "int4",
        25 => "text", 114 => "json", 700 => "float4", 701 => "float8",
        1043 => "varchar", 1082 => "date", 1083 => "time", 1114 => "timestamp",
        1184 => "timestamptz", 1700 => "numeric", 2950 => "uuid", 3802 => "jsonb"
      }.freeze

      # NodeDB types with no PostgreSQL OID. column_definitions tags VECTOR
      # and GEOMETRY columns with these keys so reflection reaches the NodeDB
      # casters. Negative, so no OID the server sends can collide.
      VECTOR_OID = -1001
      GEOMETRY_OID = -1002

      # PostgreSQL's float8[] type, for a vector bound as a parameter.
      FLOAT8_ARRAY_OID = 1022

      # PostgreSQL's float4[] type. NodeDB `38d9d9f91` and newer give it to a
      # VECTOR column in a result.
      FLOAT4_ARRAY_OID = 1021

      # The type each bound Ruby value is sent with over pgwire. NodeDB reads an
      # untyped parameter as text. Without a type, a schemaless field stores 5 as
      # '5', and a filter on a stored number finds no row.
      PARAMETER_ENCODERS = {
        Integer => PG::TextEncoder::Integer.new(oid: 20),
        Float => PG::TextEncoder::Float.new(oid: 701),
        BigDecimal => PG::TextEncoder::Numeric.new(oid: 1700),
        TrueClass => PG::TextEncoder::Boolean.new(oid: 16),
        FalseClass => PG::TextEncoder::Boolean.new(oid: 16)
      }.each_value(&:freeze).freeze

      # The DEFAULT expression in a DESCRIBE type. A quoted string can hold
      # any word, so the constraint that ends the clause must close the type.
      # An escaped '' reads as two adjacent strings, which keeps the match linear.
      DESCRIBE_DEFAULT = /\sDEFAULT\s+((?:'[^']*'|[^'])+?)(?=\s+(?:NOT\s+NULL|NULL|PRIMARY\s+KEY)\s*\z|\s*\z)/i

      # DESCRIBE `__storage` types whose writes reject RETURNING inside an
      # explicit transaction. Document collections accept it there.
      NO_RETURNING_IN_TRANSACTION = %w[kv columnar spatial timeseries vector].freeze

      # Register NodeDB-specific Ruby type casters at connection bootstrap.
      # Pattern lifted from activerecord-postgis-adapter / clickhouse-activerecord:
      # extend the AR type registry so #cast / #serialize / #deserialize behave
      # for engine-specific columns (vector, geometry, json, uuid).
      #
      # NodeDB pgwire mostly returns strings; these casters convert them into
      # idiomatic Ruby on read and serialise Ruby into NodeDB literals on write.
      def initialize_type_map(m = type_map)
        super
        m.register_type(VECTOR_OID) { |_oid, _fmod, sql_type| Nodedb::Type::Vector.new(sql_type: sql_type) }
        m.register_type(FLOAT4_ARRAY_OID, Nodedb::Type::Vector.new)
        m.register_type(GEOMETRY_OID) { |_oid, _fmod, sql_type| Nodedb::Type::Geometry.new(sql_type: sql_type) }
        m.register_type("json") { Nodedb::Type::Json.new }
        m.register_type("jsonb") { Nodedb::Type::Json.new }
        # Native returns the stored bytes, and PostgreSQL's unescape corrupts
        # values that hold a backslash.
        m.register_type("bytea", ActiveModel::Type::Binary.new) if native_transport?
        BASE_TYPE_OIDS.each { |oid, name| m.alias_type(oid, name) }
      end

      # NodeDB reads X'...' as bytes, over pgwire and native alike. Builds before
      # 6dc90172e stored the text of an inline '\x...' literal.
      def quoted_binary(value) # :nodoc:
        "X'#{value.to_s.unpack1("H*")}'"
      end

      # Quote NodeDB-friendly literals for engine-specific Ruby values.
      # Pattern lifted from activerecord-postgis-adapter / clickhouse-activerecord:
      # short-circuit AR's quote() for types pgwire can't auto-quote.
      #
      #   quote([0.1, 0.2, 0.3])     # => "'[0.1, 0.2, 0.3]'"   (vector literal)
      #   quote({ "k" => 1 })        # => "'{\"k\":1}'"         (JSON literal)
      #
      # A VECTOR column value is a Vector::Data. The vector engine rejects
      # a string there, so it goes inline as an ARRAY literal.
      def quote(value)
        case value
        when Nodedb::Type::Vector::Data
          "ARRAY[" + value.values.join(", ") + "]"
        when Array
          if value.all? { |v| v.is_a?(Numeric) }
            "'[" + value.join(", ") + "]'"
          else
            super
          end
        when Hash
          "'" + value.to_json.gsub("'", "''") + "'"
        else
          super
        end
      end

      # create! and update! bind their values. NodeDB types an untyped
      # parameter as text, which the vector engine rejects. Send a vector as
      # a float8[] parameter. The native shim takes no typed parameter, so a
      # native bind sends the text form.
      #
      # A BigDecimal stays a BigDecimal over pgwire, so PARAMETER_ENCODERS
      # types it. AR turns it into a String. An Integer that does not fit int8
      # goes as text, without a type.
      def type_cast(value)
        return value.to_s if value.is_a?(Integer) && value.bit_length > 63 && !native_transport?
        return value if value.is_a?(BigDecimal) && !native_transport?
        return super unless value.is_a?(Nodedb::Type::Vector::Data)
        return value.to_s if native_transport?

        {value: "{" + value.values.join(",") + "}", type: FLOAT8_ARRAY_OID, format: 0}
      end

      # Types the parameters of `exec_params`.
      private def add_pg_encoders
        map = PG::TypeMapByClass.new
        PARAMETER_ENCODERS.each { |klass, encoder| map[klass] = encoder }
        @raw_connection.type_map_for_queries = map
      end

      # A prepared statement takes its parameter types when it is prepared, and
      # AR passes none. The types are part of the key, because one SQL text can
      # carry an Integer in one call and a String in the next.
      private def prepare_statement(sql, binds, conn)
        @parameter_oids = type_casted_binds(binds).to_a.map do |value|
          value.is_a?(Hash) ? value.fetch(:type, 0) : PARAMETER_ENCODERS[value.class]&.oid || 0
        end
        key = sql_key(sql)
        return @statements[key] if @statements.key?(key)

        name = @statements.next_key
        begin
          conn.prepare(name, sql, @parameter_oids)
        rescue => e
          raise translate_exception_class(e, sql, binds)
        end
        conn.get_last_result
        @statements[key] = name
      end

      # AR also deletes a stale statement by this key, right after it ran.
      private def sql_key(sql)
        "#{super}-#{@parameter_oids&.join(",")}"
      end

      # Shared internals: run a SHOW command and return Array<Hash>.
      # NodeDB's SHOW commands emit a standard "SELECT N" command tag so
      # libpq is happy; no stderr noise filter needed. Both transports
      # route SHOW through the DDL router upstream, so no native
      # fail-soft is needed.
      def show_command(sql)
        select_all(sql).to_a
      end
      private :show_command

      # Persistent O(1) graph-stats counters (`SHOW GRAPH STATS`). When `collection` is nil, aggregates across
      # every graph collection in the tenant. Pass a pre-quoted string
      # literal as `collection` to scope to one (`connection.quote(name)`).
      def graph_stats(collection: nil, verbose: false, as_of: nil)
        sql = NodeDB::SQL::Graph.stats(collection: collection, verbose: verbose, as_of: as_of)
        rows = NodeDB::Graph.silence_libpq_noise { select_all(sql) }
        rows.to_a
      end

      # NodeDB operational SHOW commands. Pass-through helpers that
      # return Array<Hash>. See the upstream docs for column semantics;
      # the adapter doesn't synthesise or rename columns.
      #
      #   SHOW ROLES   — defined roles (name, tenant_id, parent, created_at)
      #   SHOW STATS   — high-level server counters
      #   SHOW METRICS — extended counters (Prometheus-style)
      #   SHOW MEMORY  — per-engine memory budget snapshot
      def show_roles
        show_command("SHOW ROLES")
      end

      def show_stats
        show_command("SHOW STATS")
      end

      def show_metrics
        show_command("SHOW METRICS")
      end

      def show_memory
        show_command("SHOW MEMORY")
      end

      # SHOW TENANT <id|name> — single tenant snapshot. Returns Hash row or nil.
      # Pass an Integer for id lookup, or a String for name lookup. NodeDB
      # v0.3.0 only resolves the default tenant via its numeric id (0); name
      # lookups for the default tenant currently return "not found".
      #
      # NodeDB parses the name as a bare identifier — single-quoted SQL
      # literals are not stripped and become part of the looked-up name.
      # To keep the interpolation safe, String names must match a strict
      # identifier pattern; non-matching input raises ArgumentError.
      def show_tenant(id_or_name)
        ref =
          if id_or_name.is_a?(Integer)
            id_or_name.to_s
          else
            validate_tenant_identifier!(id_or_name.to_s)
          end
        show_command("SHOW TENANT #{ref}").first
      end

      # SHOW TENANTS lists every tenant: call with no argument, or with :all.
      # With a name, SHOW TENANTS WITH NAME returns the tenants of that name,
      # ignoring case, and raises StatementInvalid when there is none. Pass the
      # String "all" to look up a tenant named all.
      # NodeDB takes the name as a bare identifier (no SQL string quoting),
      # so the name must match a strict identifier pattern; non-matching
      # input raises ArgumentError.
      # A nil or blank name raises: a missing name must not list every tenant.
      def show_tenants(name = :all)
        return show_command("SHOW TENANTS") if name == :all

        show_command("SHOW TENANTS WITH NAME #{validate_tenant_identifier!(name.to_s)}")
      end

      # Whitelist for tenant name / filter identifiers passed to SHOW TENANT
      # and SHOW TENANTS WITH NAME. NodeDB consumes these as bare keywords,
      # so any user-supplied value is interpolated literally — restrict to
      # ASCII alnum plus `_` and `-`, leading char alnum or `_`.
      TENANT_IDENTIFIER_RE = /\A[A-Za-z0-9_][A-Za-z0-9_-]*\z/

      def validate_tenant_identifier!(name)
        return name if TENANT_IDENTIFIER_RE.match?(name)

        raise ArgumentError,
          "tenant identifier #{name.inspect} contains characters outside " \
          "the safe set [A-Za-z0-9_-] (leading char must be alnum or _)"
      end
      private :validate_tenant_identifier!

      # SET TENANT = '<name>' | <id> | DEFAULT — superuser-only.
      # Pass nil / :default / "default" for DEFAULT, an Integer for id, or
      # any other String for name. Returns nil; raises StatementInvalid on
      # an unknown tenant or insufficient privilege.
      def set_tenant(value)
        sql =
          case value
          when nil, :default, "default" then "SET TENANT = DEFAULT"
          when Integer then "SET TENANT = #{value}"
          else "SET TENANT = #{quote(value.to_s)}"
          end
        execute(sql)
        nil
      end

      # AR's data-source existence check queries pg_class, and the native
      # protocol answers only flat reads of it. Probe with NodeDB's
      # DESCRIBE instead (cheap; errors when the collection is absent).
      def data_source_exists?(name)
        return super unless native_transport?
        return false if name.blank?

        # A missing name is an error, which aborts an open transaction. A nested
        # transaction limits it to this query. Rails sends a savepoint, or
        # ROLLBACK AND CHAIN when the transaction has no statement yet.
        describe = proc { query(describe_sql(name), "SCHEMA") }
        transaction_open? ? transaction(requires_new: true, &describe) : describe.call
        true
      rescue ActiveRecord::NoDatabaseError
        raise
      rescue ActiveRecord::StatementInvalid
        false
      end
      alias_method :table_exists?, :data_source_exists?

      # NodeDB's pg_* catalogs run through a virtual-catalog vquery
      # evaluator (upstream commit 2330063a, post-v0.2.1) that does not
      # support the expression shapes AR's schema reflection emits
      # (joins, ANY(current_schemas(false)), ::regclass casts). Native
      # protocol answers flat reads such as pg_class by relname. On every transport,
      # provide NodeDB-native equivalents (DESCRIBE / SHOW COLLECTIONS)
      # or safe empties. Model attribute casting still works via the
      # overridden column_definitions. The primary key is `id` when the
      # collection has one. Otherwise it is the column DESCRIBE flags as
      # primary_key, or the model's explicit self.primary_key.
      def tables
        collections
      end
      alias_method :data_sources, :tables

      def primary_keys(table_name)
        rows = query(describe_sql(table_name), "SCHEMA")
        return ["id"] if rows.any? { |row| row[0].to_s == "id" }

        # A KV collection has no `id`. DESCRIBE flags its key column in the
        # fourth field, and insert_all / upsert_all need it as the conflict
        # target.
        rows.select { |row| %w[t true].include?(row[3].to_s) }.map { |row| row[0].to_s }
      end

      # NodeDB numbers a bigserial key from a sequence, but pg_class does not
      # list it. NodeDB also has no three-argument setval(), which
      # reset_pk_sequence! sends. With nil, reset_pk_sequence! does nothing.
      def pk_and_sequence_for(_table)
        nil
      end

      # The btree indexes. NodeDB reports no WHERE predicate and no collation.
      def indexes(table_name)
        rows = show_indexes(table_name).select { |row| row["type"] == "btree" }
        return [] if rows.empty?

        unique = unique_index_names(table_name, rows.map { |row| row["index_name"] })
        rows.map do |row|
          # A field that is not one plain column, such as `$.a.b`, stays as
          # reported: a String is an expression to Rails.
          columns = row["fields"][/\A\$\.([^.\[\]]+)\z/, 1]
          IndexDefinition.new(table_name.to_s, row["index_name"], unique.include?(row["index_name"]),
            columns ? [columns] : row["fields"])
        end
      end

      def foreign_keys(table_name)
        []
      end

      def check_constraints(table_name)
        []
      end

      # AR's stock `assume_migrated_upto_version` hardcodes
      # `INSERT INTO schema_migrations (version) …`, bypassing the
      # workaround that stores the version in the NodeDB-mandatory
      # `id` column. `schema_migrations` is a strict collection with only
      # an `id` field, and NodeDB enforces that strict schema on
      # `document_strict` over BOTH transports — the `version` field is
      # rejected on pgwire and native alike. (It only surfaces on the
      # `db:schema:load` / `db:prepare` path: `bin/setup` already routes
      # through `create_version`.) Always route version inserts through
      # `SchemaMigration#create_version` (which writes `id`), skipping
      # ones already recorded.
      def assume_migrated_upto_version(version)
        version = version.to_i
        sm = pool.schema_migration
        present = sm.versions.map { |v| v.to_s }
        migration_versions = pool.migration_context.migrations.map(&:version)

        wanted = migration_versions.select { |v| v < version }
        wanted << version
        wanted.uniq.each do |v|
          s = v.to_s
          next if present.include?(s) || present.include?(v.to_i.to_s)

          sm.create_version(s)
        end
      end

      # True when this connection was configured with `transport: native`
      # (NodeDB binary protocol instead of pgwire/libpq).
      def native_transport?
        @config[:transport].to_s == "native"
      end

      private

      # NodeDB folds a bare name to lower case. A quoted name keeps its case.
      def describe_sql(table_name)
        NodeDB::SQL::Collection.describe(quote_table_name(table_name.to_s))
      end

      # Rails drops the quotes of the name in an INSERT, and describe_sql quotes
      # it again. NodeDB folds a bare name and not a quoted one, so fold a name
      # that the SQL wrote without quotes. The pattern is the one of Rails, so
      # both read the same name.
      def extract_table_ref_from_insert_sql(sql)
        ref = super
        return ref unless ref

        written = sql[/into\s("[-A-Za-z0-9_."\[\]\s]+"|[A-Za-z0-9_."\[\]]+)\s*/im, 1]
        written.include?('"') ? ref : ref.downcase
      end

      # pg_constraint lists the unique indexes. A superuser also sees those of
      # other tenants, so match the table's oid. pg_class lists a same-named
      # table of another tenant too, with nothing to tell the two apart: answer
      # only when all of them agree.
      def unique_index_names(table_name, names)
        relname = PostgreSQL::Utils.extract_schema_qualified_name(table_name.to_s).identifier
        oids = query("SELECT oid FROM pg_class WHERE relname = #{quote(relname)}", "SCHEMA")
          .map { |row| row[0].to_s }
        holders = query("SELECT conname, conrelid FROM pg_constraint WHERE contype = 'u'", "SCHEMA")
          .filter_map { |name, oid| name.to_s if oids.include?(oid.to_s) }

        names.select do |name|
          count = holders.count(name)
          next false if count == 0 && oids.any?
          next true if count == oids.size && oids.any?

          hint = if oids.size > 1
            "Connect as a user of one tenant."
          else
            "A table created in an open transaction is listed after COMMIT."
          end
          raise ActiveRecordError, "cannot tell whether index #{name.inspect} on #{table_name.inspect} " \
            "is unique: pg_class lists #{oids.size} tables of that name. #{hint}"
        end
      end

      # Reconnect must also go through the native shim, otherwise AR's
      # connect/reconnect path would PG.connect to the native port.
      def connect
        if native_transport?
          # AR keeps only libpq keywords in @connection_parameters.
          @raw_connection = Nodedb::NativePGCompat.connect(
            @connection_parameters.merge(read_timeout: @config[:read_timeout])
          )
        else
          super
        end
      rescue NodeDB::ConnectionError => ex
        raise no_database_error if ex.message.include?("selected database does not exist")

        raise ConnectionNotEstablished.new(ex.message, connection_pool: @pool)
      rescue NoDatabaseError
        raise no_database_error # Rails raises it without a pool.
      rescue ConnectionNotEstablished => ex
        # Rails names the database only when the config has `database:`, and not
        # for "postgres".
        raise no_database_error if ex.cause.is_a?(PG::Error) && MISSING_DATABASE.match?(ex.cause.message)

        raise ex.set_pool(@pool)
      end

      # The text is matched up to its end, because the message of a bad login
      # holds the user name.
      MISSING_DATABASE = /FATAL: +database '.*' does not exist\s*\z/
      private_constant :MISSING_DATABASE

      SOFT_DELETED_HINT = "This name was dropped, and the server still keeps its rows. " \
        "To get them back, run UNDROP COLLECTION <name>. The collection then exists, so do not create it again. " \
        "To delete them, create the name outside a transaction (disable_ddl_transaction! in a migration), " \
        "or run DROP COLLECTION <name> PURGE as an admin first."
      private_constant :SOFT_DELETED_HINT

      # NodeDB reports a unique violation at the COMMIT of a write to a CRDT
      # collection as a serialization failure. The text is matched from its
      # start, because a message can hold a value that the user chose.
      UNIQUE_VIOLATION_AT_COMMIT = Regexp.new(
        "\\A(?:ERROR: +|40001: transaction commit failed: )write refused without applying, retry: " \
        "the committed redo record failed part way through its install and every write of it was rolled back: " \
        'RejectedConstraint \{ constraint: "unique",'
      )
      private_constant :UNIQUE_VIOLATION_AT_COMMIT

      # On builds before `65122e5b6`, released 0.7.2 included, a pgwire connect
      # to a missing database succeeds, and the first statement gets the FATAL
      # error. DROP DATABASE on a missing name has the same SQLSTATE with
      # severity ERROR. There the connected database exists.
      def translate_exception(exception, message:, sql:, binds:)
        message = "#{message.chomp}\n#{SOFT_DELETED_HINT}" if message.include?("over soft-deleted collection")
        if unique_violation_at_commit?(exception)
          return RecordNotUnique.new(message, sql: sql, binds: binds, connection_pool: @pool)
        end
        return super unless exception.is_a?(PG::InvalidCatalogName)
        return super unless exception.result&.error_field(PG::PG_DIAG_SEVERITY) == "FATAL"

        no_database_error
      end

      def unique_violation_at_commit?(exception)
        exception.is_a?(PG::Error) &&
          exception.result&.error_field(PG::PG_DIAG_SQLSTATE) == SERIALIZATION_FAILURE &&
          UNIQUE_VIOLATION_AT_COMMIT.match?(exception.message)
      end

      # db_error builds the message, but takes no pool.
      def no_database_error
        name = @config[:database].presence || "the default database of the login"
        NoDatabaseError.new(NoDatabaseError.db_error(name).message, connection_pool: @pool)
      end

      # add_pg_decoders queries pg_type with a column set NodeDB's vquery
      # evaluator (upstream commit 2330063a, post-v0.2.1) supports, so it
      # works on pgwire — but native protocol has no pg_type catalog at all.
      # Keep the native skip; let pgwire call super.
      def add_pg_decoders
        return if native_transport?

        super
      end

      # AR's pg_type discovery queries now parse and run upstream, but
      # NodeDB's virtual pg_type carries only base scalar types — the
      # extra round-trips (three per connection) register nothing the
      # static section of initialize_type_map doesn't already cover.
      # Skip on every transport; #initialize_type_map aliases the fixed OIDs
      # and #column_definitions reports them from DESCRIBE.
      def load_additional_types(oids = nil)
        # no-op
      end

      def column_class
        Nodedb::Column
      end

      # Use NodeDB's DESCRIBE command instead of the pg_attribute system-catalog
      # query that AR normally uses. The original justifications (missing
      # catalog tables, quoted-identifier regclass resolving to NULL) are
      # fixed upstream, but the bypass is still required: coverage is
      # per-engine — vector-engine collections expose 0 rows and kv
      # collections miss columns, while DESCRIBE is complete everywhere.
      #
      # DESCRIBE returns: [field, type, nullable]. The type carries the
      # DEFAULT clause as written: `INT NOT NULL DEFAULT 7`.
      # Maps to the 10-element array new_column_from_field expects:
      #   [column_name, type, default, notnull, oid, fmod, collation, comment, identity, attgenerated]
      def column_definitions(table_name)
        result = query(describe_sql(table_name), "SCHEMA")
        rows = result.map do |row|
          {"field" => row[0].to_s, "type" => row[1].to_s, "nullable" => row[2].to_s}
        end
        # Schema.normalize filters the internal rows of DESCRIBE.
        NodeDB::Schema.normalize(rows).map do |col|
          sql_type, oid = nodedb_column_type(col)
          [col.name, sql_type, col.type[DESCRIBE_DEFAULT, 1], !col.nullable, oid, -1, nil, nil, "", ""]
        end
      end

      # VECTOR(n) and GEOMETRY have no PostgreSQL OID. Keep the raw type, so
      # Vector reads its dim from it, and route them to the NodeDB casters.
      # SPARSEVECTOR keeps its raw type for nearest_sparse. It reads as text
      # until the model declares it with sparse_vector_column.
      def nodedb_column_type(col)
        case col.type
        when /\AVECTOR\b/i then [col.type, VECTOR_OID]
        when /\AGEOMETRY\b/i then [col.type, GEOMETRY_OID]
        when /\ASPARSEVECTOR\b/i then [col.type, col.oid]
        else [col.pg_type, col.oid]
        end
      end

      # NodeDB rejects RETURNING inside an explicit transaction on the
      # storages in NO_RETURNING_IN_TRANSACTION. AR wraps create! in one.
      # create! passes its primary key, and AR copies a RETURNING value only
      # into an attribute that is still nil. An INSERT that sets every wanted
      # column reads nothing back, so leave the clause off. A raw `insert`
      # passes no primary key and returns the RETURNING value. It keeps the
      # clause where NodeDB accepts it.
      #
      # AR also asks for each column with a function default. Where NodeDB
      # rejects the clause, those attributes stay nil until a reload. A
      # missing primary key keeps the clause: the server error is better
      # than a record without its key.
      def sql_for_insert(sql, pk, binds, returning)
        return super unless transaction_open?

        raw = pk.nil?
        table_ref = extract_table_ref_from_insert_sql(sql)
        pk = primary_key(table_ref) || false if raw && table_ref
        wanted = Array(returning || pk || nil).map(&:to_s)
        supplied = sql[/\AINSERT INTO\s+\S+\s*\(([^)]*)\)/i, 1].to_s.split(",").map { |c| c.strip.delete('"') }
        missing = wanted - supplied
        return super if wanted.empty? || missing.intersect?(Array(pk || nil).map(&:to_s)) || (raw && missing.any?)
        return super if (raw || missing.any?) && table_ref && !NO_RETURNING_IN_TRANSACTION.include?(collection_storage(table_ref))

        [sql, binds]
      end

      # DESCRIBE's `__storage` type, such as kv, columnar or document_strict.
      def collection_storage(table_name)
        query(describe_sql(table_name), "SCHEMA")
          .find { |row| row[0].to_s == "__storage" }&.at(1)&.to_s
      end

      def arel_visitor = Nodedb::ArelVisitor.new(self)

      # DESCRIBE echoes the DEFAULT clause as SQL text, without the type cast
      # that PostgreSQL's catalog adds. A literal becomes the column default.
      def extract_value_from_default(default)
        case default
        when /\A'((?:[^']|'')*)'(?:::[\w. ]+)?\z/m then $1.gsub("''", "'")
        when /\A(?:true|false)\z/i then default.downcase
        when /\A\(?(-?\d+(?:\.\d+)?(?:e[+-]?\d+)?)\)?\z/i then $1
        end
      end

      # Any other expression (`now()`, `1 + 2`) is evaluated by the server, so
      # Rails must leave the column out of an INSERT that does not set it.
      def has_default_function?(default_value, default)
        default_value.nil? && !default.nil? && !default.match?(/\ANULL\z/i)
      end
    end
  end
end

ActiveRecord::Type.register(:vector, ActiveRecord::ConnectionAdapters::Nodedb::Type::Vector, adapter: :nodedb)
ActiveRecord::Type.register(:sparse_vector, ActiveRecord::ConnectionAdapters::Nodedb::Type::SparseVector, adapter: :nodedb)
ActiveRecord::Type.register(:geometry, ActiveRecord::ConnectionAdapters::Nodedb::Type::Geometry, adapter: :nodedb)
# `attribute :x, :json` replaces the type of the column, so it needs the
# adapter's type too.
ActiveRecord::Type.register(:json, ActiveRecord::ConnectionAdapters::Nodedb::Type::Json, adapter: :nodedb)

require_relative "nodedb/duplicate_columns"
ActiveRecord::Base.extend(NodeDB::DuplicateColumns)
