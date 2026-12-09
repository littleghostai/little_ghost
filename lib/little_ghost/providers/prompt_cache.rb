# frozen_string_literal: true

module LittleGhost
  module Providers
    module PromptCache # :nodoc:
      TTLS = %w[5m 1h].freeze
      CONVERSATION_CACHE_CONTROL = {type: "ephemeral"}.freeze

      private

      def system_cache_prefix(messages)
        prefix = messages.find { |message| message.role == :system }&.metadata&.[](:cache_prefix_blocks)
        prefix if prefix.is_a?(Integer) && prefix.positive?
      end

      def prefix_cache_control(settings)
        {type: "ephemeral", ttl: validate_cache_ttl!(settings)}.compact
      end

      def validate_cache_ttl!(settings)
        ttl = settings[:cache_ttl] || settings["cache_ttl"]
        raise ConfigurationError, "cache_ttl must be one of #{TTLS.join(", ")}" unless ttl.nil? || TTLS.include?(ttl)

        ttl
      end
    end
  end
end
