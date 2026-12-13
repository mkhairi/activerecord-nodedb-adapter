require "spec_helper"
require "securerandom"

RSpec.describe "create_array / drop_array", :integration do
  let(:conn) { ActiveRecord::Base.connection }
  let(:name) { "test_adapter_arr_#{SecureRandom.hex(4)}" }

  after { conn.drop_array(name, if_exists: true) }

  def describe_rows(name)
    conn.execute("DESCRIBE #{name}").to_a.to_h { |r| [r["field"], [r["type"], r["nullable"]]] }
  end

  it "creates an array from Range dims, String dims and attr types" do
    conn.create_array name,
      dims: {x: 0...10, y: "INT64 [-5..5]"},
      attrs: {v: :float64, tag: "STRING NOT NULL"},
      tile_extents: [5, 11],
      cell_order: :row_major

    rows = describe_rows(name)
    expect(rows["x"]).to eq(["INT64 DIM [0..9]", "false"])
    expect(rows["y"]).to eq(["INT64 DIM [-5..5]", "false"])
    expect(rows["v"]).to eq(["FLOAT64", "true"])
    expect(rows["tag"]).to eq(["STRING", "false"])
    expect(rows["__storage"].first).to eq("array")
    expect(rows["__tile_extents"].first).to eq("5, 11")
  end

  it "drops the array with drop_array, which DROP COLLECTION does not" do
    conn.create_array name, dims: {x: 0..9}, attrs: {v: :float64}, tile_extents: [5]
    conn.drop_collection(name, if_exists: true)
    expect(conn.collections).to include(name)

    conn.drop_array(name)

    expect(conn.collections).not_to include(name)
    expect { conn.drop_array(name, if_exists: true) }.not_to raise_error
  end
end
