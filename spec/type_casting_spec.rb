require "spec_helper"
require "timeout"
require "active_record/connection_adapters/nodedb_adapter"

RSpec.describe "NodeDB type casting (no daemon)" do
  let(:conn) { ActiveRecord::Base.connection }
  let(:adapter_class) { ActiveRecord::ConnectionAdapters::NodedbAdapter }

  def reflect(rows)
    allow(conn).to receive(:query).with('DESCRIBE "things"', "SCHEMA").and_return(rows)
    conn.send(:reload_type_map)
    conn.columns("things").to_h { |c| [c.name, c] }
  end

  describe "attribute type registration" do
    it "registers :vector for attributes" do
      expect(ActiveRecord::Type.lookup(:vector, adapter: :nodedb))
        .to be_a(ActiveRecord::ConnectionAdapters::Nodedb::Type::Vector)
    end

    it "registers :geometry for attributes" do
      expect(ActiveRecord::Type.lookup(:geometry, adapter: :nodedb))
        .to be_a(ActiveRecord::ConnectionAdapters::Nodedb::Type::Geometry)
    end

    it "lets a model declare the README attribute" do
      expect {
        Class.new(ActiveRecord::Base) do
          def self.name = "DeclVector"
          self.table_name = "things"
          attribute :embedding, :vector
        end
      }.not_to raise_error
    end
  end

  describe "column reflection" do
    it "reflects a VECTOR column as :vector" do
      cols = reflect([["id", "TEXT PRIMARY KEY", "false"], ["emb", "VECTOR(3)", "true"], ["n", "INTEGER", "true"]])

      expect(cols["emb"].type).to eq(:vector)
      expect(cols["emb"].sql_type).to eq("VECTOR(3)")
      expect(cols["n"].type).to eq(:integer)
    end

    it "reflects a GEOMETRY column as :geometry" do
      cols = reflect([["id", "TEXT PRIMARY KEY", "false"], ["geom", "GEOMETRY", "true"]])

      expect(cols["geom"].type).to eq(:geometry)
    end

    it "casts a reflected vector from every rendering" do
      reflect([["id", "TEXT PRIMARY KEY", "false"], ["emb", "VECTOR(3)", "true"]])
      t = conn.send(:type_map).lookup(adapter_class::VECTOR_OID, -1, "VECTOR(3)")

      expect(t.dim).to eq(3)
      ["[0.5,1.5]", '["0.5","1.5"]', "{0.5,1.5}"].each do |s|
        expect(t.deserialize(s)).to eq([0.5, 1.5])
      end
    end
  end

  describe "DEFAULT reflection" do
    def default_of(type, nullable = "true")
      col = reflect([["id", "TEXT PRIMARY KEY", "false"], ["v", type, nullable]])["v"]
      # The value a model gets. ActiveRecord 8.1.4+ keeps Column#default as the raw string.
      [col.send(:cast_type).deserialize(col.default), col.default_function]
    end

    {
      "TEXT DEFAULT 'hey'" => "hey",
      "TEXT DEFAULT 'it''s'" => "it's",
      "TEXT DEFAULT ''" => "",
      "TEXT DEFAULT 'NOT NULL'" => "NOT NULL",
      "TEXT DEFAULT 'a''b DEFAULT c'" => "a'b DEFAULT c",
      "TEXT DEFAULT 'a'::text" => "a",
      "TEXT NOT NULL DEFAULT 'a'" => "a",
      "TEXT DEFAULT 'x' NOT NULL" => "x",
      "INT DEFAULT -7" => -7,
      "INT DEFAULT (7)" => 7,
      "FLOAT DEFAULT 1e3" => 1000.0,
      "BOOLEAN DEFAULT FALSE" => false,
      "TIMESTAMP DEFAULT '2020-01-01 00:00:00'" => Time.utc(2020, 1, 1)
    }.each do |type, value|
      it "reads the literal in #{type}" do
        expect(default_of(type)).to eq([value, nil])
      end
    end

    ["now()", "CURRENT_TIMESTAMP", "1 + 2", "nextval('t_v_seq')", "upper('x')"].each do |expr|
      it "reports #{expr} as a function default" do
        expect(default_of("BIGINT DEFAULT #{expr}")).to eq([nil, expr])
      end
    end

    it "reads an unbalanced quote string in linear time" do
      type = "TEXT DEFAULT '" + "''" * 5_000 + " x"
      expect(Timeout.timeout(5) { default_of(type) }).to eq([nil, nil])
    end

    it "reports no default for DEFAULT NULL or a bare type" do
      expect(default_of("TEXT DEFAULT NULL")).to eq([nil, nil])
      expect(default_of("TEXT NOT NULL", "false")).to eq([nil, nil])
    end
  end

  describe "Nodedb::Type::Json" do
    let(:json) { ActiveRecord::ConnectionAdapters::Nodedb::Type::Json.new }

    it "detects in-place edits" do
      raw = '{"a": 1}'
      v = json.deserialize(raw)
      v["b"] = 2

      expect(json.changed_in_place?(raw, v)).to be(true)
    end

    it "keeps unparseable stored text" do
      expect(json.deserialize("not json")).to eq("not json")
    end

    # The native transport sends a stored value already decoded.
    it "detects in-place edits of a decoded value" do
      raw = {"a" => [1]}
      v = json.deserialize(raw)
      v["a"] << 2

      expect([raw, json.changed_in_place?(raw, v)]).to eq([{"a" => [1]}, true])
    end

    it "detects in-place edits of unparseable stored text" do
      raw = +"not json"
      v = json.deserialize(raw)
      v << "!"

      expect([raw, json.changed_in_place?(raw, v)]).to eq(["not json", true])
    end

    it "parses an assigned JSON string" do
      expect(json.cast('{"x":1}')).to eq({"x" => 1})
    end

    it "encodes a plain String on write" do
      expect(json.serialize("hello")).to eq("\"hello\"")
    end
  end
end

RSpec.describe "In-place changes of a JSON column", :integration do
  let(:conn) { ActiveRecord::Base.connection }
  let(:name) { "test_adapter_json_#{SecureRandom.hex(4)}" }
  let(:model) do
    tname = name
    Class.new(ActiveRecord::Base) do
      self.table_name = tname
      def self.name = "TestJsonInPlace"
      store_accessor :payload, :colour
    end
  end

  after { conn.drop_collection(name, if_exists: true) }

  %w[pg native].each do |transport|
    context "over #{transport}" do
      before(:all) do
        next unless NODEDB_AVAILABLE

        NodedbHelper.connect!
        next if transport == "pg"

        config = ActiveRecord::Base.connection_db_config.configuration_hash
        ActiveRecord::Base.establish_connection(config.merge(transport: "native", port: NodedbHelper::NATIVE_PORT))
      end

      after(:all) { NodedbHelper.connect! if NODEDB_AVAILABLE }

      it "saves a nested Hash key, an Array push and a store_accessor write" do
        conn.execute("CREATE COLLECTION #{name} (id TEXT PRIMARY KEY, payload JSON) WITH (engine='document_strict')")
        model.create!(id: "a", payload: {"h" => {"k" => 1}, "list" => [1]})
        expected = {"h" => {"k" => 1}, "list" => [1]}

        record = model.find("a")
        expect([record.payload, record.changed?]).to eq([expected, false])

        record.payload["h"]["k"] = 2
        record.save!
        expected["h"]["k"] = 2
        expect(model.find("a").payload).to eq(expected)

        record = model.find("a")
        record.payload["list"] << 2
        record.save!
        expected["list"] << 2
        expect(model.find("a").payload).to eq(expected)

        record = model.find("a")
        record.colour = "red"
        record.save!
        expect(model.find("a").payload).to eq(expected.merge("colour" => "red"))
      end

      it "saves an in-place change of a declared :json attribute on a strict column" do
        conn.execute("CREATE COLLECTION #{name} (id TEXT PRIMARY KEY, payload JSON) WITH (engine='document_strict')")
        model.attribute :payload, :json
        model.create!(id: "a", payload: {"h" => {"k" => 1}})

        record = model.find("a")
        record.payload["h"]["k"] = 2
        record.save!

        expect(model.find("a").payload).to eq("h" => {"k" => 2})
      end

      it "saves an in-place change of a declared :json attribute on a schemaless collection" do
        conn.create_collection(name)
        model.primary_key = "id"
        model.attribute :id, :string
        model.attribute :payload, :json
        record = model.create!(id: "a", payload: {"h" => {"k" => 1}})

        record.payload["h"]["k"] = 2
        record.save!
        record = model.find("a")
        expect([record.payload, record.changed?]).to eq([{"h" => {"k" => 2}}, false])

        record.payload["h"]["k"] = 3
        record.save!
        expect(model.find("a").payload).to eq("h" => {"k" => 3})
      end

      it "reads unparseable stored text of a declared :json attribute as the String" do
        conn.create_collection(name)
        model.primary_key = "id"
        model.attribute :id, :string
        model.attribute :payload, :json
        conn.execute("INSERT INTO #{name} (id, payload) VALUES ('a', 'not json')")

        record = model.find("a")
        expect([record.payload, record.changed?]).to eq(["not json", false])

        record.payload << "!"
        record.save!
        expect(model.find("a").payload).to eq("not json!")
      end
    end
  end
end
