require "spec_helper"
require "tmpdir"
require "rails/generators"
require "generators/nodedb/collection/collection_generator"

RSpec.describe "Reversible migration helpers", :integration do
  def self.connect(transport)
    uri = URI.parse(NodedbHelper::NODEDB_URL)
    ActiveRecord::Base.establish_connection(
      adapter: "nodedb", host: uri.host,
      port: (transport == "native") ? NodedbHelper::NATIVE_PORT : (uri.port || 6432),
      database: NodedbHelper::NODEDB_DATABASE, username: uri.user, password: uri.password, transport: transport
    )
  end

  %w[pg native].each do |transport|
    context "over #{transport}" do
      before(:all) do
        next unless NODEDB_AVAILABLE

        self.class.parent_groups[1].connect(transport)
      end

      after(:all) { NodedbHelper.connect! if NODEDB_AVAILABLE }

      let(:conn) { ActiveRecord::Base.connection }
      let(:suffix) { SecureRandom.hex(4) }
      let(:name) { "kept_dump_rev_#{suffix}" }
      let(:version) { 20261225000001 }

      after do
        if conn.execute_nodedb("SHOW COLLECTIONS").any? { |row| row["name"] == name && row["partition_strategy"] == "array" }
          conn.drop_array(name)
        else
          begin
            conn.execute("DROP COLLECTION #{name} PURGE")
          rescue ActiveRecord::StatementInvalid
            nil # an array, or never created
          end
        end
      end

      def with_context(dir)
        verbose = ActiveRecord::Migration.verbose
        ActiveRecord::Migration.verbose = false
        pool = ActiveRecord::Base.connection_pool
        context = ActiveRecord::MigrationContext.new(dir, pool.schema_migration, pool.internal_metadata)
        context.schema_migration.create_table
        yield context
      ensure
        context.migrations.each { |migration| context.schema_migration.delete_version(migration.version.to_s) }
        conn.execute("DELETE FROM ar_internal_metadata WHERE id = 'environment'")
        ActiveRecord::Migration.verbose = verbose
      end

      def with_migration(body, &block)
        file = "spec_reversible_#{suffix}"
        Dir.mktmpdir do |dir|
          File.write(File.join(dir, "#{version}_#{file}.rb"), <<~RUBY)
            class #{file.camelize} < ActiveRecord::Migration[#{ActiveRecord::Migration.current_version}]
              #{body}
            end
          RUBY
          with_context(dir, &block)
        end
      end

      def index_names
        conn.show_indexes(name).map { |row| row["index_name"] }.sort
      end

      def create_strict
        conn.create_collection(name, engine: :document_strict) do |t|
          t.column :id, "TEXT PRIMARY KEY"
          t.text :body
          t.vector :emb, dim: 3
        end
      end

      {
        "create_collection" => "{ |t| t.text :body }",
        "create_timeseries" => %({ |t| t.column :timestamp, "TIMESTAMP TIME_KEY" }),
        "create_kv" => "",
        "create_columnar" => "{ |t| t.text :body }",
        "create_spatial" => "{ |t| t.geometry :geom }",
        "create_document_strict" => ", bitemporal: true, &->(t) { t.text :body }",
        "create_fts" => ", fulltext: [:body], &->(t) { t.text :body }",
        "create_array" => ", dims: {x: 0..9}, attrs: {v: :float64}, tile_extents: [5]",
        "create_table" => %(, engine: :document_strict, &->(t) { t.column :id, "TEXT PRIMARY KEY" })
      }.each do |helper, arguments|
        it "drops what #{helper} made" do
          call = arguments.start_with?("{") ? "#{helper}(#{name.inspect}) #{arguments}" : "#{helper}(#{name.inspect}#{arguments})"
          # NodeDB refuses CREATE ARRAY in a transaction.
          no_transaction = "disable_ddl_transaction!\n" if helper == "create_array"
          with_migration("#{no_transaction}def change = #{call}") do |context|
            context.migrate
            expect(conn.collections).to include(name)

            context.rollback
            expect(conn.collections).not_to include(name)
            expect(context.get_all_versions).not_to include(version)
          end
        end
      end

      {
        "create_vector_index" => "column: :emb, dim: 3, metric: :l2",
        "create_fulltext_index" => "column: :body"
      }.each do |helper, arguments|
        it "drops what #{helper} made" do
          create_strict

          with_migration("def change = #{helper}(:ix_#{suffix}, on: #{name.inspect}, #{arguments})") do |context|
            context.migrate
            expect(index_names).to eq(["ix_#{suffix}"])

            context.rollback
            expect(index_names).to eq([])
            expect(conn.collections).to include(name)
          end
        end
      end

      it "rolls back a collection with its indexes, and the up runs again after a purge" do
        body = <<~RUBY
          def change
            create_document_strict(#{name.inspect}) do |t|
              t.column :id, "TEXT PRIMARY KEY"
              t.text :body
              t.vector :emb, dim: 3
            end
            create_vector_index(:v_#{suffix}, on: #{name.inspect}, column: :emb, dim: 3, metric: :l2)
            create_fulltext_index(:f_#{suffix}, on: #{name.inspect}, column: :body)
            add_index(#{name.inspect}, :body, name: "b_#{suffix}")
          end
        RUBY
        with_migration(body) do |context|
          indexes = %w[b f v].map { |kind| "#{kind}_#{suffix}" }
          context.migrate
          expect(index_names).to eq(indexes)

          context.rollback
          expect(conn.collections).not_to include(name)

          conn.execute("DROP COLLECTION #{name} PURGE")
          context.migrate
          expect(index_names).to eq(indexes)
        end
      end

      it "drops a collection that a revert block in `up` creates" do
        create_strict

        with_migration("def up = revert { create_collection(#{name.inspect}) }\ndef down = nil") do |context|
          context.migrate
          expect(conn.collections).not_to include(name)
        end
      end

      it "creates in a revert of a revert, with the options and the block" do
        body = <<~RUBY
          def up
            revert { revert { create_document_strict(#{name.inspect}, bitemporal: true) { |t| t.text :body } } }
          end

          def down = nil
        RUBY
        with_migration(body) do |context|
          context.migrate
          expect(conn.select_rows("DESCRIBE #{name}").map(&:first)).to include("body")
          expect(conn.select_rows("SELECT * FROM #{name} FOR SYSTEM_TIME AS OF 1")).to eq([])
        end
      end

      it "rolls back the migration that nodedb:collection generates" do
        Dir.mktmpdir do |dir|
          Nodedb::Generators::CollectionGenerator.start(
            [name, "title:text", "embedding:vector{3}", "--engine=document_strict", "--quiet"], destination_root: dir
          )
          with_context(File.join(dir, "db/migrate")) do |context|
            context.migrate
            expect(conn.collections).to include(name)

            context.rollback
            expect(conn.collections).not_to include(name)
          end
        end
      end

      describe "row policies" do
        let(:policy) { "own rows #{suffix}" }

        # NodeDB refuses DROP COLLECTION while a policy is on it.
        after { conn.execute(%(DROP RLS POLICY IF EXISTS "#{policy}" ON "#{name}")) }

        def policies
          conn.execute_nodedb("SHOW RLS POLICIES").to_a
            .select { |row| row["collection"] == name }
            .map { |row| row.values_at("name", "type", "mode") }
        end

        let(:arguments) { %(#{policy.inspect}, on: #{name.inspect}, using: "id = $auth.username", for: :read, restrictive: true) }

        it "drops what create_rls_policy made" do
          create_strict

          with_migration("def change = create_rls_policy(#{arguments})") do |context|
            context.migrate
            expect(policies).to eq([[policy, "Read", "Restrictive"]])

            context.rollback
            expect(policies).to eq([])
          end
        end

        it "creates again what drop_rls_policy removed with using:" do
          create_strict
          conn.create_rls_policy(policy, on: name, using: "id = $auth.username", for: :read, restrictive: true)

          with_migration("def change = drop_rls_policy(#{arguments}, if_exists: true)") do |context|
            context.migrate
            expect(policies).to eq([])

            context.rollback
            expect(policies).to eq([[policy, "Read", "Restrictive"]])
          end
        end

        it "raises on a rollback of drop_rls_policy without using:" do
          create_strict
          conn.create_rls_policy(policy, on: name, using: "id = $auth.username")

          with_migration("def change = drop_rls_policy(#{policy.inspect}, on: #{name.inspect})") do |context|
            context.schema_migration.create_version(version.to_s)

            expect { context.rollback }.to raise_error(StandardError) do |error|
              expect(error.cause).to be_a(ActiveRecord::IrreversibleMigration)
              expect(error.cause.message).to include("drop_rls_policy", "using:")
            end
            expect(policies).to eq([[policy, "All", "Permissive"]])
          end
        end
      end

      {
        "drop_collection" => ->(name, _) { "drop_collection(#{name.inspect})" },
        "drop_vector_index" => ->(_, suffix) { "drop_vector_index(:v_#{suffix})" },
        "drop_fulltext_index" => ->(_, suffix) { "drop_fulltext_index(:f_#{suffix})" },
        "drop_array" => ->(name, _) { "drop_array(#{name.inspect})" },
        "execute_nodedb" => ->(name, _) { "execute_nodedb('DROP COLLECTION #{name}')" }
      }.each do |helper, call|
        it "raises on a rollback of #{helper} and drops nothing" do
          create_strict
          conn.create_vector_index("v_#{suffix}", on: name, column: :emb, dim: 3)
          conn.create_fulltext_index("f_#{suffix}", on: name, column: :body)
          # The create comes last, so its inverse is first in the rollback.
          body = "def change\n#{call.call(name, suffix)}\ncreate_fulltext_index(:f2_#{suffix}, on: #{name.inspect}, column: :id)\nend"

          with_migration(body) do |context|
            context.schema_migration.create_version(version.to_s)

            expect { context.rollback }.to raise_error(StandardError) do |error|
              expect(error.cause).to be_a(ActiveRecord::IrreversibleMigration)
              expect(error.cause.message).to include(helper, "`up` and `down`")
            end
            expect(index_names).to eq(["f_#{suffix}", "v_#{suffix}"])
            expect(context.get_all_versions).to include(version)
          end
        end
      end
    end
  end
end

# Needs no daemon.
RSpec.describe ActiveRecord::ConnectionAdapters::Nodedb::CommandRecorder do
  let(:nodedb) { ActiveRecord::ConnectionAdapters::NodedbAdapter.allocate }

  def recorder(delegate) = ActiveRecord::Migration::CommandRecorder.new(delegate)

  it "leaves the recorder of another adapter alone" do
    other = ActiveRecord::ConnectionAdapters::PostgreSQLAdapter.allocate

    expect(recorder(other).singleton_class.include?(described_class)).to be(false)
    expect(recorder(other)).not_to respond_to(:create_collection)
    expect(recorder(nil)).not_to respond_to(:create_collection)
    expect(recorder(nodedb)).to respond_to(:create_collection)
  end

  it "has an answer for every public create and drop helper" do
    helpers = ActiveRecord::ConnectionAdapters::Nodedb::SchemaStatements.instance_methods(false).grep(/\A(create|drop)_/)

    expect(described_class::INVERSES.keys + described_class::IRREVERSIBLE + described_class::ROW_POLICY).to include(*helpers)
  end

  it "keeps every argument of a row policy in its inverse" do
    options = {on: :t, using: "a = 1", for: :read, restrictive: true}
    recorded = recorder(nodedb)
    recorded.revert do
      recorded.create_rls_policy(:p, **options)
      recorded.drop_rls_policy(:q, **options, if_exists: true)
    end

    expect(recorded.commands.map { |command| command.first(2) })
      .to eq([[:create_rls_policy, [:q, options]], [:drop_rls_policy, [:p, options]]])
    expect(recorded.commands.map { |command| Hash.ruby2_keywords_hash?(command[1].last) }).to eq([true, true])
  end

  it "records keyword arguments and the block" do
    recorded = recorder(nodedb)
    block = proc {}
    recorded.create_vector_index(:i, on: :t, column: :c, dim: 3)
    recorded.create_kv(:k, bitemporal: false, &block)

    expect(recorded.commands).to eq([
      [:create_vector_index, [:i, {on: :t, column: :c, dim: 3}], nil],
      [:create_kv, [:k, {bitemporal: false}], block]
    ])
    expect(Hash.ruby2_keywords_hash?(recorded.commands[0][1].last)).to be(true)
  end
end
