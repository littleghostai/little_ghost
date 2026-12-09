# frozen_string_literal: true

module LittleGhost
  module Providers
    module PromptCache # :nodoc:
      TTLS = %w[5m 1h].freeze

      private

      def system_cache_prefix(messages)
        prefix = messages.find { |message| message.role == :system }&.metadata&.[](:cache_prefix_blocks)
        prefix if prefix.is_a?(Integer) && prefix.positive?
      end

      def ephemeral_cache_control(settings)
        ttl = settings[:cache_ttl] || settings["cache_ttl"]
        raise ConfigurationError, "cache_ttl must be one of #{TTLS.join(", ")}" unless ttl.nil? || TTLS.include?(ttl)

        {type: "ephemeral", ttl:}.compact
      end
    end
  end
end
