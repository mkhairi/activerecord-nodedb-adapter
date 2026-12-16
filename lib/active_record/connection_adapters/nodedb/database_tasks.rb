require "active_record/tasks/postgresql_database_tasks"

module ActiveRecord
  module ConnectionAdapters
    module Nodedb
      # Database tasks for `bin/rails db:*` (create, drop, schema dump, ...).
      #
      # `db:create` runs CREATE DATABASE from the bootstrapped `default`
      # database. `db:drop` drops nothing. Structure dump/load go through
      # `db/schema.rb` via our SchemaDumper (#26).
      #
      # PG's task class handles `db:migrate`, `db:rollback`,
      # `db:migrate:status`, `db:seed`, charset, etc. correctly already.
      # We subclass to replace create, drop and purge, and keep the rest.
      class DatabaseTasks < ActiveRecord::Tasks::PostgreSQLDatabaseTasks
        # The daemon bootstraps this database. CREATE DATABASE runs from it,
        # as PostgreSQL's tasks run it from `postgres`.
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

        def drop(*)
          $stdout.puts "[nodedb] db:drop skipped: the adapter does not drop databases."
        end

        def purge(*)
          # Rails calls this for the test database while the development
          # database is connected.
          establish_connection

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
              connection.drop_array(name, if_exists: true)
            else
              connection.drop_collection(name, if_exists: true)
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
      end
    end
  end
end
