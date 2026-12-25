require "spec_helper"

# The effect of a row policy on a second login. A superuser bypasses policies.
RSpec.describe "Row policy helpers", :integration do
  %w[pg native].each do |transport|
    context "over #{transport}" do
      let(:conn) { ActiveRecord::Base.connection }
      let(:suffix) { SecureRandom.hex(4) }
      let(:name) { "kept_dump_rls_#{suffix}" }
      let(:user) { "rls_login_#{suffix}" }
      let(:policy) { "own rows #{suffix}" }

      let(:login) do
        password = SecureRandom.hex(16)
        conn.execute("CREATE USER #{user} WITH PASSWORD '#{password}' ROLE readwrite")
        config = ActiveRecord::Base.connection_db_config.configuration_hash
        ActiveRecord::ConnectionAdapters::NodedbAdapter.new(config.merge(username: user, password: password))
      end

      # The helpers run over the transport under test. Every other spec expects pgwire.
      around do |example|
        if NODEDB_AVAILABLE
          config = ActiveRecord::Base.connection_db_config.configuration_hash
          port = (transport == "native") ? NodedbHelper::NATIVE_PORT : config[:port]
          ActiveRecord::Base.establish_connection(config.merge(transport: transport, port: port))
        end
        example.run
      ensure
        NodedbHelper.connect! if NODEDB_AVAILABLE
      end

      before do
        conn.create_collection(name, engine: :document_strict) do |t|
          t.column :id, "TEXT PRIMARY KEY"
          t.column :owner, "TEXT"
        end
        insert(conn, "mine", user)
        insert(conn, "theirs", "other")
      end

      after do
        login.disconnect!
      ensure
        # A login that cannot be created must not leave a policy behind.
        [policy, "second #{suffix}"].each do |each_policy|
          conn.execute(%(DROP RLS POLICY IF EXISTS "#{each_policy}" ON "#{name}"))
        end
        conn.drop_collection(name, if_exists: true)
        conn.execute("DROP USER IF EXISTS #{user}")
      end

      def insert(connection, id, owner)
        connection.execute("INSERT INTO #{name} (id, owner) VALUES ('#{id}', '#{owner}')")
      end

      def ids(connection) = connection.select_rows("SELECT id FROM #{name}").flatten.sort

      def names
        conn.execute_nodedb("SHOW RLS POLICIES").to_a.select { |row| row["collection"] == name }.map { |row| row["name"] }
      end

      def create(**options)
        conn.create_rls_policy(policy, on: name, using: "owner = $auth.username", **options)
      end

      it "limits the rows of a second login, until the drop" do
        expect([conn, login].map { |each| each.send(:native_transport?) }).to all(be(transport == "native"))
        expect(ids(login)).to eq(%w[mine theirs])

        create

        expect(ids(login)).to eq(%w[mine])
        expect(ids(conn)).to eq(%w[mine theirs])
        expect { insert(login, "forged", "other") }.to raise_error(ActiveRecord::StatementInvalid, /RLS write policy/)
        expect(ids(conn)).to eq(%w[mine theirs])

        conn.drop_rls_policy(policy, on: name)

        expect(ids(login)).to eq(%w[mine theirs])
      end

      it "leaves reads open with for: :write" do
        create(for: :write)

        expect(ids(login)).to eq(%w[mine theirs])
        expect { insert(login, "forged", "other") }.to raise_error(ActiveRecord::StatementInvalid, /RLS write policy/)
      end

      it "narrows a permissive policy with restrictive: true" do
        create(for: :read)
        conn.create_rls_policy("second #{suffix}", on: name, using: "id != 'mine'", for: :read, restrictive: true)

        expect(ids(login)).to eq([])
      end

      it "accepts an existing and a missing policy with the if_ options" do
        create
        create(if_not_exists: true)
        conn.drop_rls_policy(policy, on: name, if_exists: true)

        expect { conn.drop_rls_policy(policy, on: name, if_exists: true) }.not_to raise_error
        expect { conn.drop_rls_policy(policy, on: name) }.to raise_error(ActiveRecord::StatementInvalid, /not found/)
      end

      it "leaves no policy after a transaction rollback" do
        conn.transaction do
          create
          raise ActiveRecord::Rollback
        end

        expect(names).to eq([])
        expect(ids(login)).to eq(%w[mine theirs])
      end
    end
  end
end

# Needs no daemon.
RSpec.describe ActiveRecord::ConnectionAdapters::Nodedb::SchemaStatements do
  let(:conn) { ActiveRecord::ConnectionAdapters::NodedbAdapter.allocate }

  before { expect(conn).not_to receive(:execute_nodedb) }

  it "refuses a for: that is not :read, :write or :all" do
    [:delete, "read", nil].each do |value|
      expect { conn.create_rls_policy("p", on: "t", using: "true", for: value) }
        .to raise_error(ArgumentError, /:read, :write or :all/)
    end
  end

  it "refuses a blank using:" do
    [nil, "", "  "].each do |value|
      expect { conn.create_rls_policy("p", on: "t", using: value) }.to raise_error(ArgumentError, /using:/)
    end
  end
end

# Needs no daemon.
RSpec.describe ActiveRecord::ConnectionAdapters::Nodedb::SchemaStatements, "row policy SQL" do
  let(:conn) { ActiveRecord::ConnectionAdapters::NodedbAdapter.allocate }

  it "quotes both names and keeps their case" do
    expect(conn).to receive(:execute_nodedb).with(%(CREATE RLS POLICY "P" ON "My Notes" FOR ALL USING (true)))

    conn.create_rls_policy(:P, on: "My Notes", using: "true")
  end

  it "drops with every argument that a create can carry" do
    expect(conn).to receive(:execute_nodedb).with(%(DROP RLS POLICY "p" ON "t"))

    conn.drop_rls_policy("p", on: "t", using: "true", for: :read, restrictive: true, if_not_exists: true)
  end

  it "refuses a misspelled keyword of a drop" do
    expect(conn).not_to receive(:execute_nodedb)

    expect { conn.drop_rls_policy("p", on: "t", usng: "true") }.to raise_error(ArgumentError, /usng/)
  end
end
