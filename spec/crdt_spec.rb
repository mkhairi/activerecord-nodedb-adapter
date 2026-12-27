require "spec_helper"
require "active_record/connection_adapters/nodedb_adapter"

RSpec.describe "CRDT collections" do
  refused = "write refused without applying, retry: "
  rolled_back = "#{refused}the committed redo record failed part way through its install and every write of it was rolled back: "

  describe "error classes (no daemon)" do
    def translated(text, sqlstate: "40001")
      result = Struct.new(:code) { def error_field(field) = (code if field == PG::PG_DIAG_SQLSTATE) }.new(sqlstate)
      ActiveRecord::ConnectionAdapters::NodedbAdapter.new({adapter: "nodedb"})
        .send(:translate_exception, PG::Error.new(text, result: result), message: text, sql: nil, binds: [])
    end

    ["ERROR:  ", "40001: transaction commit failed: "].each do |prefix|
      it "maps a unique violation after #{prefix.inspect} to RecordNotUnique" do
        text = %(#{prefix}#{rolled_back}RejectedConstraint { constraint: "unique", detail: "value 'x'" }\n)

        expect(translated(text)).to be_an_instance_of(ActiveRecord::RecordNotUnique)
        expect(translated(text, sqlstate: "40P01")).to be_an_instance_of(ActiveRecord::Deadlocked)
      end

      it "keeps SerializationFailure for other text after #{prefix.inspect}" do
        value = 'RejectedConstraint { constraint: "unique", detail: "x" }'
        [
          "#{refused}another transaction committed first",
          %(#{rolled_back}RejectedConstraint { constraint: "check", detail: "value 'x'" }),
          # A value that the user chose, in the detail text and in a document id.
          %(#{rolled_back}RejectedConstraint { constraint: "check", detail: "value '#{value}'" }),
          "#{refused}delta for notes/#{value} violates not_null, nothing was applied",
          "#{refused}delta for notes/\n#{prefix}#{rolled_back}#{value} violates not_null"
        ].each do |text|
          expect(translated(prefix + text)).to be_an_instance_of(ActiveRecord::SerializationFailure), text
        end
      end
    end
  end

  def self.connect(transport)
    uri = URI.parse(NodedbHelper::NODEDB_URL)
    ActiveRecord::Base.establish_connection(
      adapter: "nodedb", host: uri.host,
      port: (transport == "native") ? NodedbHelper::NATIVE_PORT : (uri.port || 6432),
      database: NodedbHelper::NODEDB_DATABASE, username: uri.user, password: uri.password, transport: transport
    )
  end

  %w[pg native].each do |transport|
    context "over #{transport}", :integration do
      before(:all) do
        next unless NODEDB_AVAILABLE

        self.class.parent_groups[1].connect(transport)
      end

      after(:all) { NodedbHelper.connect! if NODEDB_AVAILABLE }

      let(:conn) { ActiveRecord::Base.connection }
      let(:table) { "kept_dump_crdt_#{SecureRandom.hex(4)}" }
      let(:model) do
        t = table
        Class.new(ActiveRecord::Base) do
          self.table_name = t
          self.primary_key = "id"
          def self.name = "CrdtRow"
        end
      end

      before do
        conn.create_collection(table, engine: :document_strict, engine_options: {crdt: true}) do |t|
          t.text :id, primary_key: true
          t.text :title
          t.text :body
          t.integer :n
        end
      end

      after { purge(table) }

      def purge(name)
        conn.execute("DROP COLLECTION IF EXISTS #{name} PURGE")
      end

      def rows = model.order(:id).pluck(:id, :title, :body)

      it "raises RecordNotUnique for a unique violation, and rolls back the transaction" do
        conn.add_index(table, :title, unique: true)
        model.create!(id: "1", title: "taken")
        second = model.create!(id: "2", title: "free")

        expect { model.create!(id: "3", title: "taken") }.to raise_error(ActiveRecord::RecordNotUnique)
        expect { second.update!(title: "taken") }.to raise_error(ActiveRecord::RecordNotUnique)
        expect {
          model.transaction do
            model.create!(id: "4", title: "other")
            model.create!(id: "5", title: "taken")
          end
        }.to raise_error(ActiveRecord::RecordNotUnique)
        expect(rows).to eq([["1", "taken", nil], ["2", "free", nil]])
      end

      it "creates, finds, updates, rolls back and destroys rows" do
        model.create!(id: "1", title: "a", body: "b")
        model.find("1").update!(title: "c")
        expect(model.where(id: "1").update_all(n: 2)).to eq(1)
        expect(model.where(title: "c").pluck(:id, :body, :n)).to eq([["1", "b", 2]])

        model.transaction do
          model.create!(id: "2")
          raise ActiveRecord::Rollback
        end
        expect(model.pluck(:id)).to eq(["1"])

        model.find("1").destroy
        expect(model.count).to eq(0)
      end

      it "replaces the whole row for create! and insert_all! with an id that exists" do
        model.create!(id: "1", title: "a", body: "b")
        model.create!(id: "1", title: "c")
        expect(rows).to eq([["1", "c", nil]])

        model.find("1").update!(body: "d")
        model.insert_all!([{id: "1", title: "e"}, {id: "2", title: "f"}])
        expect(rows).to eq([["1", "e", nil], ["2", "f", nil]])
      end

      it "refuses insert, insert_all, upsert and upsert_all" do
        %i[insert upsert].each do |write|
          expect { model.public_send(write, {id: "1", title: "a"}) }.to raise_error(ActiveRecord::StatementInvalid, /not supported/)
          expect { model.public_send(:"#{write}_all", [{id: "1", title: "a"}]) }.to raise_error(ActiveRecord::StatementInvalid, /not supported/)
        end
        expect(model.count).to eq(0)
      end

      it "updates and deletes many rows only by primary key" do
        %w[1 2].each { |id| model.create!(id: id, title: "a", n: 1) }

        by_key = [ActiveRecord::StatementInvalid, /target rows by primary key/]
        [model, model.where(title: "a")].each do |scope|
          expect { scope.update_all(title: "b") }.to raise_error(*by_key)
          expect { scope.delete_all }.to raise_error(*by_key)
        end
        expect { model.find("1").increment!(:n) }.to raise_error(ActiveRecord::StatementInvalid, /non-literal/)
        expect { model.update_counters("1", n: 1) }.to raise_error(ActiveRecord::StatementInvalid, /non-literal/)
        expect(model.order(:id).pluck(:title, :n)).to eq([["a", 1], ["a", 1]])

        expect(model.where(id: %w[1 2]).update_all(title: "b")).to eq(2)
        expect(model.where(id: %w[1 2]).delete_all).to eq(2)
      end

      it "refuses create! without an id" do
        expect { model.create!(title: "a") }.to raise_error(ActiveRecord::NotNullViolation)

        schemaless = "#{table}_s"
        conn.create_collection(schemaless, engine_options: {crdt: true})
        notes = Class.new(ActiveRecord::Base) do
          self.table_name = schemaless
          self.primary_key = "id"
          def self.name = "CrdtNote"
        end
        expect { notes.create! }.to raise_error(ActiveRecord::StatementInvalid, /RETURNING/)
      ensure
        purge(schemaless) if schemaless
      end

      it "is refused on a KV collection" do
        expect { conn.create_kv("#{table}_kv", engine_options: {crdt: true}) }
          .to raise_error(ActiveRecord::StatementInvalid, /only supported on document collections|unknown WITH option 'crdt'/)
      end

      describe "the schema dump" do
        let(:other) { "#{table}_b" }

        after { purge(other) }

        def section(name, connection = conn)
          stream = StringIO.new
          connection.create_schema_dumper({}).dump(stream)
          stream.string[/^  create_\w+ "#{name}".*?\n\n/m]
        end

        # Only a CRDT collection takes a second row with the same key.
        def takes_same_key?(name)
          conn.execute("INSERT INTO #{name} (id) VALUES ('same')")
          conn.execute("INSERT INTO #{name} (id) VALUES ('same')")
          true
        rescue ActiveRecord::RecordNotUnique
          false
        end

        it "keeps the option of a strict collection through a load" do
          dumped = section(table)
          expect(dumped).to start_with(%(  create_document_strict "#{table}", engine_options: {crdt: true} do |t|\n))

          purge(table)
          conn.instance_eval(dumped)

          expect(section(table)).to eq(dumped)
          expect(takes_same_key?(table)).to be(true)
        end

        it "keeps the option of a schemaless collection through a load" do
          conn.create_collection(other, engine_options: {crdt: true})
          dumped = section(other)
          expect(dumped).to eq(%(  create_collection "#{other}", engine_options: {crdt: true}\n\n))

          purge(other)
          conn.instance_eval(dumped)

          expect(section(other)).to eq(dumped)
          expect(takes_same_key?(other)).to be(true)
        end

        it "keeps the option beside bitemporal, with a key of another name, in a transaction" do
          conn.create_collection(other, engine: :document_strict, engine_options: {crdt: true}, bitemporal: true) do |t|
            t.text :code, primary_key: true
          end

          dumped = conn.transaction { section(other) }
          expect(dumped).to start_with(%(  create_document_strict "#{other}", engine_options: {crdt: true}, bitemporal: true do |t|\n))
        end

        it "gives a plain collection no option" do
          conn.create_collection(other, engine: :document_strict) { |t| t.text :id, primary_key: true }
          expect(section(other)).to start_with(%(  create_document_strict "#{other}" do |t|\n))
          expect(takes_same_key?(other)).to be(false)

          purge(other)
          conn.create_collection(other)
          expect(section(other)).to eq(%(  create_collection "#{other}"\n\n))
        end

        it "leaves the option out, without an error, for a collection that has no key" do
          conn.create_collection(other, engine: :document_strict, engine_options: {crdt: true}) { |t| t.text :title }

          expect(section(other)).to start_with(%(  create_document_strict "#{other}" do |t|\n))
        end

        it "leaves the option out, without an error, for a user who cannot write" do
          user = "crdt_reader_#{SecureRandom.hex(4)}"
          password = SecureRandom.hex(16)
          conn.execute("CREATE USER #{user} WITH PASSWORD '#{password}' ROLE readonly")
          config = ActiveRecord::Base.connection_db_config.configuration_hash
          reader = ActiveRecord::ConnectionAdapters::NodedbAdapter.new(config.merge(username: user, password: password))

          expect(section(table, reader)).to start_with(%(  create_document_strict "#{table}" do |t|\n))
        ensure
          reader&.disconnect!
          conn.execute("DROP USER #{user}")
        end
      end
    end
  end
end
