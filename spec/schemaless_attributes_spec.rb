require "spec_helper"

# A schemaless collection reports only `id` to DESCRIBE. Attributes the
# model declares beyond it must still reach INSERT and UPDATE (#237).
RSpec.describe "declared attributes on a schemaless collection", :integration do
  let(:conn) { ActiveRecord::Base.connection }
  let(:coll) { "sl_attr_#{SecureRandom.hex(4)}" }

  before do
    conn.create_collection(coll)
    tname = coll
    stub_const("SchemalessPerson", Class.new(ActiveRecord::Base) do
      self.table_name = tname
      self.primary_key = "id"
      attribute :id, :string
      attribute :name, :string
      attribute :tags, :json
    end)
  end

  after { conn.drop_collection(coll, if_exists: true) }

  def stored_name(id)
    conn.select_value("SELECT name FROM #{coll} WHERE id = #{conn.quote(id)}")
  end

  it "writes them on create" do
    SchemalessPerson.create!(id: "a", name: "Alice", tags: {"k" => 1})

    expect(stored_name("a")).to eq("Alice")
    expect(SchemalessPerson.find("a").tags).to eq("k" => 1)
  end

  it "leaves a select alias out of the write" do
    SchemalessPerson.create!(id: "a", name: "Alice")
    rec = SchemalessPerson.select("id, name, 'x' AS shout").find("a")
    rec[:shout] = "loud"
    rec.update!(name: "Alicia")

    expect(stored_name("a")).to eq("Alicia")
    expect(conn.select_value("SELECT shout FROM #{coll} WHERE id = 'a'")).to be_nil
  end

  it "writes a change to one of them on update" do
    SchemalessPerson.create!(id: "a", name: "Alice")
    SchemalessPerson.find("a").update!(name: "Alicia")

    expect(stored_name("a")).to eq("Alicia")
    expect(SchemalessPerson.where(name: "Alicia").pluck(:id)).to eq(["a"])
  end

  it "leaves a declared attribute out on a document_strict collection" do
    strict = "sl_strict_#{SecureRandom.hex(4)}"
    conn.create_collection(strict, engine: :document_strict, id: false) do |t|
      t.text :id, primary_key: true
      t.text :name
    end
    tname = strict
    stub_const("StrictThing", Class.new(ActiveRecord::Base) do
      self.table_name = tname
      self.primary_key = "id"
      attribute :scratch, :string
    end)

    inserts = []
    sub = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
      inserts << payload[:sql] if payload[:sql].start_with?("INSERT")
    end
    StrictThing.create!(id: "s", name: "S", scratch: "not stored")
    ActiveSupport::Notifications.unsubscribe(sub)

    expect(inserts.join).not_to include("scratch")
    expect(StrictThing.find("s").name).to eq("S")
  ensure
    conn.drop_collection(strict, if_exists: true)
  end
end
