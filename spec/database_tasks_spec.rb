require "spec_helper"
require "socket"
require "securerandom"
require "active_record/connection_adapters/nodedb/database_tasks"

RSpec.describe ActiveRecord::ConnectionAdapters::Nodedb::DatabaseTasks do
  def config_for(name, transport:, **login)
    uri = URI.parse(NodedbHelper::NODEDB_URL)
    hash = {adapter: "nodedb", host: uri.host, database: name, username: uri.user, password: uri.password}
    hash.merge!((transport == :native) ? {transport: "native", port: NodedbHelper::NATIVE_PORT} : {port: uri.port || 6432})
    ActiveRecord::DatabaseConfigurations::HashConfig.new("test", "primary", hash.merge(login))
  end

  def with_default_database
    uri = URI.parse(NodedbHelper::NODEDB_URL)
    pg = PG.connect(host: uri.host, port: uri.port || 6432, dbname: NodedbHelper::NODEDB_DATABASE,
      user: uri.user, password: uri.password)
    yield pg
  ensure
    pg&.close
  end

  def drop_database(name)
    # CASCADE: the purge spec leaves schema_migrations in the database.
    with_default_database { |pg| pg.exec("DROP DATABASE IF EXISTS #{pg.quote_ident(name)} CASCADE") }
  end

  def native_up?
    Socket.tcp("localhost", NodedbHelper::NATIVE_PORT, connect_timeout: 1) { true }
  rescue
    false
  end

  %i[pg native].each do |transport|
    context "over #{transport}", :integration do
      let(:name) { "ar_tasks_#{transport}_#{SecureRandom.hex(4)}" }
      let(:db_config) { config_for(name, transport: transport) }

      before { skip "NodeDB native port #{NodedbHelper::NATIVE_PORT} unreachable" if transport == :native && !native_up? }

      after do
        NodedbHelper.connect!
        drop_database(name)
      end

      it "creates the database and connects to it" do
        expect { ActiveRecord::Tasks::DatabaseTasks.create(db_config) }
          .to output(/Created database '#{name}'/).to_stdout

        expect(ActiveRecord::Base.connection.select_value("SELECT current_database()")).to eq(name)
      end

      it "raises DatabaseAlreadyExists when the database exists" do
        described_class.new(db_config).create

        expect { described_class.new(db_config).create }
          .to raise_error(ActiveRecord::DatabaseAlreadyExists, /already exists/)
      end

      # Runs inside the spec's own database: SHOW COLLECTIONS lists only the
      # session's database, so the purge cannot reach `default`.
      it "purges collections and ND arrays, and keeps the schema_migrations collection" do
        tasks = described_class.new(db_config)
        tasks.create
        conn = ActiveRecord::Base.connection
        conn.pool.schema_migration.create_table
        conn.create_collection("purge_doc")
        conn.create_array("purge_arr", dims: {x: 0..9}, attrs: {v: :float64}, tile_extents: [5])
        # Guard: a build that ignores the requested name binds `default`,
        # and the purge would then drop the shared collections.
        expect(conn.select_value("SELECT current_database()")).to eq(name)

        tasks.purge

        expect(conn.collections).to contain_exactly("schema_migrations")
      end

      # The server refuses DROP COLLECTION while one of these exists.
      it "purges a collection that has a change stream, views, a schedule, a trigger and a row policy" do
        tasks = described_class.new(db_config)
        tasks.create
        conn = ActiveRecord::Base.connection
        conn.pool.schema_migration.create_table
        expect(conn.select_value("SELECT current_database()")).to eq(name)
        conn.create_collection("dep_src", engine: :document_strict) do |t|
          t.column :id, "TEXT PRIMARY KEY"
          t.column :n, :integer
        end
        [
          'CREATE COLLECTION "Dep_Log" (id TEXT PRIMARY KEY)',
          'CREATE CHANGE STREAM "Dep_Stream" ON dep_src',
          'CREATE CONSUMER GROUP dep_group ON "Dep_Stream"',
          "CREATE MATERIALIZED VIEW dep_view ON dep_src AS SELECT n, count(*) AS c FROM dep_src GROUP BY n",
          "CREATE MATERIALIZED VIEW dep_live STREAMING AS " \
            'SELECT event_type, count(*) AS c FROM "Dep_Stream" GROUP BY event_type',
          "CREATE SCHEDULE dep_schedule CRON '0 0 1 1 *' AS BEGIN DELETE FROM dep_src WHERE id = 'x'; END;",
          "CREATE TRIGGER dep_trigger AFTER INSERT ON dep_src FOR EACH ROW " \
            '$$ BEGIN INSERT INTO "Dep_Log" (id) VALUES (NEW.id); END; $$',
          "CREATE RLS POLICY dep_policy ON dep_src FOR READ USING (id = $auth.username)"
        ].each { |sql| conn.execute(sql) }

        tasks.purge

        expect(conn.collections).to contain_exactly("schema_migrations")
        ["CHANGE STREAMS", "MATERIALIZED VIEWS", "SCHEDULES", "TRIGGERS"].each do |kind|
          expect(conn.select_all("SHOW #{kind}").to_a).to be_empty, "#{kind} remain"
        end
      end

      # The server lets only an admin list row policies.
      it "purges for a user that is not an admin" do
        user = "#{name}_user"
        password = SecureRandom.hex(12)
        described_class.new(db_config).create
        with_default_database do |pg|
          pg.exec("CREATE USER #{user} WITH PASSWORD '#{password}' ROLE readwrite")
          pg.exec("GRANT ALL ON DATABASE #{name} TO #{user}")

          user_config = config_for(name, transport: transport, username: user, password: password)
          ActiveRecord::Base.establish_connection(user_config)
          conn = ActiveRecord::Base.connection
          expect(conn.select_value("SELECT current_database()")).to eq(name)
          conn.create_collection("own_log")

          described_class.new(user_config).purge

          expect(conn.collections).to be_empty
        ensure
          pg.exec("DROP USER IF EXISTS #{user}")
        end
      end

      # SHOW RLS POLICIES lists only the session's database.
      it "leaves a row policy of another database in place" do
        other = "#{name}_src"
        with_default_database do |pg|
          pg.exec("CREATE COLLECTION #{other} (id TEXT PRIMARY KEY) WITH (engine='document_strict')")
          pg.exec("CREATE RLS POLICY dep_policy ON #{other} FOR READ USING (id = $auth.username)")

          tasks = described_class.new(db_config)
          tasks.create
          conn = ActiveRecord::Base.connection
          expect(conn.select_value("SELECT current_database()")).to eq(name)
          conn.execute("CREATE COLLECTION own_src (id TEXT PRIMARY KEY) WITH (engine='document_strict')")
          conn.execute("CREATE RLS POLICY own_policy ON own_src FOR READ USING (id = $auth.username)")
          expect(conn.select_all("SHOW RLS POLICIES").pluck("collection")).to contain_exactly("own_src")

          tasks.purge

          expect(conn.select_all("SHOW RLS POLICIES").to_a).to be_empty
          expect(pg.exec("SHOW RLS POLICIES ON #{other}").ntuples).to eq(1)
        ensure
          pg.exec("DROP RLS POLICY IF EXISTS dep_policy ON #{other}")
          pg.exec("DROP COLLECTION IF EXISTS #{other}")
        end
      end

      # Rails purges the test database while the development one is connected.
      it "purges the database of its config, not the connected one" do
        other = "#{name}_other"
        tasks = described_class.new(db_config)
        tasks.create
        ActiveRecord::Base.connection.create_collection("purge_me")
        other_config = config_for(other, transport: transport)
        described_class.new(other_config).create
        ActiveRecord::Base.connection.create_collection("keep_me")

        tasks.purge

        expect(ActiveRecord::Base.connection.select_value("SELECT current_database()")).to eq(name)
        expect(ActiveRecord::Base.connection.collections).to be_empty
        ActiveRecord::Base.establish_connection(other_config)
        expect(ActiveRecord::Base.connection.collections).to contain_exactly("keep_me")
      ensure
        NodedbHelper.connect!
        drop_database(other)
      end
    end
  end

  it "skips db:drop" do
    tasks = described_class.new(config_for("myapp", transport: :pg))

    expect { tasks.drop }.to output(/db:drop skipped: the adapter does not drop databases/).to_stdout
  end
end
