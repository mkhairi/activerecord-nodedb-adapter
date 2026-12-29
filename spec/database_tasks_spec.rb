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

  def database_names
    with_default_database { |pg| pg.exec("SHOW DATABASES").column_values(0) }
  end

  def create_and_connect(db_config)
    described_class.new(db_config).create
    conn = ActiveRecord::Base.connection
    expect(conn.select_value("SELECT current_database()")).to eq(db_config.database)
    conn
  end

  def create_drop_fixtures(conn)
    conn.create_collection("drop_src", engine: :document_strict) do |t|
      t.column :id, "TEXT PRIMARY KEY"
      t.column :n, :integer
    end
    conn.create_array("drop_arr", dims: {x: 0..9}, attrs: {v: :float64}, tile_extents: [5])
  end

  def drop_fixture_rows(conn)
    ["drop_src", "ARRAY_SLICE('drop_arr', '{x: [0, 9]}', ['v'], 10)"].map { |source| conn.select_all("SELECT * FROM #{source}").to_a }
  end

  # Objects that DROP COLLECTION leaves in place and the purge drops.
  def create_standalone_objects(conn)
    [
      "CREATE COLLECTION sa_ts (ts TIMESTAMP TIME_KEY, v FLOAT) WITH (engine='timeseries')",
      "CREATE CONTINUOUS AGGREGATE sa_agg ON sa_ts BUCKET '1h' AGGREGATE avg(v) AS av",
      "CREATE RETENTION POLICY \"Sa_Policy\" ON sa_ts (RAW RETAIN '7 days', " \
        "DOWNSAMPLE TO '1 hour' AGGREGATE (avg(v)) RETAIN '90 days')",
      "INSERT INTO sa_ts (ts, v) VALUES ('2026-01-01T00:00:00Z', 1.0)",
      "REFRESH CONTINUOUS AGGREGATE sa_agg",
      "CREATE PROCEDURE \"Sa_Proc\"() AS BEGIN DELETE FROM sa_ts WHERE v = 0; END;",
      "CREATE ALERT \"Sa_Alert\" ON sa_ts CONDITION avg(v) > 90 WINDOW '5 minutes' SEVERITY 'warning'",
      'CREATE TOPIC "Sa_Topic"',
      'CREATE CONSUMER GROUP sa_group ON "Sa_Topic"',
      "PUBLISH TO \"Sa_Topic\" 'hello'",
      "CREATE SYNONYM GROUP \"Sa_Synonyms\" AS ('database', 'db')"
    ].each { |sql| conn.execute(sql) }
  end

  def standalone_objects(conn)
    ["CONTINUOUS AGGREGATES", "RETENTION POLICIES", "PROCEDURES", "ALERTS", "TOPICS", "SYNONYM GROUPS"].to_h do |kind|
      [kind, conn.select_all("SHOW #{kind}").map { |row| row["name"] || row["policy_name"] }.sort]
    end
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
          conn.execute("CREATE COLLECTION own_ts (ts TIMESTAMP TIME_KEY, v FLOAT) WITH (engine='timeseries')")
          conn.execute("CREATE CONTINUOUS AGGREGATE own_agg ON own_ts BUCKET '1h' AGGREGATE avg(v) AS av")
          # SHOW lists admin_agg first, and the server refuses to drop it.
          ActiveRecord::Base.establish_connection(db_config)
          ActiveRecord::Base.connection.execute("CREATE CONTINUOUS AGGREGATE admin_agg ON own_ts BUCKET '1h' AGGREGATE avg(v) AS av")
          ActiveRecord::Base.connection.execute("CREATE TOPIC admin_topic")

          # NodeDB 38d9d9f91 and newer refuse to drop own_ts while admin_agg exists.
          begin
            described_class.new(user_config).purge
            left = []
          rescue ActiveRecord::StatementInvalid => e
            expect(e.message).to include("cannot drop collection 'own_ts'", "admin_agg")
            expect(e.message).not_to include("own_agg")
            left = %w[own_ts]
          end

          conn = ActiveRecord::Base.connection
          expect(conn.collections - (left.empty? ? [] : %w[own_log])).to eq(left)
          expect(standalone_objects(conn).reject { |_, names| names.empty? })
            .to eq("CONTINUOUS AGGREGATES" => %w[admin_agg], "TOPICS" => %w[admin_topic])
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

      it "purges the objects that DROP COLLECTION leaves, and keeps the ones of another database" do
        other = "#{name}_other"
        other_conn = create_and_connect(config_for(other, transport: transport))
        create_standalone_objects(other_conn)
        in_other = standalone_objects(other_conn)
        expect(in_other).to eq(
          "CONTINUOUS AGGREGATES" => %w[_policy_Sa_Policy_tier1 sa_agg], "RETENTION POLICIES" => %w[Sa_Policy],
          "PROCEDURES" => %w[Sa_Proc], "ALERTS" => %w[Sa_Alert], "TOPICS" => %w[Sa_Topic],
          "SYNONYM GROUPS" => %w[Sa_Synonyms]
        )
        conn = create_and_connect(db_config)
        create_standalone_objects(conn)
        expect(conn.select_all("SELECT * FROM sa_agg").to_a.size).to eq(1)

        described_class.new(db_config).purge

        conn = ActiveRecord::Base.connection
        expect(conn.collections).to be_empty
        expect(standalone_objects(conn).reject { |_, names| names.empty? }).to be_empty
        conn.execute("CREATE COLLECTION sa_ts (ts TIMESTAMP TIME_KEY, v FLOAT) WITH (engine='timeseries')")
        conn.execute("CREATE CONTINUOUS AGGREGATE sa_agg ON sa_ts BUCKET '1h' AGGREGATE avg(v) AS av")
        expect(conn.select_all("SELECT * FROM sa_agg").to_a).to be_empty

        ActiveRecord::Base.establish_connection(config_for(other, transport: transport))
        other_conn = ActiveRecord::Base.connection
        expect(standalone_objects(other_conn)).to eq(in_other)
        expect(other_conn.select_all("SELECT * FROM sa_agg").to_a.size).to eq(1)
        expect(other_conn.select_all("SELECT * FROM TOPIC \"Sa_Topic\" CONSUMER GROUP sa_group").to_a.size).to eq(1)
      ensure
        NodedbHelper.connect!
        drop_database(other)
      end

      # schema.rb refers to the type and the sequence, and creates neither.
      it "purges and loads schema.rb for columns that use a type and a sequence" do
        conn = create_and_connect(db_config)
        conn.pool.schema_migration.create_table
        [
          "CREATE TYPE rt_mood AS ENUM ('a', 'b')",
          "CREATE SEQUENCE rt_num",
          "CREATE COLLECTION rt_rows (id SERIAL PRIMARY KEY, mood rt_mood, " \
            "num BIGINT DEFAULT nextval('rt_num')) WITH (engine='document_strict')"
        ].each { |sql| conn.execute(sql) }
        schema = StringIO.new
        ActiveRecord::SchemaDumper.dump(conn.pool, schema)
        expect(schema.string).to include("rt_mood", "nextval('rt_num')")

        described_class.new(db_config).purge
        ActiveRecord::Schema.verbose = false
        eval(schema.string) # standard:disable Security/Eval

        conn = ActiveRecord::Base.connection
        conn.execute("INSERT INTO rt_rows (mood) VALUES ('a')")
        expect(conn.select_all("SELECT id, mood, num FROM rt_rows").to_a).to eq([{"id" => 1, "mood" => "a", "num" => 1}])
      end

      it "dumps materialized views, and a purge and load creates them again" do
        conn = create_and_connect(db_config)
        [
          "CREATE COLLECTION mv_src (id TEXT PRIMARY KEY, owner TEXT, n INT) WITH (engine='document_strict')",
          "CREATE MATERIALIZED VIEW mv_totals ON mv_src AS SELECT owner, count(*) AS c FROM mv_src GROUP BY owner",
          "CREATE INDEX mv_totals_owner ON mv_totals (owner)",
          # Sorts before its source.
          "CREATE MATERIALIZED VIEW a_view ON mv_totals AS SELECT owner FROM mv_totals",
          'CREATE MATERIALIZED VIEW "Mixed View" ON mv_src AS SELECT id FROM mv_src',
          "CREATE MATERIALIZED VIEW mv_lines ON mv_src AS SELECT id -- key\nFROM mv_src\n" \
            "WHERE owner = 'it''s' AND owner <> '\#{x}\\n\"'",
          "CREATE MATERIALIZED VIEW mv_mode ON mv_src AS SELECT id FROM mv_src WITH (REFRESH = 'on demand')"
        ].each { |sql| conn.execute(sql) }
        views = conn.select_all("SHOW MATERIALIZED VIEWS").to_a
        expect(views.size).to eq(5)
        schema = StringIO.new
        ActiveRecord::SchemaDumper.dump(conn.pool, schema)
        expect(schema.string.scan(/create_\w+ "(\w+)"/).flatten).to eq(%w[mv_src])

        described_class.new(db_config).purge
        ActiveRecord::Schema.verbose = false
        eval(schema.string) # standard:disable Security/Eval

        conn = ActiveRecord::Base.connection
        expect(conn.select_all("SHOW MATERIALIZED VIEWS").to_a).to eq(views)
        expect(conn.show_indexes("mv_totals").pluck("index_name")).to eq(%w[mv_totals_owner])
        conn.execute("INSERT INTO mv_src (id, owner, n) VALUES ('a', 'it''s', 1), ('b', 'it''s', 2), ('c', 'bob', 3)")
        # A new view is empty until REFRESH.
        expect(conn.select_all("SELECT * FROM mv_totals").to_a).to be_empty
        %w[mv_totals a_view mv_lines].each { |view| conn.execute("REFRESH MATERIALIZED VIEW #{view}") }
        rows = ->(view, *keys) { conn.select_all("SELECT * FROM #{view}").map { |row| row.values_at(*keys).map(&:to_s) } }
        expect(rows.call("mv_totals", "owner", "c")).to contain_exactly(%w[bob 1], %w[it's 2])
        expect(rows.call("a_view", "owner")).to contain_exactly(%w[bob], %w[it's])
        expect(rows.call("mv_lines", "id")).to contain_exactly(%w[a], %w[b])
      end

      it "leaves an alert that NodeDB cannot drop by name, and warns" do
        tasks = described_class.new(db_config)
        conn = create_and_connect(db_config)
        [
          "CREATE COLLECTION odd_ts (ts TIMESTAMP TIME_KEY, v FLOAT) WITH (engine='timeseries')",
          "CREATE ALERT \"Odd \"\"Alert\" ON odd_ts CONDITION avg(v) > 90 WINDOW '5 minutes' SEVERITY 'warning'",
          "CREATE TOPIC odd_topic"
        ].each { |sql| conn.execute(sql) }

        # NodeDB 38d9d9f91 and newer refuse to drop odd_ts while the alert exists.
        left = []
        expect do
          tasks.purge
        rescue ActiveRecord::StatementInvalid => e
          expect(e.message).to include("cannot drop collection 'odd_ts'", "alert:Odd")
          left = %w[odd_ts]
        end.to output("db:purge leaves alert Odd \"Alert: NodeDB cannot drop this name\n").to_stderr

        conn = ActiveRecord::Base.connection
        expect(conn.collections).to eq(left)
        expect(standalone_objects(conn).reject { |_, names| names.empty? }).to eq("ALERTS" => ['Odd "Alert'])
      end

      it "drops a procedure whose name contains a space", :needs_unreleased_server do
        tasks = described_class.new(db_config)
        conn = create_and_connect(db_config)
        conn.execute("CREATE COLLECTION odd_ts (ts TIMESTAMP TIME_KEY, v FLOAT) WITH (engine='timeseries')")
        conn.execute("CREATE PROCEDURE \"Odd Proc\"() AS BEGIN DELETE FROM odd_ts WHERE v = 0; END;")
        expect(standalone_objects(conn)["PROCEDURES"]).to eq(["Odd Proc"])

        expect { tasks.purge }.not_to output.to_stderr
        expect(standalone_objects(ActiveRecord::Base.connection)["PROCEDURES"]).to be_empty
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

      it "drops a populated database, and a new one with the same name is empty" do
        conn = create_and_connect(db_config)
        create_drop_fixtures(conn)
        [
          "CREATE CHANGE STREAM drop_stream ON drop_src",
          "CREATE MATERIALIZED VIEW drop_view ON drop_src AS SELECT n, count(*) AS c FROM drop_src GROUP BY n",
          "CREATE TRIGGER drop_trigger AFTER INSERT ON drop_src FOR EACH ROW " \
            "$$ BEGIN DELETE FROM drop_src WHERE id = 'x'; END; $$",
          "INSERT INTO drop_src (id, n) VALUES ('a', 1)",
          "INSERT INTO ARRAY drop_arr COORDS (1) VALUES (1.5)"
        ].each { |sql| conn.execute(sql) }
        expect(drop_fixture_rows(conn).map(&:size)).to eq([1, 1])

        expect { ActiveRecord::Tasks::DatabaseTasks.drop(db_config) }
          .to output("Dropped database '#{name}'\n").to_stdout

        expect(database_names).not_to include(name)
        conn = create_and_connect(db_config)
        expect(conn.collections).to be_empty
        ["CHANGE STREAMS", "MATERIALIZED VIEWS", "TRIGGERS"].each do |kind|
          expect(conn.select_all("SHOW #{kind}").to_a).to be_empty, "#{kind} remain"
        end
        create_drop_fixtures(conn)
        expect(drop_fixture_rows(conn)).to eq([[], []])
      end

      it "drops a missing database without an error, over its own connection" do
        expect(database_names).not_to include(name)
        # This connection cannot open, so the task has to make its own.
        ActiveRecord::Base.establish_connection(db_config)

        expect { ActiveRecord::Tasks::DatabaseTasks.drop(db_config) }
          .to output("Dropped database '#{name}'\n").to_stdout
      end

      # Rails drops the test database while the development one is connected.
      it "drops the database of its config, not the connected one, also with a mixed-case name" do
        other = "#{name}_Other"
        other_config = config_for(other, transport: transport)
        create_and_connect(other_config).create_collection("drop_me")
        create_and_connect(db_config).create_collection("keep_me")

        described_class.new(other_config).drop

        expect(database_names).to include(name)
        expect(database_names).not_to include(other)
        ActiveRecord::Base.establish_connection(db_config)
        expect(ActiveRecord::Base.connection.collections).to contain_exactly("keep_me")
      ensure
        NodedbHelper.connect!
        drop_database(other)
      end

      it "refuses to drop the bootstrapped database, and keeps its collections" do
        marker = "#{name}_marker"
        with_default_database do |pg|
          pg.exec("CREATE COLLECTION #{marker}")

          # A failure prints the config, so it carries no real password.
          expect_any_instance_of(described_class).not_to receive(:establish_connection)

          %w[default Default].each do |database|
            expect { ActiveRecord::Tasks::DatabaseTasks.drop(config_for(database, transport: transport, password: "unused")) }
              .to raise_error(ActiveRecord::ActiveRecordError, /'default'.*db:purge.*db:schema:load.*no row policies.*KNOWN_ISSUES/)
              .and output(/Couldn't drop database '#{database}'/).to_stderr
          end

          expect(pg.exec("SHOW COLLECTIONS").column_values(0)).to include(marker)
        ensure
          pg.exec("DROP COLLECTION IF EXISTS #{marker}")
        end
      end
    end
  end

  it "raises for a config with no database name, and does not connect" do
    expect_any_instance_of(described_class).not_to receive(:establish_connection)

    [nil, ""].each do |database|
      expect { described_class.new(config_for(database, transport: :pg, password: "unused")).drop }
        .to raise_error(ActiveRecord::ActiveRecordError, /no database name/)
    end
  end
end
