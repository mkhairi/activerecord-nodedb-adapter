require "spec_helper"
require "timeout"

RSpec.describe "NodeDB::Graph.silence_libpq_noise" do
  it "matches every non-standard command tag and nothing else" do
    re = NodeDB::Graph::LIBPQ_NOISE_RE

    ["INSERT EDGE 1", "DELETE EDGE 1", "GRAPH TRAVERSE"].each do |tag|
      expect("could not interpret result from server: #{tag}").to match(re)
    end
    expect("some other libpq warning").not_to match(re)
  end

  it "returns the block's value" do
    expect(NodeDB::Graph.silence_libpq_noise { :ok }).to eq(:ok)
  end

  it "does not deadlock when the block writes more than the pipe capacity" do
    Timeout.timeout(10) do
      NodeDB::Graph.silence_libpq_noise { $stderr.write("x" * 200_000) }
    end
  end

  it "restores the original stderr after the block" do
    before_fd = $stderr.fileno
    NodeDB::Graph.silence_libpq_noise {}
    expect($stderr.fileno).to eq(before_fd)
    # and stderr still works:
    expect { warn "" }.not_to raise_error
  end

  it "survives concurrent invocations without detaching stderr" do
    threads = 8.times.map do
      Thread.new do
        NodeDB::Graph.silence_libpq_noise { $stderr.write("noise\n") }
      end
    end
    threads.each(&:join)
    expect { warn "" }.not_to raise_error
  end

  it "re-raises the block's exception" do
    expect {
      NodeDB::Graph.silence_libpq_noise { raise ArgumentError, "boom" }
    }.to raise_error(ArgumentError, "boom")
  end

  # rubocop:disable Style/GlobalStdStream
  context "when $stderr is a StringIO" do
    around do |example|
      original = $stderr
      $stderr = StringIO.new
      example.run
    ensure
      $stderr = original
    end

    it "returns the block's value" do
      expect(NodeDB::Graph.silence_libpq_noise { :ok }).to eq(:ok)
    end

    it "sends a real warning on fd 2 to $stderr and drops the noise" do
      NodeDB::Graph.silence_libpq_noise do
        STDERR.write("could not interpret result from server: INSERT EDGE\n")
        STDERR.write("a real warning\n")
      end

      expect($stderr.string).to eq("a real warning\n")
    end

    it "restores fd 2 after an exception" do
      before = STDERR.stat

      expect { NodeDB::Graph.silence_libpq_noise { raise ArgumentError, "boom" } }
        .to raise_error(ArgumentError, "boom")
      expect([STDERR.fileno, STDERR.stat.dev, STDERR.stat.ino]).to eq([2, before.dev, before.ino])
    end
  end
  # rubocop:enable Style/GlobalStdStream
end
