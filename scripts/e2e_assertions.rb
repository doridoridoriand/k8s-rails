# frozen_string_literal: true

module E2EAssertions
  def self.graceful_pod!(response)
    raise "expected the Pod object back, got kind=#{response['kind'].inspect}" unless response["kind"] == "Pod"
    raise "no deletionTimestamp in the delete response" unless response.dig("metadata", "deletionTimestamp")

    grace = response.dig("metadata", "deletionGracePeriodSeconds")
    return if grace.is_a?(Integer) && grace.positive?

    raise "expected a positive deletion grace period, got #{grace.inspect}"
  end
end
