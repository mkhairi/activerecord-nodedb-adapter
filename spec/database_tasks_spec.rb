require "spec_helper"
require "active_record/connection_adapters/nodedb/database_tasks"

RSpec.describe ActiveRecord::ConnectionAdapters::Nodedb::DatabaseTasks do
  subject(:tasks) { described_class.new(db_config) }

  let(:db_config) do
    ActiveRecord::DatabaseConfigurations::HashConfig.new("test", "primary", {adapter: "nodedb", database: "myapp"})
  end

  it "skips db:create and names the database to create by hand" do
    expect { tasks.create }.to output(/db:create skipped.*CREATE DATABASE myapp in psql/).to_stdout
  end

  it "skips db:drop" do
    expect { tasks.drop }.to output(/db:drop skipped: the adapter does not drop databases/).to_stdout
  end

  it "does not call the database a singleton" do
    expect do
      tasks.create
      tasks.drop
    end.not_to output(/singleton/).to_stdout
  end
end
