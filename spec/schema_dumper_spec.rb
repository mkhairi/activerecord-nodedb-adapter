require "spec_helper"

# The schema dumper walks SHOW COLLECTIONS, which lists tenant-homed
# collections daemon-wide — but only a session bound to that tenant can
# DESCRIBE them. The dump must skip them instead of raising (this broke
# rails db:migrate's dump step in the sample app).
#
# Fixed tenant fixture, created once and never dropped: DROP TENANT
# has deadlocked once the tenant's built-in admin inherited ownership,
# and the fixture is cheap to keep around.
RSpec.describe "SchemaDumper vs tenant-homed collections", :integration do
  let(:conn) { ActiveRecord::Base.connection }

  before(:all) do
    # :integration skip fires per-example, after this context hook —
    # bail out ourselves so a daemon-less run (CI) doesn't error here.
    next unless NODEDB_AVAILABLE

    conn = ActiveRecord::Base.connection
    begin
      conn.show_tenant("spec_tenant")
    rescue ActiveRecord::StatementInvalid
      conn.execute("CREATE TENANT spec_tenant")
      conn.execute("CREATE USER t_spec_tenant PASSWORD 'spec-tenant-pw-1' TENANT spec_tenant")
      conn.execute("GRANT tenant_admin TO t_spec_tenant")
    end

    uri = URI.parse(NodedbHelper::NODEDB_URL)
    tenant_conn = PG.connect(host: uri.host, port: uri.port || 6432, dbname: "default",
      user: "t_spec_tenant", password: "spec-tenant-pw-1")
    names = tenant_conn.exec("SHOW COLLECTIONS").to_a.map { |r| r["name"] }
    unless names.include?("spec_tenant_scratch")
      tenant_conn.exec("CREATE COLLECTION spec_tenant_scratch (id TEXT PRIMARY KEY) WITH (engine='document_strict')")
    end
    tenant_conn.close
  end

  it "omits the internal ar_advisory_locks collection" do
    conn.send(:ensure_advisory_lock_collection)
    expect(conn.collections).to include("ar_advisory_locks") # precondition

    stream = StringIO.new
    conn.create_schema_dumper({}).dump(stream)

    expect(stream.string).not_to include("ar_advisory_locks")
  end

  it "emits bitemporal: true for bitemporal collections (and not for plain ones)" do
    bt = "kept_dump_bt_#{SecureRandom.hex(4)}"
    plain = "kept_dump_plain_#{SecureRandom.hex(4)}"
    conn.create_collection(bt, engine: :document_strict, bitemporal: true) do |t|
      t.text :action
    end
    conn.create_collection(plain, engine: :document_strict) do |t|
      t.text :action
    end

    stream = StringIO.new
    conn.create_schema_dumper({}).dump(stream)

    expect(stream.string).to match(/create_document_strict "#{bt}", bitemporal: true/)
    expect(stream.string).to match(/create_document_strict "#{plain}" do/)
  ensure
    conn.drop_collection(bt, if_exists: true)
    conn.drop_collection(plain, if_exists: true)
  end

  it "skips known spec-leak prefixes and honors ActiveRecord::SchemaDumper.ignore_tables" do
    leaked = "bt_spec_#{SecureRandom.hex(4)}"
    app_ignored = "myapp_tmp_#{SecureRandom.hex(4)}"
    kept = "kept_dump_#{SecureRandom.hex(4)}"
    [leaked, app_ignored, kept].each do |name|
      conn.execute("CREATE COLLECTION #{name} (id TEXT PRIMARY KEY) WITH (engine='document_strict')")
    end

    previous = ActiveRecord::SchemaDumper.ignore_tables
    ActiveRecord::SchemaDumper.ignore_tables = previous + [/\Amyapp_tmp_/]
    stream = StringIO.new
    conn.create_schema_dumper({}).dump(stream)

    expect(stream.string).not_to include(leaked)
    expect(stream.string).not_to include(app_ignored)
    expect(stream.string).to include(kept)
  ensure
    ActiveRecord::SchemaDumper.ignore_tables = previous if previous
    [leaked, app_ignored, kept].each { |name| conn.drop_collection(name, if_exists: true) }
  end

  it "keeps a declared non-key id column but drops the synthetic id" do
    explicit = "kept_dump_#{SecureRandom.hex(4)}"
    synthetic = "kept_dump_#{SecureRandom.hex(4)}"
    conn.execute("CREATE COLLECTION #{explicit} (id TEXT PRIMARY KEY, name TEXT) WITH (engine='document_strict')")
    conn.execute("CREATE COLLECTION #{synthetic} (name TEXT) WITH (engine='document_strict')")
    columnar = "kept_dump_#{SecureRandom.hex(4)}"
    nonkey = "kept_dump_#{SecureRandom.hex(4)}"
    nonkey_text = "kept_dump_#{SecureRandom.hex(4)}"
    altered = "kept_dump_#{SecureRandom.hex(4)}"
    conn.execute("CREATE COLLECTION #{columnar} (v INT) WITH (engine='columnar')")
    conn.execute("CREATE COLLECTION #{nonkey} (code TEXT PRIMARY KEY, id INT NOT NULL) WITH (engine='document_strict')")
    conn.execute("CREATE COLLECTION #{nonkey_text} (code TEXT PRIMARY KEY, id TEXT NOT NULL) WITH (engine='document_strict')")
    conn.execute("CREATE COLLECTION #{altered} (id VARCHAR PRIMARY KEY, name TEXT) WITH (engine='document_strict')")
    conn.execute("ALTER COLLECTION #{altered} ALTER COLUMN id TYPE TEXT")
    expect(conn.select_rows("DESCRIBE #{columnar}")).to include(["id", "TEXT", "false", true]) # precondition
    expect(conn.select_rows("DESCRIBE #{altered}")).to include(["id", "TEXT", "false", true]) # precondition

    stream = StringIO.new
    conn.create_schema_dumper({}).dump(stream)
    block = ->(helper, name) { stream.string[/#{helper} "#{name}".*?end/m] }

    expect(block.call("create_document_strict", explicit)).to include(%(t.column :id, "TEXT PRIMARY KEY"))
    expect(block.call("create_document_strict", synthetic)).not_to include(":id")
    expect(block.call("create_columnar", columnar)).to include(%(t.column :v, "INT"))
    expect(block.call("create_columnar", columnar)).not_to include(":id")
    expect(block.call("create_document_strict", nonkey)).to include(%(t.column :id, "INT NOT NULL"))
    expect(block.call("create_document_strict", nonkey_text)).to include(%(t.column :id, "TEXT NOT NULL"))
    # A strict collection has no synthetic id, so its key stays even when ALTER leaves it bare `TEXT`.
    expect(block.call("create_document_strict", altered)).to include(%(t.column :id, "TEXT"))
  ensure
    [explicit, synthetic, columnar, nonkey, nonkey_text, altered].each do |name|
      conn.drop_collection(name, if_exists: true) if name
    end
  end

  it "dumps a create_table serial id as serial, and a reload from the dump numbers rows" do
    big = "kept_dump_#{SecureRandom.hex(4)}"
    int = "kept_dump_#{SecureRandom.hex(4)}"
    conn.create_table(big) do |t|
      t.string :name
      t.column :n, "bigserial"
      t.timestamps
    end
    conn.create_table(int, id: :serial) do |t|
      t.string :name
      t.timestamps
    end

    dumper = conn.create_schema_dumper({})
    stream = StringIO.new
    dumper.dump(stream)
    blocks = [big, int].map { |n| stream.string[/  create_document_strict "#{n}".*?^  end/m] }

    expect(blocks[0]).to include(%(t.column :id, "bigserial primary key"))
    expect(blocks[0]).to include(%(t.column :n, "bigserial"))
    expect(blocks[1]).to include(%(t.column :id, "serial NOT NULL PRIMARY KEY"))
    [big, int].zip(blocks).each do |name, block|
      conn.drop_table(name)
      conn.instance_eval(block)
      2.times do |i|
        conn.execute(%(INSERT INTO #{name} ("name", "created_at", "updated_at") ) +
          %(VALUES ('n#{i}', '2026-12-15 10:00:00', '2026-12-15 10:00:00')))
      end
      expect(conn.select_rows("SELECT id FROM #{name}").flatten.sort).to eq([1, 2])
    end
    # Another sequence's name, or an expression after the default, stays as DESCRIBE types it.
    other = "BIGINT DEFAULT nextval('t_n_seq')"
    expect(dumper.send(:serial_type, "t", "m", other)).to eq(other)
    expect(dumper.send(:serial_type, "t", "n", "#{other} + 100")).to eq("#{other} + 100")
  ensure
    conn.drop_collection(big, if_exists: true)
    conn.drop_collection(int, if_exists: true)
  end

  it "omits the synthetic document column and engine of a schemaless collection" do
    bare = "bare_dump_#{SecureRandom.hex(4)}"
    conn.execute("CREATE COLLECTION #{bare}")
    expect(conn.select_rows("DESCRIBE #{bare}").flatten).to include("document") # precondition

    stream = StringIO.new
    conn.create_schema_dumper({}).dump(stream)

    expect(stream.string[/^.*"#{bare}".*$/].strip).to eq(%(create_collection "#{bare}"))
  ensure
    conn.drop_collection(bare, if_exists: true)
  end

  it "dumps an ND array as a create_array call that recreates it" do
    arr = "kept_dump_arr_#{SecureRandom.hex(4)}"
    conn.execute("CREATE ARRAY #{arr} DIMS (x INT64 [0..9], y INT64 [-5..5]) " \
                 "ATTRS (v FLOAT64, tag STRING NOT NULL) TILE_EXTENTS (5, 5)")
    original = conn.execute("DESCRIBE #{arr}").to_a

    stream = StringIO.new
    conn.create_schema_dumper({}).dump(stream)
    dumped = stream.string[/^  create_array "#{arr}",.*?\n\n/m]

    expect(stream.string).not_to include(%(create_collection "#{arr}"))
    expect(dumped).to include(%(dims: {x: "INT64 [0..9]", y: "INT64 [-5..5]"}))
    expect(dumped).to include(%(attrs: {v: "FLOAT64", tag: "STRING NOT NULL"}))
    expect(dumped).to include("tile_extents: [5, 5]")

    conn.drop_array(arr)
    conn.instance_eval(dumped)
    expect(conn.execute("DESCRIBE #{arr}").to_a).to eq(original)
  ensure
    conn.drop_array(arr, if_exists: true)
  end

  it "dumps a comment for a materialized view that a load cannot create" do
    src = "kept_mv_#{SecureRandom.hex(4)}"
    mixed = "#{src}_Mixed"
    # Each one before its dependents. The cleanup goes the other way.
    objects = {
      "COLLECTION #{src}" => "(id TEXT PRIMARY KEY) WITH (engine='document_strict')",
      "COLLECTION \"#{mixed}\"" => "",
      "MATERIALIZED VIEW #{src}_a" => "ON \"#{mixed}\" AS SELECT id FROM \"#{mixed}\"",
      "MATERIALIZED VIEW #{src}_b" => "ON #{src}_a AS SELECT id FROM #{src}_a",
      "MATERIALIZED VIEW #{src}_ignored" => "ON #{src} AS SELECT id FROM #{src}",
      "MATERIALIZED VIEW #{src}_c" => "ON #{src}_ignored AS SELECT id FROM #{src}_ignored",
      "CHANGE STREAM #{src}_stream" => "ON #{src}",
      # A STREAMING view can have the name of a collection.
      "MATERIALIZED VIEW #{src}" => "STREAMING AS SELECT event_type, count(*) AS c FROM #{src}_stream GROUP BY event_type"
    }
    objects.each { |object, definition| conn.execute("CREATE #{object} #{definition}") }

    previous = ActiveRecord::SchemaDumper.ignore_tables
    ActiveRecord::SchemaDumper.ignore_tables = previous + ["#{src}_ignored"]
    stream = StringIO.new
    conn.create_schema_dumper({}).dump(stream)
    lines = stream.string.lines.grep(/#{src}/)

    expect(lines.grep_v(/^  #/)).to eq([%(  create_document_strict "#{src}" do |t|\n)])
    expect(lines.join.scan(/^  # materialized view "(\w+)" on "(\w+)" is not dumped/)).to eq(
      [["#{src}_a", mixed], ["#{src}_b", "#{src}_a"], ["#{src}_c", "#{src}_ignored"], [src, "#{src}_stream"]]
    )
    expect(lines).to include(
      %(  #   execute "CREATE MATERIALIZED VIEW \\"#{src}_a\\" ON \\"#{mixed}\\" AS SELECT id FROM \\"#{mixed}\\""\n)
    )
  ensure
    ActiveRecord::SchemaDumper.ignore_tables = previous if previous
    objects.keys.reverse_each do |object|
      conn.execute("DROP #{object.sub(/(COLLECTION|VIEW|STREAM) /, '\1 IF EXISTS ')}")
    rescue ActiveRecord::StatementInvalid => e
      warn "#{object} stays: #{e.message}"
    end
  end

  it "dumps the collections when the server refuses the list of views" do
    kept = "kept_dump_#{SecureRandom.hex(4)}"
    conn.execute("CREATE COLLECTION #{kept}")
    allow(conn).to receive(:execute_nodedb).and_call_original
    expect(conn).to receive(:execute_nodedb).with("SHOW MATERIALIZED VIEWS")
      .and_raise(ActiveRecord::StatementInvalid, "permission denied")

    stream = StringIO.new
    conn.create_schema_dumper({}).dump(stream)

    expect(stream.string).to include(%(create_collection "#{kept}"))
  ensure
    conn.drop_collection(kept, if_exists: true)
  end

  %w[pg native].each do |transport|
    context "row policies over #{transport}" do
      let(:suffix) { SecureRandom.hex(4) }
      let(:kept) { "kept_dump_rls_#{suffix}" }
      let(:ignored) { "kept_dump_rls_ignored_#{suffix}" }
      let(:user) { "rls_dump_#{suffix}" }

      before do
        [kept, ignored].each do |name|
          conn.execute("CREATE COLLECTION #{name} (id TEXT PRIMARY KEY) WITH (engine='document_strict')")
          conn.execute(%(CREATE RLS POLICY "own rows #{name}" ON #{name} FOR ALL USING (id = $auth.username)))
        end
      end

      after do
        [kept, ignored].each do |name|
          conn.execute(%(DROP RLS POLICY IF EXISTS "own rows #{name}" ON #{name}))
          conn.drop_collection(name, if_exists: true)
        end
      end

      def dump(transport, **login)
        config = ActiveRecord::Base.connection_db_config.configuration_hash
        port = (transport == "native") ? NodedbHelper::NATIVE_PORT : config[:port]
        adapter = ActiveRecord::ConnectionAdapters::NodedbAdapter.new(config.merge(transport: transport, port: port, **login))
        previous = ActiveRecord::SchemaDumper.ignore_tables
        ActiveRecord::SchemaDumper.ignore_tables = previous + [ignored]
        stream = StringIO.new
        adapter.create_schema_dumper({}).dump(stream)
        stream.string
      ensure
        ActiveRecord::SchemaDumper.ignore_tables = previous if previous
        adapter&.disconnect!
      end

      it "writes a comment for each policy of a dumped collection, and no policy" do
        schema = dump(transport)

        expect(schema.lines.grep(/#{suffix}/).grep(/policy/i)).to eq([
          %(  # row policy "own rows #{kept}" on "#{kept}" is not dumped: NodeDB does not report its predicate.\n),
          %(  # A schema load leaves the rows of "#{kept}" open until the app creates the policy again.\n)
        ])
        expect(schema).not_to include("create_rls_policy", ignored)
        expect(schema.index(%(row policy "own rows #{kept}"))).to be > schema.index(%(create_document_strict "#{kept}"))
      end

      it "writes that the policies are unknown when the server refuses the list" do
        password = SecureRandom.hex(16)
        conn.execute("CREATE USER #{user} WITH PASSWORD '#{password}' ROLE readwrite")

        schema = dump(transport, username: user, password: password)

        expect(schema).to include(%(create_document_strict "#{kept}"))
        expect(schema.scan("# Row policies are unknown: the server did not list them for this login.").size).to eq(1)
        expect(schema).not_to include("own rows")
      ensure
        conn.execute("DROP USER IF EXISTS #{user}")
      end
    end
  end

  it "dumps without raising and omits collections it cannot DESCRIBE" do
    listed = conn.execute("SHOW COLLECTIONS").to_a.map { |r| r["name"] }
    expect(listed).to include("spec_tenant_scratch") # precondition: daemon-wide listing

    stream = StringIO.new
    expect {
      conn.create_schema_dumper({}).dump(stream)
    }.not_to raise_error

    expect(stream.string).not_to include("spec_tenant_scratch")
  end
end

# Needs no daemon.
RSpec.describe ActiveRecord::ConnectionAdapters::Nodedb::SchemaDumper do
  def connection_with_policies
    double(pool: nil, collections: ["notes"], execute: [], indexes: [], show_indexes: [],
      transaction_open?: false, quote_table_name: "notes", quote_column_name: "id")
      .tap { |conn| allow(conn).to receive(:execute_nodedb).with("SHOW MATERIALIZED VIEWS").and_return([]) }
  end

  it "keeps a policy name with a newline inside its comment" do
    conn = connection_with_policies
    allow(conn).to receive(:execute_nodedb).with("SHOW RLS POLICIES")
      .and_return([{"name" => "p\nraise 'boom'", "collection" => "notes"}])
    stream = StringIO.new

    described_class.new(conn).tables(stream)

    expect(stream.string).to include(%(row policy "p\\nraise 'boom'" on "notes"))
    expect(stream.string.lines.grep(/boom/)).to all(start_with("  #"))
  end

  it "writes the policies in the order of collection and name" do
    conn = connection_with_policies
    allow(conn).to receive(:execute_nodedb).with("SHOW RLS POLICIES")
      .and_return([{"name" => "b", "collection" => "notes"}, {"name" => "a", "collection" => "notes"}])
    stream = StringIO.new

    described_class.new(conn).tables(stream)

    expect(stream.string.scan(/row policy "(\w+)"/).flatten).to eq(%w[a b])
  end

  it "raises when the connection is lost on the list of row policies" do
    conn = connection_with_policies
    allow(conn).to receive(:execute_nodedb).with("SHOW RLS POLICIES")
      .and_raise(ActiveRecord::ConnectionFailed, "server closed the connection")

    expect { described_class.new(conn).tables(StringIO.new) }
      .to raise_error(ActiveRecord::ConnectionFailed)
  end

  it "raises when the connection is lost on the list of views" do
    lost = double(pool: nil, collections: ["x_view"], execute: [], indexes: [], show_indexes: [])
    allow(lost).to receive(:execute_nodedb).with("SHOW MATERIALIZED VIEWS")
      .and_raise(ActiveRecord::ConnectionFailed, "server closed the connection")
    stream = StringIO.new

    expect { described_class.new(lost).tables(stream) }
      .to raise_error(ActiveRecord::ConnectionFailed)
    expect(stream.string).to be_empty
  end
end
