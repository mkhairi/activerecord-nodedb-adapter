require "spec_helper"
require "tmpdir"

RSpec.describe "Index reflection", :integration do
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
      let(:table) { "kept_dump_ix_ix_#{suffix}" }
      let(:model) do
        t = table
        Class.new(ActiveRecord::Base) do
          self.table_name = t
          self.primary_key = "id"
          def self.name = "IndexedRow"
        end
      end

      def create_strict(name)
        conn.create_collection(name, engine: :document_strict) do |t|
          t.column :id, "TEXT PRIMARY KEY"
          t.text :a
          t.text :b
        end
      end

      def purge(name)
        conn.execute("DROP COLLECTION #{conn.quote_table_name(name)} PURGE")
      rescue ActiveRecord::StatementInvalid
        nil
      end

      def reflected(name)
        conn.indexes(name).map { |i| [i.name, i.columns, i.unique] }.sort_by(&:first)
      end

      def names(name)
        conn.show_indexes(name).map { |r| r["index_name"] }.sort
      end

      def with_migration(version, body, ddl_transaction: true)
        verbose = ActiveRecord::Migration.verbose
        ActiveRecord::Migration.verbose = false
        name = "spec_migration_#{version}_#{suffix}"
        Dir.mktmpdir do |dir|
          File.write(File.join(dir, "#{version}_#{name}.rb"), <<~RUBY)
            class #{name.camelize} < ActiveRecord::Migration[#{ActiveRecord::Migration.current_version}]
              #{"disable_ddl_transaction!" unless ddl_transaction}
              #{body}
            end
          RUBY
          pool = ActiveRecord::Base.connection_pool
          context = ActiveRecord::MigrationContext.new(dir, pool.schema_migration, pool.internal_metadata)
          begin
            context.schema_migration.create_table
            context.schema_migration.delete_version(version.to_s)
            yield context
          ensure
            context.schema_migration.delete_version(version.to_s)
            conn.execute("DELETE FROM ar_internal_metadata WHERE id = 'environment'")
          end
        end
      ensure
        ActiveRecord::Migration.verbose = verbose
      end

      def with_unique_index_migration(version, ddl_transaction: true, &block)
        body = %(def change = add_index("#{table}", :a, unique: true, name: "u_#{suffix}"))
        with_migration(version, body, ddl_transaction: ddl_transaction, &block)
      end

      def insert_duplicates
        conn.execute("INSERT INTO #{table} (id, a) VALUES ('1', 'x')")
        conn.execute("INSERT INTO #{table} (id, a) VALUES ('2', 'x')")
      end

      def queries
        seen = []
        subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") { |*, payload| seen << payload }
        yield
        seen
      ensure
        ActiveSupport::Notifications.unsubscribe(subscriber)
      end

      def dump
        stream = StringIO.new
        conn.create_schema_dumper({}).dump(stream)
        stream.string
      end

      def section(name)
        dump[/^  create_document_strict "#{name}".*?\n\n/m]
      end

      before { create_strict(table) }
      after { purge(table) }

      it "R1 reports each btree index with its column and unique flag, under SCHEMA" do
        conn.add_index(table, :a, name: "a_#{suffix}")
        conn.add_index(table, :b, name: "b_#{suffix}", unique: true)
        conn.create_fulltext_index("ft_#{suffix}", on: table, column: "a")

        indexes = nil
        seen = queries { indexes = conn.indexes(table) }

        expect(indexes).to all(be_a(ActiveRecord::ConnectionAdapters::IndexDefinition))
        expect(reflected(table)).to eq([["a_#{suffix}", ["a"], false], ["b_#{suffix}", ["b"], true]])
        expect(seen.map { |p| p[:name] }.uniq).to eq(["SCHEMA"])
      end

      it "R1 skips pg_constraint when the table has no btree index" do
        seen = queries { expect(conn.indexes(table)).to eq([]) }

        expect(seen.map { |p| p[:sql] }).to contain_exactly(start_with("SHOW INDEXES ON"))
      end

      it "R1 reads the indexes of a mixed-case collection" do
        mixed = "kept_dump_ix_Mix_#{suffix}"
        create_strict(conn.quote_table_name(mixed))
        conn.add_index(mixed, :a, name: "mix_#{suffix}", unique: true)

        expect(reflected(mixed)).to eq([["mix_#{suffix}", ["a"], true]])
      ensure
        purge(mixed)
      end

      it "R1 reads the indexes of a name that was soft-dropped and created again" do
        conn.add_index(table, :a, name: "a_#{suffix}", unique: true)
        conn.drop_collection(table)
        create_strict(table)
        conn.add_index(table, :a, name: "a_#{suffix}", unique: true)

        expect(reflected(table)).to eq([["a_#{suffix}", ["a"], true]])
      end

      it "R1 reads and dumps the index of a KV collection" do
        kv = "kept_dump_ix_kv_#{suffix}"
        conn.create_kv(kv, id: false) do |t|
          t.column :k, "TEXT PRIMARY KEY"
          t.text :a
        end
        conn.add_index(kv, :a, name: "kv_#{suffix}")

        expect(reflected(kv)).to eq([["kv_#{suffix}", ["a"], false]])
        expect(dump[/^  create_kv "#{kv}".*?\n\n/m]).to include(%(add_index "#{kv}", ["a"], name: "kv_#{suffix}"\n))
      ensure
        purge(kv)
      end

      it "R1 takes a Symbol and a quoted mixed-case table name" do
        mixed = "kept_dump_ix_Quoted_#{suffix}"
        create_strict(conn.quote_table_name(mixed))
        conn.add_index(mixed, :a, name: "q_#{suffix}", unique: true)
        conn.add_index(table, :a, name: "s_#{suffix}", unique: true)

        expect(reflected(table.to_sym)).to eq([["s_#{suffix}", ["a"], true]])
        expect(reflected(conn.quote_table_name(mixed))).to eq([["q_#{suffix}", ["a"], true]])
      ensure
        purge(mixed)
      end

      it "R1 inside a transaction, reads new indexes but only committed unique flags" do
        conn.add_index(table, :b, name: "was_#{suffix}", unique: true)
        conn.transaction do
          expect(reflected(table)).to eq([["was_#{suffix}", ["b"], true]])
          conn.add_index(table, :a, name: "new_#{suffix}", unique: true)
          conn.remove_index(table, name: "was_#{suffix}")
          conn.add_index(table, :b, name: "was_#{suffix}")

          expect(conn.index_exists?(table, :a)).to be(true)
          # Both wrong until COMMIT: pg_constraint does not see the open transaction.
          expect(reflected(table)).to eq([["new_#{suffix}", ["a"], false], ["was_#{suffix}", ["b"], true]])

          conn.remove_index(table, :a)
          expect(names(table)).to eq(["was_#{suffix}"])
        end

        expect(reflected(table)).to eq([["was_#{suffix}", ["b"], false]])
      end

      it "R1 inside a transaction, cannot read the indexes of a table created there" do
        fresh = "kept_dump_ix_tx_#{suffix}"
        conn.transaction do
          create_strict(fresh)
          conn.add_index(fresh, :a, name: "tx_#{suffix}", unique: true)

          expect { conn.index_exists?(fresh, :a) }
            .to raise_error(ActiveRecord::ActiveRecordError, /0 tables of that name. A table created in an open transaction/)
        end

        expect(reflected(fresh)).to eq([["tx_#{suffix}", ["a"], true]])
      ensure
        purge(fresh)
      end

      it "R1 does not take another tenant's unique index for this table's" do
        uri = URI.parse(NodedbHelper::NODEDB_URL)
        begin
          conn.show_tenant("spec_tenant")
        rescue ActiveRecord::StatementInvalid
          conn.execute("CREATE TENANT spec_tenant")
          conn.execute("CREATE USER t_spec_tenant PASSWORD 'spec-tenant-pw-1' TENANT spec_tenant")
          conn.execute("GRANT tenant_admin TO t_spec_tenant")
        end
        tenant = PG.connect(host: uri.host, port: uri.port || 6432, dbname: NodedbHelper::NODEDB_DATABASE,
          user: "t_spec_tenant", password: "spec-tenant-pw-1")
        other = "kept_dump_ix_ten_#{suffix}"
        tenant.exec("CREATE COLLECTION #{other} (id TEXT PRIMARY KEY, a TEXT) WITH (engine='document_strict')")
        tenant.exec("CREATE UNIQUE INDEX dup_#{suffix} ON #{other} (a)")
        conn.add_index(table, :a, name: "dup_#{suffix}")

        expect(reflected(table)).to eq([["dup_#{suffix}", ["a"], false]])

        # A same-named table: the catalogs cannot say which unique entry is ours.
        ambiguous = /cannot tell whether index "dup_#{suffix}".*Connect as a user of one tenant\./
        tenant.exec("CREATE COLLECTION #{table} (id TEXT PRIMARY KEY, a TEXT) WITH (engine='document_strict')")
        expect(reflected(table)).to eq([["dup_#{suffix}", ["a"], false]]) # neither unique

        tenant.exec("DROP INDEX dup_#{suffix}")
        tenant.exec("CREATE UNIQUE INDEX dup_#{suffix} ON #{table} (a)")
        expect { conn.indexes(table) }.to raise_error(ActiveRecord::ActiveRecordError, ambiguous) # theirs only

        # The remedy: the tenant's own session sees one table.
        stub_const("TenantRecord", Class.new(ActiveRecord::Base) { self.abstract_class = true })
        TenantRecord.establish_connection(
          conn.pool.db_config.configuration_hash.merge(username: "t_spec_tenant", password: "spec-tenant-pw-1")
        )
        begin
          expect(TenantRecord.connection.indexes(table).map { |i| [i.name, i.unique] }).to eq([["dup_#{suffix}", true]])
        ensure
          TenantRecord.remove_connection
        end

        conn.remove_index(table, name: "dup_#{suffix}")
        conn.add_index(table, :a, name: "dup_#{suffix}", unique: true)
        expect(reflected(table)).to eq([["dup_#{suffix}", ["a"], true]]) # both unique

        tenant.exec("DROP INDEX dup_#{suffix}")
        expect { conn.indexes(table) }.to raise_error(ActiveRecord::ActiveRecordError, ambiguous) # ours only
      ensure
        if tenant
          [other, table].each do |name|
            tenant.exec("DROP COLLECTION #{name} PURGE")
          rescue PG::Error
            nil
          end
          tenant.close
        end
      end

      it "R2 lets a pg_constraint error out" do
        conn.add_index(table, :a, unique: true)
        allow(conn).to receive(:query).and_call_original
        allow(conn).to receive(:query).with(/pg_constraint/, "SCHEMA").and_raise(ActiveRecord::StatementInvalid, "catalog down")

        expect { conn.indexes(table) }.to raise_error(ActiveRecord::StatementInvalid, "catalog down")
      end

      it "R3 returns [] for a missing table and raises other errors" do
        expect(conn.indexes("kept_dump_ix_nope_#{suffix}")).to eq([])
        expect { conn.indexes("a.b") }.to raise_error(ActiveRecord::StatementInvalid)
      end

      it "R3 leaves a transaction usable after table_exists? of a missing name" do
        conn.transaction do
          expect(conn.table_exists?("kept_dump_ix_nope_#{suffix}")).to be(false)
          conn.execute("INSERT INTO #{table} (id, a) VALUES ('1', 'x')")
          expect(conn.table_exists?("kept_dump_ix_nope_#{suffix}")).to be(false)
          expect(conn.table_exists?(table)).to be(true)
          conn.execute("INSERT INTO #{table} (id, a) VALUES ('2', 'x')")
        end

        expect(conn.select_values("SELECT id FROM #{table}").sort).to eq(["1", "2"])
      end

      it "R4 returns a nested field as an expression and leaves it out of the dump" do
        conn.execute(%(CREATE UNIQUE INDEX nest_#{suffix} ON #{table} ("a.b")))

        expect(reflected(table)).to eq([["nest_#{suffix}", "$.a.b", true]])
        expect(section(table)).to include(
          %(# unique btree index "nest_#{suffix}" on "#{table}" ("$.a.b") is not dumped)
        )
        expect(section(table)).not_to match(/^\s*add_index/)
      end

      it "R5 removes by column, by name, and with if_exists" do
        conn.add_index(table, :a)
        conn.add_index(table, :b, name: "b_#{suffix}", unique: true)

        conn.remove_index(table, :a)
        conn.remove_index(table, name: "b_#{suffix}")
        expect(names(table)).to eq([])

        conn.add_index(table, :a)
        conn.remove_index(table, :a, if_exists: true)
        conn.remove_index(table, :a, if_exists: true)
        conn.remove_index(table, name: "gone_#{suffix}", if_exists: true)
        expect(names(table)).to eq([])
      end

      it "R5 removes a fulltext index by name with if_exists" do
        conn.create_fulltext_index("ft_#{suffix}", on: table, column: "a")

        conn.remove_index(table, name: "ft_#{suffix}", if_exists: true)

        expect(names(table)).to eq([])
      end

      it "R5 drops a mixed-case name in its own letter case" do
        conn.add_index(table, :a, name: "Ix_#{suffix}")
        conn.add_index(table, :b, name: "ix_#{suffix}")

        conn.remove_index(table, name: "Ix_#{suffix}")

        expect(names(table)).to eq(["ix_#{suffix}"])
      end

      it "R5 refuses a name it cannot send bare, and sends no SQL for it" do
        ["has space_#{suffix}", "x_#{suffix}; DROP COLLECTION #{table}", "has-dash_#{suffix}", %(q"#{suffix}), "if"].each do |bad|
          seen = queries do
            expect { conn.remove_index(table, name: bad) }
              .to raise_error(ArgumentError, /cannot drop index #{Regexp.escape(bad.inspect)}/)
          end
          expect(seen.map { |p| p[:sql] }.grep(/\ADROP/)).to eq([])
        end
      end

      # Needs a server newer than 0.7.2: a failed unique index does not stay listed.
      it "R5 recovers from a failed unique add_index", :needs_unreleased_server do
        conn.execute("INSERT INTO #{table} (id, a) VALUES ('1', 'x')")
        conn.execute("INSERT INTO #{table} (id, a) VALUES ('2', 'x')")
        name = "u_#{suffix}"
        expect { conn.add_index(table, :a, unique: true, name: name) }.to raise_error(ActiveRecord::RecordNotUnique)

        expect(names(table)).to eq([])
        conn.execute("DELETE FROM #{table} WHERE id = '2'")
        conn.add_index(table, :a, unique: true, name: name)

        expect { conn.execute("INSERT INTO #{table} (id, a) VALUES ('3', 'x')") }.to raise_error(ActiveRecord::RecordNotUnique)
      end

      # Needs NodeDB 79440ea82 or newer: older builds raise at COMMIT and keep the version.
      it "R5 can run a migration again after its unique index fails", :needs_unreleased_server do
        insert_duplicates
        version = 20261224000001

        with_unique_index_migration(version) do |context|
          expect { context.migrate }.to raise_error(StandardError) { |e| expect(e.cause).to be_a(ActiveRecord::RecordNotUnique) }
          expect(context.get_all_versions).not_to include(version)
          expect(names(table)).to eq([])

          conn.execute("DELETE FROM #{table} WHERE id = '2'")
          context.migrate
          expect(context.get_all_versions).to include(version)
          expect(reflected(table)).to eq([["u_#{suffix}", ["a"], true]])
        end
      end

      # Needs a server newer than 0.7.2: a failed unique index does not stay listed.
      it "R5 can run a unique index migration again with disable_ddl_transaction!", :needs_unreleased_server do
        insert_duplicates
        version = 20261224000002

        with_unique_index_migration(version, ddl_transaction: false) do |context|
          expect { context.migrate }.to raise_error(StandardError) { |e| expect(e.cause).to be_a(ActiveRecord::RecordNotUnique) }
          expect(context.get_all_versions).not_to include(version)
          expect(names(table)).to eq([])

          conn.execute("DELETE FROM #{table} WHERE id = '2'")
          context.migrate
          expect(context.get_all_versions).to include(version)
          expect(reflected(table)).to eq([["u_#{suffix}", ["a"], true]])
        end
      end

      it "R5 needs disable_ddl_transaction! to create a rolled back collection again" do
        {20261224000003 => true, 20261224000004 => false}.each do |version, ddl_transaction|
          created = "kept_dump_ix_mig_#{version}_#{suffix}"
          body = <<~RUBY
            def up = create_collection("#{created}", engine: :document_strict) { |t| t.column :id, "TEXT PRIMARY KEY" }
            def down = drop_collection("#{created}")
          RUBY
          with_migration(version, body, ddl_transaction: ddl_transaction) do |context|
            context.migrate
            context.rollback

            if ddl_transaction
              expect { context.migrate }.to raise_error(StandardError) do |e|
                expect(e.cause).to be_an_instance_of(ActiveRecord::StatementInvalid)
                expect(e.cause.cause).to be_a(PG::Error)
                expect(e.cause.message).to include("soft-deleted", "UNDROP COLLECTION", "disable_ddl_transaction!")
              end
              expect(context.get_all_versions).not_to include(version)

              conn.execute("UNDROP COLLECTION #{created}")
            else
              context.migrate
            end
            expect(conn.collections).to include(created)
          end
        ensure
          purge(created)
        end
      end

      it "R6 answers index_exists?, index_name_exists? and add_index(if_not_exists:)" do
        expect(conn.index_exists?(table, :a)).to be(false)
        conn.add_index(table, :a, name: "a_#{suffix}")

        expect(conn.index_exists?(table, :a)).to be(true)
        expect(conn.index_exists?(table, :a, unique: true)).to be(false)
        expect(conn.index_exists?(table, :b)).to be(false)
        expect(conn.index_name_exists?(table, "a_#{suffix}")).to be(true)
        expect(conn.index_name_exists?(table, "b_#{suffix}")).to be(false)
        conn.add_index(table, :a, name: "a_#{suffix}", if_not_exists: true)
        expect(names(table)).to eq(["a_#{suffix}"])
      end

      it "R7 dumps indexes in name order, and a reload enforces uniqueness" do
        conn.add_index(table, :b, name: "z_#{suffix}", unique: true)
        conn.create_fulltext_index("f_#{suffix}", on: table, column: "a")
        conn.add_index(table, :a, name: "a_#{suffix}")

        dumped = section(table)
        expect(dumped.lines.map(&:strip).grep(/index/)).to eq([
          %(add_index "#{table}", ["a"], name: "a_#{suffix}"),
          %(create_fulltext_index "f_#{suffix}", on: "#{table}", column: "a"),
          %(add_index "#{table}", ["b"], name: "z_#{suffix}", unique: true)
        ])

        purge(table)
        conn.instance_eval(dumped)

        expect(section(table)).to eq(dumped)
        conn.execute("INSERT INTO #{table} (id, b) VALUES ('1', 'x')")
        expect { conn.execute("INSERT INTO #{table} (id, b) VALUES ('2', 'x')") }.to raise_error(ActiveRecord::RecordNotUnique)
      end

      it "R7 writes a comment for a btree index of a mixed-case table, and the dump loads" do
        # The dump reaches a mixed-case collection only beside a lower-case twin.
        mixed = "kept_dump_ix_Tw_#{suffix}"
        create_strict(conn.quote_table_name(mixed))
        create_strict(mixed.downcase)
        conn.add_index(mixed, :a, name: "tw_#{suffix}")

        dumped = section(mixed)

        expect(dumped).to include(%(# btree index "tw_#{suffix}" on "#{mixed}" ("$.a") is not dumped))
        purge(mixed)
        purge(mixed.downcase)
        expect { conn.instance_eval(dumped) }.not_to raise_error
      ensure
        purge(mixed)
        purge(mixed.downcase)
      end

      it "R7 writes a comment for an index it cannot recreate, and the dump loads" do
        conn.execute("CREATE COLLECTION #{table}_v (id TEXT PRIMARY KEY, t TEXT, emb VECTOR(3)) WITH (engine='document_strict')")
        conn.create_vector_index("vec_#{suffix}", on: "#{table}_v", column: "emb", dim: 3, metric: :l2)
        conn.execute(%(CREATE FULLTEXT INDEX "Ft_#{suffix}" ON #{table}_v (t)))
        conn.execute("CREATE SEARCH INDEX sr_#{suffix} ON #{table}_v FIELDS t, id")
        conn.execute("CREATE SPARSE INDEX sp_#{suffix} ON #{table}_v (s)")

        dumped = section("#{table}_v")

        expect(dumped).to include(%(# vector index "vec_#{suffix}" on "#{table}_v" ("emb") is not dumped))
        expect(dumped).to include("NodeDB reports its metric only when it holds a vector. After a schema load, run:")
        expect(dumped).to include(%(#   create_vector_index "vec_#{suffix}", on: "#{table}_v", column: "emb", dim: ..., metric: ...))
        expect(dumped).to include(%(# fulltext index "Ft_#{suffix}"), %(# fulltext index "sr_#{suffix}"), %(# sparse index "sp_#{suffix}"))
        expect(dumped).not_to match(/^\s*create_(vector|fulltext)_index/)
        purge("#{table}_v")
        expect { conn.instance_eval(dumped) }.not_to raise_error
      ensure
        purge("#{table}_v")
      end

      # Each name that create_vector_index takes, and what the server calls it.
      {cosine: "cosine", dot: "inner_product", euclidean: "l2", manhattan: "manhattan"}.each do |metric, dumped_metric|
        it "R7 dumps a #{metric} vector index that holds a vector, and a load makes the same index" do
          conn.execute("CREATE COLLECTION #{table}_v (id TEXT PRIMARY KEY, emb VECTOR(3)) WITH (engine='document_strict')")
          conn.create_vector_index("vec_#{suffix}", on: "#{table}_v", column: :emb, dim: 3, metric: metric)
          insert = "INSERT INTO #{table}_v (id, emb) VALUES ('a', ARRAY[1.0, 0.0, 0.0])"
          conn.execute(insert)

          dumped = section("#{table}_v")
          expect(dumped.lines).to include(
            %(  create_vector_index "vec_#{suffix}", on: "#{table}_v", column: "emb", dim: 3, metric: "#{dumped_metric}"\n)
          )

          purge("#{table}_v")
          conn.instance_eval(dumped)
          conn.execute(insert)
          expect(section("#{table}_v")).to eq(dumped)
        ensure
          purge("#{table}_v")
        end
      end

      it "R7 writes a comment for a vector index with parameters that create_vector_index cannot set" do
        conn.execute("CREATE COLLECTION #{table}_v (id TEXT PRIMARY KEY, emb VECTOR(3)) WITH (engine='document_strict')")
        conn.execute("CREATE VECTOR INDEX vec_#{suffix} ON #{table}_v (emb) METRIC l2 M 32 DIM 3")
        conn.execute("INSERT INTO #{table}_v (id, emb) VALUES ('a', ARRAY[1.0, 0.0, 0.0])")

        dumped = section("#{table}_v")

        expect(dumped).to include(%(is not dumped: create_vector_index cannot set hnsw_m "32".))
        expect(dumped).to include(%(  #   create_vector_index "vec_#{suffix}", on: "#{table}_v", column: "emb", dim: 3, metric: "l2"\n))
        expect(dumped).not_to match(/^\s*create_vector_index/)
      ensure
        purge("#{table}_v")
      end

      it "dumps a vector-engine collection that loads and dumps the same" do
        items = "kept_dump_ix_vec_#{suffix}"
        conn.create_collection(items, engine: :vector, engine_options: {vector_field: "embedding", dim: 3}) do |t|
          t.text :id, primary_key: true
          t.column :embedding, "VECTOR(3) NOT NULL"
          t.text :title
        end
        block = -> { dump[/^  # NodeDB does not report the metric[^\n]*\n  # payload_indexes of "#{items}".*?\n\n/m] }

        dumped = block.call
        expect(dumped).to include(
          %(  create_collection "#{items}", engine: :vector, engine_options: {vector_field: "embedding", dim: 3} do |t|\n)
        )

        purge(items)
        conn.instance_eval(dumped)
        expect(block.call).to eq(dumped)
        conn.execute("INSERT INTO #{items} (id, embedding) VALUES ('a', ARRAY[1.0, 0.0, 0.0])")
        expect(conn.select_rows("SELECT id FROM #{items}")).to eq([["a"]])
      ensure
        purge(items)
      end

      it "dumps the index of a vector-engine collection as a comment, and as a call after a row is stored" do
        items = "kept_dump_ix_veci_#{suffix}"
        conn.create_collection(items, engine: :vector, engine_options: {vector_field: "embedding", dim: 3}) do |t|
          t.text :id, primary_key: true
          t.vector :embedding, dim: 3
        end
        conn.create_vector_index("vec_#{suffix}", on: items, column: :embedding, dim: 3, metric: :l2)
        lines = -> { dump.lines.grep(/create_vector_index "vec_#{suffix}"/) }
        call = %(create_vector_index "vec_#{suffix}", on: "#{items}", column: "embedding", dim: )

        expect(lines.call).to eq(["  #   #{call}..., metric: ...\n"])

        conn.execute("INSERT INTO #{items} (id, embedding) VALUES ('a', ARRAY[1.0, 0.0, 0.0])")
        expect(lines.call).to eq([%(  #{call}3, metric: "l2"\n)])
      ensure
        purge(items)
      end

      it "dumps the same inside a transaction, with an empty vector index before another collection" do
        first, last = %w[a z].map { |part| "kept_dump_ix_tx_#{suffix}_#{part}" }
        conn.execute("CREATE COLLECTION #{first} (id TEXT PRIMARY KEY, emb VECTOR(3)) WITH (engine='document_strict')")
        conn.create_vector_index("vec_#{suffix}", on: first, column: :emb, dim: 3)
        create_strict(last)
        outside = dump

        expect(outside).to include(%(create_document_strict "#{first}"), %(create_document_strict "#{last}"))
        expect(conn.transaction { dump }).to eq(outside)
        # The transaction has a statement before the dump.
        expect(conn.transaction { conn.select_value("SELECT 1") && dump }).to eq(outside)
      ensure
        purge(first)
        purge(last)
      end

      it "dumps a comment for a vector-engine collection with two VECTOR columns, and for a view on it" do
        items = "kept_dump_ix_two_#{suffix}"
        conn.create_collection(items, engine: :vector, engine_options: {vector_field: "b", dim: 2}) do |t|
          t.text :id, primary_key: true
          t.vector :a, dim: 3
          t.vector :b, dim: 2
        end
        conn.execute("CREATE MATERIALIZED VIEW #{items}_mv ON #{items} AS SELECT id FROM #{items}")

        lines = dump.lines.grep(/#{items}/)

        expect(lines).to all(start_with("  #"))
        expect(lines.first).to start_with(%(  # vector collection "#{items}" is not dumped))
        expect(lines.join).to include(%(materialized view "#{items}_mv" on "#{items}" is not dumped))
      ensure
        conn.execute("DROP MATERIALIZED VIEW IF EXISTS #{items}_mv")
        purge(items)
      end

      it "R8 dumps a collection without CREATE INDEX support as before" do
        col = "kept_dump_ix_col_#{suffix}"
        conn.create_columnar(col, id: false) { |t| t.column :v, "INT" }

        expect(conn.indexes(col)).to eq([])
        expect(dump[/^  create_columnar "#{col}".*?\n\n/m]).to eq(
          %(  create_columnar "#{col}" do |t|\n    t.column :v, "INT"\n  end\n\n)
        )
      ensure
        purge(col)
      end

      it "R9 keeps insert_all and upsert_all without unique_by as before" do
        conn.add_index(table, :a, unique: true)

        model.insert_all([{id: "1", a: "x", b: "one"}])
        model.insert_all([{id: "1", a: "y", b: "two"}])
        model.upsert_all([{id: "1", a: "x", b: "three"}])

        expect(model.order(:id).pluck(:id, :a, :b)).to eq([["1", "x", "three"]])
        expect { model.insert_all([{id: "2", a: "x"}]) }.to raise_error(ActiveRecord::RecordNotUnique)
        expect { model.upsert_all([{id: "2", a: "x"}]) }.to raise_error(ActiveRecord::RecordNotUnique)
      end

      it "R9 lets NodeDB reject unique_by on a column that is not the key" do
        conn.add_index(table, :a, unique: true)

        %i[insert_all upsert_all].each do |write|
          expect { model.public_send(write, [{id: "1", a: "x"}], unique_by: :a) }.to raise_error do |error|
            expect(error.class).to eq(ActiveRecord::StatementInvalid)
            expect(error.message).to match(/ON CONFLICT/i)
          end
        end
      end

      it "R10 rejects duplicates on create and update, and skips the query for an unchanged value" do
        conn.add_index(table, :a, unique: true)
        model.validates_uniqueness_of(:a)
        first = model.create!(id: "1", a: "x")
        second = model.create!(id: "2", a: "y")

        dup = model.new(id: "3", a: "x")
        expect(dup.save).to be(false)
        expect(dup.errors[:a]).to eq(["has already been taken"])
        expect(second.update(a: "x")).to be(false)
        expect(second.errors[:a]).to eq(["has already been taken"])

        validator_queries = lambda do |record|
          queries { expect(record.valid?).to be(true) }.map { |p| p[:sql] }.grep(/\ASELECT 1 AS one/)
        end
        first.b = "changed"
        expect(validator_queries.call(first)).to eq([])
        first.a = "z"
        expect(validator_queries.call(first).size).to eq(1) # the pattern matches the query
      end
    end
  end
end
