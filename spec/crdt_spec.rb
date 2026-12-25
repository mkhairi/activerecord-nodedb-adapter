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
    end
  end
end
