# frozen_string_literal: true

require "open3"
require "tempfile"

module KindKubeconfig
  def self.snapshot(context)
    unless context.start_with?("kind-") && context.length > 5
      raise ArgumentError, "a kind-* context is required (got #{context.inspect})"
    end

    write_snapshot(export(context), context)
  end

  def self.write_snapshot(config, context)
    file = Tempfile.new(["k8s-rails-e2e-kubeconfig-", ""])
    begin
      file.write(config)
      file.flush
      validate_context!(file.path, context)
      file
    rescue StandardError
      file.close!
      raise
    end
  end
  private_class_method :write_snapshot

  # The user's kubeconfig selects only a cluster name. Connection details and
  # credentials must come from kind itself, not from a similarly named context.
  def self.export(context)
    config, _error, status = Open3.capture3("kind", "get", "kubeconfig", "--name", context.delete_prefix("kind-"))
    raise "could not obtain kubeconfig for #{context.inspect} from kind" unless status.success?
    raise "kind returned a masked kubeconfig" if config.include?("DATA+OMITTED")

    config
  end
  private_class_method :export

  def self.validate_context!(path, context)
    resolved, _error, status = Open3.capture3("kubectl", "--kubeconfig", path, "config", "current-context")
    raise "kind kubeconfig does not resolve to #{context.inspect}" unless status.success? && resolved.strip == context
  end
  private_class_method :validate_context!
end
