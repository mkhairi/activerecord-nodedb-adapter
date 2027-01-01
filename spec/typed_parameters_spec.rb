require "spec_helper"

# NodeDB reads an untyped parameter as text, and text never equals a number. A
# schemaless field has no column type to convert it, so each bound value carries
# its own.
RSpec.describe "typed query parameters", :integration do
  let(:conn) { ActiveRecord::Base.connection }
  let(:coll) { "typed_params_#{SecureRandom.hex(4)}" }

  before do
    conn.create_collection(coll)
    tname = coll
    stub_const("TypedReading", Class.new(ActiveRecord::Base) do
      self.table_name = tname
      self.primary_key = "id"
      attribute :id, :string
      attribute :n, :integer
      attribute :f, :float
      attribute :d, :decimal
      attribute :ok, :boolean
      attribute :label, :string
    end)
  end

  after { conn.drop_collection(coll, if_exists: true) }

  def count_where(condition)
    conn.select_value("SELECT COUNT(*) FROM #{coll} WHERE #{condition}").to_i
  end

  def seed
    conn.execute("INSERT INTO #{coll} (id, n, f, d, ok, label) VALUES " \
      "('a', 5, 1.5, 2.5, true, '5'), ('b', 12, 3.5, 10.5, false, '12')")
  end

  it "finds numbers and booleans written as literals" do
    seed

    expect(TypedReading.where(n: 5).ids).to eq(["a"])
    expect(TypedReading.where(n: [5, 12]).count).to eq(2)
    expect(TypedReading.where(f: 1.5).ids).to eq(["a"])
    expect(TypedReading.where(d: BigDecimal("2.5")).ids).to eq(["a"])
    expect(TypedReading.where(ok: true).ids).to eq(["a"])
    expect(TypedReading.where(ok: false).ids).to eq(["b"])
    expect(TypedReading.where(label: "5").ids).to eq(["a"])
  end

  it "compares as numbers, not as text" do
    seed

    expect(TypedReading.where("n > ?", 10).ids).to eq(["b"])
    expect(TypedReading.where(n: 10..).ids).to eq(["b"])
    expect(TypedReading.where("d > ?", BigDecimal("9.5")).ids).to eq(["b"])
  end

  it "stores numbers and booleans, not their text" do
    TypedReading.create!(id: "a", n: 5, f: 1.5, d: BigDecimal("2.5"), ok: true, label: "5")

    expect(count_where("n = 5 AND f = 1.5 AND d = 2.5 AND ok = true AND label = '5'")).to eq(1)
    expect(TypedReading.find("a")).to have_attributes(n: 5, f: 1.5, d: BigDecimal("2.5"), ok: true, label: "5")

    TypedReading.find("a").update!(n: 12, ok: false)

    expect(count_where("n = 12 AND ok = false")).to eq(1)
  end

  # One SQL text can carry an integer in one call and text in the next.
  it "prepares one statement per set of parameter types" do
    seed
    by_label = ->(value) { TypedReading.where("label = ?", value).ids }
    by_n = ->(value) { TypedReading.where("n = ?", value).ids }
    prepared = -> { conn.select_value("SELECT 1") && conn.instance_variable_get(:@statements).length }
    before = prepared.call

    expect(by_n.call(5)).to eq(["a"])
    expect(by_n.call(5.0)).to eq(["a"])
    by_n.call("5") # the NodeDB build decides if text '5' equals 5
    expect(by_n.call(5)).to eq(["a"])
    expect(by_label.call("5")).to eq(["a"])
    expect(prepared.call - before).to eq(4)
  end

  it "keeps a nil parameter" do
    TypedReading.create!(id: "a", n: 5, label: "x")
    TypedReading.find("a").update!(n: nil)

    expect(TypedReading.where(n: nil).ids).to eq(["a"])
  end

  it "writes an integer to the columns of a strict collection" do
    strict = "#{coll}_strict"
    conn.create_collection(strict, engine: :document_strict, id: false) do |t|
      t.text :id, primary_key: true
      t.text :code
      t.integer :n
      t.float :f
      t.decimal :d
      t.boolean :ok
    end
    stub_const("TypedStrict", Class.new(ActiveRecord::Base) { self.table_name = strict })
    TypedStrict.create!(id: "a", n: 5, f: 2, d: 3, ok: true)

    expect(TypedStrict.where(n: 5, f: 2, d: 3, ok: true).ids).to eq(["a"])
    expect(TypedStrict.find("a")).to have_attributes(n: 5, f: 2.0, d: BigDecimal(3), ok: true)

    TypedStrict.find("a").update!(code: "5")
    expect(TypedStrict.where(code: 5).ids).to eq(["a"])
    expect { TypedStrict.where("code = ?", 5).to_a }.to raise_error(ActiveRecord::StatementInvalid, /text = integer/)
  ensure
    conn.drop_collection(strict, if_exists: true)
  end
end
