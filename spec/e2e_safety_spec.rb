# frozen_string_literal: true

require "spec_helper"
require_relative "../scripts/kind_kubeconfig"
require_relative "../scripts/e2e_assertions"

RSpec.describe "kind E2E safety" do
  describe KindKubeconfig do
    let(:success) { instance_double(Process::Status, success?: true) }
    let(:failure) { instance_double(Process::Status, success?: false) }

    it "uses the kubeconfig supplied by kind, even when the user's context points elsewhere" do
      original_kubeconfig = ENV["KUBECONFIG"]
      untrusted = Tempfile.new("untrusted-kubeconfig")
      untrusted.write("kind-test context pointing at production")
      untrusted.flush
      ENV["KUBECONFIG"] = untrusted.path
      expect(Open3).to receive(:capture3).with("kind", "get", "kubeconfig", "--name", "test")
                                         .and_return(["kind-generated credentials", "", success])
      expect(Open3).to receive(:capture3) do |*args|
        expect(args.values_at(0, 1, 3, 4)).to eq(["kubectl", "--kubeconfig", "config", "current-context"])
        expect(File.read(args[2])).to eq("kind-generated credentials")
        expect(File.stat(args[2]).mode & 0o777).to eq(0o600)
        ["kind-test\n", "", success]
      end
      file = described_class.snapshot("kind-test")
      expect(File.read(file.path)).to eq("kind-generated credentials")
    ensure
      file&.close!
      ENV["KUBECONFIG"] = original_kubeconfig
      untrusted&.close!
    end

    it "rejects non-kind and empty cluster names before invoking kind" do
      expect(Open3).not_to receive(:capture3)
      expect { described_class.snapshot("production") }.to raise_error(ArgumentError)
      expect { described_class.snapshot("kind-") }.to raise_error(ArgumentError)
    end

    it "rejects a context whose kind cluster does not exist" do
      allow(Open3).to receive(:capture3).and_return(["", "cluster not found", failure])
      expect { described_class.snapshot("kind-production") }.to raise_error(/could not obtain kubeconfig/)
    end

    it "rejects masked credentials" do
      allow(Open3).to receive(:capture3).and_return(["DATA+OMITTED", "", success])
      expect { described_class.snapshot("kind-test") }.to raise_error(/masked/)
    end

    it "removes the private snapshot if its context does not match" do
      allow(Open3).to receive(:capture3).with("kind", "get", "kubeconfig", "--name", "test")
                                        .and_return(["credentials", "", success])
      path = nil
      allow(Open3).to receive(:capture3) do |*args|
        path = args[2]
        ["kind-other\n", "", success]
      end
      expect { described_class.snapshot("kind-test") }.to raise_error(/does not resolve/)
      expect(File).not_to exist(path)
    end
  end

  describe E2EAssertions do
    it "requires the applied deletion grace period, not just the pod's configured period" do
      pod = { "kind" => "Pod", "spec" => { "terminationGracePeriodSeconds" => 30 },
              "metadata" => { "deletionTimestamp" => "2026-11-28T00:00:00Z", "deletionGracePeriodSeconds" => 0 } }
      expect { described_class.graceful_pod!(pod) }.to raise_error(/positive deletion grace period/)
      pod["metadata"]["deletionGracePeriodSeconds"] = 30
      expect { described_class.graceful_pod!(pod) }.not_to raise_error
      pod["metadata"].delete("deletionGracePeriodSeconds")
      expect { described_class.graceful_pod!(pod) }.to raise_error(/positive deletion grace period/)
    end
  end
end
