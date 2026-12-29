require "active_record/tasks/postgresql_database_tasks"

module ActiveRecord
  module ConnectionAdapters
    module Nodedb
      # Database tasks for `bin/rails db:*` (create, drop, schema dump, ...).
      #
      # `db:create` and `db:drop` run CREATE DATABASE and DROP DATABASE from
      # the bootstrapped `default` database, which `db:drop` refuses to drop.
      # Structure dump/load go through `db/schema.rb` via our SchemaDumper (#26).
      #
      # PG's task class handles `db:migrate`, `db:rollback`,
      # `db:migrate:status`, `db:seed`, charset, etc. correctly already.
      # We subclass to replace create, drop and purge, and keep the rest.
      class DatabaseTasks < ActiveRecord::Tasks::PostgreSQLDatabaseTasks
        # The daemon bootstraps this database. CREATE DATABASE and DROP
        # DATABASE run from it, as PostgreSQL's tasks run them from `postgres`.
        MAINTENANCE_DATABASE = "default"

        # NodeDB rejects the ENCODING clause that PostgreSQL's
        # create_database adds, so the statement is sent bare. An existing
        # database raises ActiveRecord::DatabaseAlreadyExists.
        def create(connection_already_established = false)
          establish_connection(configuration_hash.merge(database: MAINTENANCE_DATABASE)) unless connection_already_established
          connection.execute("CREATE DATABASE #{connection.quote_column_name(db_config.database)}")
          establish_connection
        rescue ActiveRecord::StatementInvalid => e
          # The native transport carries the SQLSTATE only in the message.
          raise unless e.message.match?(/(?:\A|\s)42P04:/)

          raise ActiveRecord::DatabaseAlreadyExists, e.message
        end

        # CASCADE also removes the collections and the arrays. The server
        # first materializes each clone of the database. An open session
        # does not block the drop.
        def drop
          name = db_config.database.to_s
          if name.empty?
            raise ActiveRecord::ActiveRecordError,
              "The database config has no database name, so there is nothing to drop. " \
              "Set `database:` in config/database.yml."
          end
          if name.casecmp?(MAINTENANCE_DATABASE)
            raise ActiveRecord::ActiveRecordError,
              "NodeDB does not drop its built-in '#{MAINTENANCE_DATABASE}' database. To empty and rebuild it, " \
              "run `bin/rails db:purge`, then `bin/rails db:schema:load`. " \
              "`schema.rb` holds no row policies, so every row is then visible until you create them again. " \
              "See docs/KNOWN_ISSUES.md in activerecord-nodedb-adapter."
          end

          establish_connection(configuration_hash.merge(database: MAINTENANCE_DATABASE))
          connection.execute("DROP DATABASE IF EXISTS #{connection.quote_column_name(name)} CASCADE")
        end

        def purge(*)
          # Rails calls this for the test database while the development
          # database is connected.
          establish_connection
          drop_dependents
          drop_standalone

          # `db:purge`, `db:test:prepare` and a stale-schema `db:prepare`
          # call this. Iterate collections
          # and DROP each one (NodeDB's analogue of TRUNCATE TABLE for
          # cleanup). Skips schema_migrations / ar_internal_metadata so
          # AR's tracking survives. DROP COLLECTION leaves an ND array in
          # place, so an array goes through DROP ARRAY. SHOW COLLECTIONS
          # marks one with partition_strategy "array".
          connection.execute_nodedb(NodeDB::SQL::Collection.show).each do |row|
            name = row["name"]
            next if %w[schema_migrations ar_internal_metadata].include?(name)

            if row["partition_strategy"] == "array"
              connection.drop_array(name, if_exists: true) # ARRAY statements take no quotes
            else
              connection.drop_collection(connection.quote_column_name(name), if_exists: true)
            end
          end
        end

        def charset
          "UTF8"
        end

        def collation
          "C"
        end

        # Structure dump uses our Nodedb::SchemaDumper — same engine-aware
        # output as `rails db:schema:dump`.
        def structure_dump(filename, extra_flags = nil)
          File.open(filename, "w:utf-8") do |io|
            ActiveRecord::SchemaDumper.dump(ActiveRecord::Base.connection_pool, io)
          end
        end

        def structure_load(filename, extra_flags = nil)
          load(filename)
        end

        private

        # The server refuses DROP COLLECTION while one of these exists on the
        # collection, and it has no CASCADE for them.
        def drop_dependents
          drop_each("MATERIALIZED VIEWS") { |name| "DROP MATERIALIZED VIEW #{name}" }
          drop_each("CHANGE STREAMS") { |name| "DROP CHANGE STREAM #{name}" }
          drop_each("SCHEDULES") { |name| "DROP SCHEDULE #{name}" }
          drop_each("TRIGGERS") { |name, on| "DROP TRIGGER #{name} ON #{on}" }
          drop_each("RLS POLICIES") { |name, on| "DROP RLS POLICY #{name} ON #{on}" }
        rescue ActiveRecord::StatementInvalid => e
          # Only an admin can list row policies, or drop a change stream, a
          # schedule or a trigger. For another user the purge leaves those in
          # place. DROP COLLECTION then refuses and names the ones that block it.
          raise unless e.message.include?("permission denied")
        end

        # Builds before `38d9d9f91`, released 0.7.2 included, leave these in
        # place on DROP COLLECTION, with their data. Newer builds refuse DROP
        # COLLECTION while an aggregate, a retention policy or an alert exists on
        # the collection, so these go first. SHOW lists only the connected
        # database. Types, sequences and functions stay: schema.rb can refer to
        # them and does not create them.
        STANDALONE = {
          # SHOW also lists the tiers of a retention policy. IF EXISTS skips
          # them, and DROP RETENTION POLICY removes them.
          "CONTINUOUS AGGREGATES" => "CONTINUOUS AGGREGATE IF EXISTS",
          "RETENTION POLICIES" => "RETENTION POLICY",
          "PROCEDURES" => "PROCEDURE",
          "ALERTS" => "ALERT",
          "TOPICS" => "TOPIC",
          "SYNONYM GROUPS" => "SYNONYM GROUP"
        }.freeze
        private_constant :STANDALONE

        def drop_standalone
          STANDALONE.each do |kind, object|
            connection.execute_nodedb("SHOW #{kind}").each do |row|
              name = row["name"] || row["policy_name"]
              connection.execute_nodedb("DROP #{object} #{connection.quote_column_name(name)}")
            rescue ActiveRecord::StatementInvalid => e
              if e.message.include?("invalid identifier")
                warn "db:purge leaves #{object.downcase} #{name}: NodeDB cannot drop this name"
              else
                # Only an admin, or the owner of an aggregate, can drop these.
                # Where one blocks DROP COLLECTION, that statement names it.
                raise unless e.message.include?("permission denied")
              end
            end
          end
        end

        def drop_each(kind)
          connection.execute_nodedb("SHOW #{kind}").each do |row|
            name, collection = row.values_at("name", "collection").map { |v| connection.quote_column_name(v) if v }
            connection.execute_nodedb(yield(name, collection))
          end
        end
      end
    end
  end
end
