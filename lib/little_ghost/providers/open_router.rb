# frozen_string_literal: true

require_relative "openai_compatible"
require_relative "decision_http"
require_relative "prompt_cache"
require_relative "open_router/catalog_source"

module LittleGhost
  module Providers
    # OpenRouter gives one LittleGhost provider access to models routed through
    # OpenRouter. Agents may select an OpenRouter target directly or keep a
    # logical role while shared configuration selects its physical model.
    #
    #   provider = LittleGhost::Providers::OpenRouter.new(
    #     api_key: ENV.fetch("OPENROUTER_API_KEY"),
    #     model: ENV.fetch("OPENROUTER_MODEL"),
    #     app_name: "Support Console"
    #   )
    #
    # +site_url+ and +app_name+ populate attribution headers. Capability metadata
    # controls structured output, tools, tool choice, and parameter filtering.
    # Requests that need a capability ask OpenRouter to route only to providers
    # that advertise it. The +provider_routing+ setting passes OpenRouter's
    # provider preferences, such as <tt>{sort: "latency"}</tt>, with each request.
    #
    # Anthropic models cache the conversation as it grows. The +cache_ttl+
    # setting, <tt>"5m"</tt> (the default) or <tt>"1h"</tt>, sets how long
    # those entries live. When the system message separates a stable prefix
    # from per-invocation context, that prefix is cached with +cache_ttl+ so
    # invocations sharing it reuse it, and the conversation after it is cached
    # for five minutes, which covers consecutive turns at a lower write cost.
    class OpenRouter < OpenAICompatible
      include PromptCache

      include DecisionHTTP

      # Adds OpenRouter attribution to the shared OpenAI-compatible policy.
      def self.request_options = (super + [:app_name]).freeze

      # The OpenRouter API endpoint used when +base_url+ is omitted.
      DEFAULT_BASE_URL = "https://openrouter.ai/api/v1/"
      TOP_LEVEL_CACHE_MODELS = ["anthropic/", "~anthropic/"].freeze # :nodoc:
      MESSAGE_CACHE_MODELS = [
        "google/gemini",
        "qwen/qwen3-max",
        "qwen/qwen-plus",
        "qwen/qwen3.6-plus",
        "qwen/qwen3-coder-plus",
        "qwen/qwen3-coder-flash",
        "deepseek/deepseek-v3.2"
      ].freeze # :nodoc:

      # Configures an OpenRouter client. All OpenAICompatible options, including
      # +api_key+, +model+, retry limits, timeouts, and custom transport, apply.
      def initialize(site_url: nil, app_name: nil, base_url: DEFAULT_BASE_URL, decision_api: :decisions, **arguments)
        @site_url = site_url
        @app_name = app_name
        @decision_api = decision_api.to_sym
        raise ConfigurationError, "decision_api must be :decisions or :system_one" unless %i[decisions system_one].include?(@decision_api)
        @decision_base_url = base_url
        super(base_url:, api: :chat_completions, **arguments)
      end

      # Executes typed decisions through OpenRouter's selected Jev endpoint.
      def decide(request)
        base_url = @decision_base_url.end_with?("/") ? @decision_base_url : "#{@decision_base_url}/"
        endpoint = if @decision_api == :decisions
          URI.join(base_url, "../alpha/decisions").to_s
        else
          URI.join(base_url, "systemone").to_s
        end
        send_decision(request, endpoint:, model:, api_key: @api_key)
      end

      # Reads model capabilities from OpenRouter +supported_parameters+ metadata.
      # Missing metadata produces ModelCapabilities.unknown.
      def capabilities(metadata: {})
        parameters = metadata[:supported_parameters] || metadata["supported_parameters"]
        return ModelCapabilities.unknown unless parameters.is_a?(Array)

        values = parameters.map(&:to_s)
        ModelCapabilities.new(
          native_structured_output: values.any? { |value| %w[structured_outputs response_format].include?(value) },
          tools: values.include?("tools"),
          tool_choice: values.include?("tool_choice"),
          supported_parameters: values
        )
      end

      # OpenRouter accepts PDF and text documents as file parts and rejects
      # other types, such as spreadsheets and word-processing files, whichever
      # model the request is routed to.
      def accepts_document?(media_type)
        type = media_type.to_s.downcase
        type == "application/pdf" || type.start_with?("text/")
      end

      # Filters unsupported model settings when the request requires advertised
      # capabilities.
      def prepare_request(request, capabilities:)
        return request if request.required_capabilities.empty?
        return request unless capabilities.supported_parameters

        settings = filter_supported_settings(request.settings, capabilities)
        ModelRequest.new(
          messages: request.messages,
          tools: request.tools,
          settings:,
          output_schema: request.output_schema,
          tool_choice: request.tool_choice,
          required_capabilities: request.required_capabilities,
          cancellation_token: request.cancellation_token,
          deadline: request.deadline
        )
      end

      private

      MODEL_SETTING_PARAMETERS = { # :nodoc:
        temperature: %w[temperature],
        top_p: %w[top_p],
        max_tokens: %w[max_tokens max_completion_tokens],
        max_completion_tokens: %w[max_completion_tokens max_tokens],
        stop: %w[stop],
        seed: %w[seed],
        reasoning: %w[reasoning reasoning_effort],
        reasoning_effort: %w[reasoning reasoning_effort]
      }.freeze

      def filter_supported_settings(settings, capabilities)
        result = settings.to_h.dup
        MODEL_SETTING_PARAMETERS.each do |setting, parameters|
          key = result.key?(setting) ? setting : setting.to_s
          next unless result.key?(key)

          result.delete(key) unless capabilities.supports_parameter?(*parameters)
        end
        max_tokens_key = result.key?(:max_tokens) ? :max_tokens : "max_tokens"
        if result.key?(max_tokens_key) &&
            !capabilities.supports_parameter?("max_tokens") &&
            capabilities.supports_parameter?("max_completion_tokens")
          result[result.key?(:max_tokens) ? :max_completion_tokens : "max_completion_tokens"] =
            result.delete(max_tokens_key)
        end
        result.freeze
      end

      def dynamic_headers(request)
        session_id = request.settings[:session_id] || request.settings["session_id"]
        compact_hash(
          "HTTP-Referer" => @site_url,
          "X-Title" => @app_name,
          "x-session-id" => session_id&.to_s&.slice(0, 256)
        )
      end

      def provider_settings(settings)
        result = super
        reasoning = settings[:reasoning] || settings["reasoning"]
        effort = settings[:reasoning_effort] || settings["reasoning_effort"]
        result[:reasoning] = reasoning || {effort:} if reasoning || effort
        session_id = settings[:session_id] || settings["session_id"]
        result[:session_id] = session_id.to_s.slice(0, 256) if session_id
        result[:cache_control] = prefix_cache_control(settings) if model_prefix?(TOP_LEVEL_CACHE_MODELS)
        prompt_cache_key = settings[:prompt_cache_key] || settings["prompt_cache_key"]
        result[:prompt_cache_key] = prompt_cache_key if prompt_cache_key
        routing = settings[:provider_routing] || settings["provider_routing"]
        result[:provider] = provider_routing(routing) if routing
        result
      end

      def provider_routing(routing)
        raise ConfigurationError, "provider_routing must be a Hash of OpenRouter provider preferences" unless routing.is_a?(Hash)

        routing.transform_keys(&:to_sym)
      end

      def chat_reasoning_fields(message)
        return {} unless message.role == :assistant

        blocks = message.content.grep(Content::Reasoning)
        text = blocks.map(&:text).reject(&:empty?).join
        details = blocks.flat_map { |block| Array(block.details) }
        compact_hash(
          reasoning: text.empty? ? nil : text,
          reasoning_details: details.empty? ? nil : details
        )
      end

      def request_body(request)
        body = super
        if request.output_schema || !request.required_capabilities.empty?
          body[:provider] = (body[:provider] || {}).merge(require_parameters: true)
        end
        if model_prefix?(TOP_LEVEL_CACHE_MODELS)
          prefix = system_cache_prefix(request.messages)
          if prefix
            body[:cache_control] = CONVERSATION_CACHE_CONTROL
            add_message_cache_control(body[:messages], prefix:, cache_control: prefix_cache_control(request.settings))
            # OpenRouter emulates top-level caching on Bedrock with a trailing breakpoint, but not once a block has one.
            add_conversation_cache_control(body[:messages], cache_control: CONVERSATION_CACHE_CONTROL)
          end
        elsif model_prefix?(MESSAGE_CACHE_MODELS)
          add_message_cache_control(body[:messages], prefix: system_cache_prefix(request.messages), cache_control: {type: "ephemeral"})
        end
        body
      end

      def add_conversation_cache_control(messages, cache_control:)
        message = messages.last
        return if message.nil? || %w[system developer].include?(message[:role])

        content = message[:content]
        if content.is_a?(String)
          message[:content] = [{type: "text", text: content, cache_control:}] unless content.empty?
          return
        end

        block = Array(content).reverse.find { |candidate| candidate[:type] == "text" }
        block[:cache_control] = cache_control if block && !block.key?(:cache_control)
      end

      def model_prefix?(prefixes)
        normalized = model.downcase
        prefixes.any? { |prefix| normalized.start_with?(prefix) }
      end

      # Marks the last block of the system prompt's stable prefix, or its last
      # text block when the prefix is unknown.
      def add_message_cache_control(messages, prefix:, cache_control:)
        message = messages.find { |candidate| %w[system developer].include?(candidate[:role]) }
        return unless message

        content = message[:content]
        if content.is_a?(String)
          message[:content] = [{type: "text", text: content, cache_control:}]
          return
        end

        blocks = Array(content)
        block = prefix ? blocks[prefix - 1] : blocks.reverse.find { |candidate| candidate[:type] == "text" }
        block[:cache_control] = cache_control if block && block[:type] == "text" && !block.key?(:cache_control)
      end
    end
  end
end
