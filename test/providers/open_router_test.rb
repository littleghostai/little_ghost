# frozen_string_literal: true

require "test_helper"
require "little_ghost/providers/open_router"

class OpenRouterTest < Minitest::Test
  class CaptureTransport
    attr_reader :request

    def stream(**request)
      @request = request
      yield "data: [DONE]\n\n"
    end
  end

  def test_accepts_only_pdf_and_text_documents
    provider = LittleGhost::Providers::OpenRouter.new(api_key: "secret", model: "openai/gpt-test")

    assert provider.accepts_document?("application/pdf")
    assert provider.accepts_document?("text/csv")
    assert provider.accepts_document?("Text/Plain")
    refute provider.accepts_document?("application/vnd.openxmlformats-officedocument.spreadsheetml.sheet")
    refute provider.accepts_document?("application/msword")
  end

  def test_adds_attribution_session_reasoning_and_cache_settings
    transport = CaptureTransport.new
    provider = LittleGhost::Providers::OpenRouter.new(
      api_key: "secret",
      model: "openai/gpt-test",
      site_url: "https://example.test",
      app_name: "LittleGhost",
      transport:
    )
    request = LittleGhost::ModelRequest.new(
      messages: [{role: :user, content: "Hello"}],
      settings: {reasoning_effort: "high", session_id: "session-1", prompt_cache_key: "cache-1"}
    )

    provider.stream(request).to_a

    assert_equal "https://example.test", transport.request[:headers]["HTTP-Referer"]
    assert_equal "LittleGhost", transport.request[:headers]["X-Title"]
    assert_equal "session-1", transport.request[:headers]["x-session-id"]
    body = JSON.parse(transport.request[:body])
    assert_equal({"effort" => "high"}, body["reasoning"])
    assert_equal "session-1", body["session_id"]
    assert_equal "cache-1", body["prompt_cache_key"]
  end

  def test_sends_provider_routing_preferences
    transport = CaptureTransport.new
    provider = LittleGhost::Providers::OpenRouter.new(api_key: "secret", model: "google/gemini-3.5-flash", transport:)
    request = LittleGhost::ModelRequest.new(
      messages: [{role: :user, content: "Hello"}],
      settings: {provider_routing: {"sort" => "latency", "order" => ["google-ai-studio"], "allow_fallbacks" => true}}
    )

    provider.stream(request).to_a

    assert_equal(
      {"sort" => "latency", "order" => ["google-ai-studio"], "allow_fallbacks" => true},
      JSON.parse(transport.request[:body])["provider"]
    )
  end

  def test_keeps_provider_routing_when_a_capability_requires_parameters
    transport = CaptureTransport.new
    provider = LittleGhost::Providers::OpenRouter.new(api_key: "secret", model: "google/gemini-3.5-flash", transport:)
    output_schema = {
      name: "answer",
      schema: {type: "object", properties: {answer: {type: "string"}}, required: ["answer"], additionalProperties: false}
    }
    request = LittleGhost::ModelRequest.new(messages: [], output_schema:, settings: {provider_routing: {sort: "latency"}})

    provider.stream(request).to_a

    assert_equal({"sort" => "latency", "require_parameters" => true}, JSON.parse(transport.request[:body])["provider"])
  end

  def test_rejects_provider_routing_that_is_not_a_hash
    provider = LittleGhost::Providers::OpenRouter.new(api_key: "secret", model: "google/gemini-3.5-flash", transport: CaptureTransport.new)
    request = LittleGhost::ModelRequest.new(messages: [], settings: {provider_routing: "latency"})

    error = assert_raises(LittleGhost::ConfigurationError) { provider.stream(request).to_a }
    assert_match "provider_routing", error.message
  end

  def test_uses_top_level_cache_control_for_anthropic
    transport = CaptureTransport.new
    provider = LittleGhost::Providers::OpenRouter.new(api_key: "secret", model: "anthropic/claude-sonnet-4", transport:)

    provider.stream(request).to_a

    assert_equal({"type" => "ephemeral"}, JSON.parse(transport.request[:body])["cache_control"])
  end

  def test_caches_the_stable_system_prefix_for_anthropic
    transport = CaptureTransport.new
    provider = LittleGhost::Providers::OpenRouter.new(api_key: "secret", model: "anthropic/claude-sonnet-4", transport:)
    system = LittleGhost::Message.new(role: :system, content: ["Stable", "Customer: Ada", "Skills"], metadata: {cache_prefix_blocks: 1})
    messages = [system, LittleGhost::Message.new(role: :user, content: "Hello")]

    provider.stream(LittleGhost::ModelRequest.new(messages:, settings: {cache_ttl: "1h"})).to_a

    body = JSON.parse(transport.request[:body])
    assert_equal({"type" => "ephemeral"}, body["cache_control"])
    assert_equal(
      [{"type" => "ephemeral", "ttl" => "1h"}, nil, nil],
      body.dig("messages", 0, "content").map { |block| block["cache_control"] }
    )
    refute body.key?("cache_ttl")
  end

  def test_caches_the_conversation_briefly_after_the_long_lived_system_prefix_for_anthropic
    transport = CaptureTransport.new
    provider = LittleGhost::Providers::OpenRouter.new(api_key: "secret", model: "anthropic/claude-sonnet-4", transport:)
    system = LittleGhost::Message.new(role: :system, content: ["Stable", "Customer: Ada"], metadata: {cache_prefix_blocks: 1})
    call = LittleGhost::Content::ToolUse.new(id: "call-1", name: "lookup", input: {})
    messages = [
      system,
      LittleGhost::Message.new(role: :user, content: "Hello"),
      LittleGhost::Message.new(role: :assistant, content: [call]),
      LittleGhost::Message.new(role: :tool, content: [LittleGhost::Content::ToolResult.new(tool_use_id: "call-1", content: "Found", status: :success)])
    ]

    provider.stream(LittleGhost::ModelRequest.new(messages:, tools: [{name: "lookup", description: "Look up", input_schema: {type: "object"}}], settings: {cache_ttl: "1h"})).to_a

    body = JSON.parse(transport.request[:body])
    assert_equal "tool", body.dig("messages", -1, "role")
    marked = body["messages"].flat_map { |message| Array(message["content"]).grep(Hash) }.filter_map { |block| block["cache_control"] }
    assert_equal [{"type" => "ephemeral", "ttl" => "1h"}, {"type" => "ephemeral"}], marked
    assert_equal({"type" => "ephemeral"}, body.dig("messages", -1, "content", 0, "cache_control"))
  end

  def test_caches_a_first_turn_user_message_after_the_stable_system_prefix_for_anthropic
    transport = CaptureTransport.new
    provider = LittleGhost::Providers::OpenRouter.new(api_key: "secret", model: "anthropic/claude-sonnet-4", transport:)
    system = LittleGhost::Message.new(role: :system, content: ["Stable", "Customer: Ada"], metadata: {cache_prefix_blocks: 1})

    provider.stream(LittleGhost::ModelRequest.new(messages: [system, LittleGhost::Message.new(role: :user, content: "Hello")])).to_a

    body = JSON.parse(transport.request[:body])
    assert_equal [{"type" => "text", "text" => "Hello", "cache_control" => {"type" => "ephemeral"}}], body.dig("messages", -1, "content")
  end

  def test_anthropic_without_a_stable_prefix_caches_with_the_configured_ttl
    transport = CaptureTransport.new
    provider = LittleGhost::Providers::OpenRouter.new(api_key: "secret", model: "anthropic/claude-sonnet-4", transport:)

    provider.stream(LittleGhost::ModelRequest.new(messages: [{role: :user, content: "Hello"}], settings: {cache_ttl: "1h"})).to_a

    assert_equal({"type" => "ephemeral", "ttl" => "1h"}, JSON.parse(transport.request[:body])["cache_control"])
  end

  def test_anthropic_system_without_a_stable_prefix_relies_on_top_level_caching
    transport = CaptureTransport.new
    provider = LittleGhost::Providers::OpenRouter.new(api_key: "secret", model: "anthropic/claude-sonnet-4", transport:)

    provider.stream(request(messages: [{role: :system, content: "Stable"}, {role: :user, content: "Hello"}])).to_a

    body = JSON.parse(transport.request[:body])
    assert_equal({"type" => "ephemeral"}, body["cache_control"])
    assert_nil body.dig("messages", 0, "content", 0, "cache_control")
    refute_includes body.dig("messages", -1).to_s, "cache_control"
  end

  def test_rejects_an_unsupported_cache_ttl
    provider = LittleGhost::Providers::OpenRouter.new(api_key: "secret", model: "anthropic/claude-sonnet-4", transport: CaptureTransport.new)
    request = LittleGhost::ModelRequest.new(messages: [{role: :user, content: "Hello"}], settings: {cache_ttl: "1d"})

    error = assert_raises(LittleGhost::ConfigurationError) { provider.stream(request).to_a }
    assert_match "cache_ttl", error.message
  end

  def test_marks_the_stable_system_prefix_for_gemini_cache_control
    transport = CaptureTransport.new
    provider = LittleGhost::Providers::OpenRouter.new(api_key: "secret", model: "google/gemini-3.5-flash", transport:)
    system = LittleGhost::Message.new(role: :system, content: ["Stable", "Customer: Ada"], metadata: {cache_prefix_blocks: 1})

    provider.stream(LittleGhost::ModelRequest.new(messages: [system, LittleGhost::Message.new(role: :user, content: "Hello")])).to_a

    content = JSON.parse(transport.request[:body]).dig("messages", 0, "content")
    assert_equal [{"type" => "ephemeral"}, nil], content.map { |block| block["cache_control"] }
  end

  def test_marks_the_first_system_message_for_gemini_cache_control
    transport = CaptureTransport.new
    provider = LittleGhost::Providers::OpenRouter.new(api_key: "secret", model: "google/gemini-3.5-flash", transport:)

    provider.stream(request(messages: [{role: :system, content: "Stable"}, {role: :user, content: "Dynamic"}])).to_a

    content = JSON.parse(transport.request[:body]).dig("messages", 0, "content", 0)
    assert_equal({"type" => "ephemeral"}, content["cache_control"])
  end

  def test_requires_a_provider_that_supports_structured_output_parameters
    transport = CaptureTransport.new
    provider = LittleGhost::Providers::OpenRouter.new(api_key: "secret", model: "google/gemini-3.5-flash", transport:)
    output_schema = {
      name: "answer",
      schema: {
        type: "object",
        properties: {answer: {type: "string"}},
        required: ["answer"],
        additionalProperties: false
      }
    }

    provider.stream(LittleGhost::ModelRequest.new(messages: [], output_schema:)).to_a

    assert_equal true, JSON.parse(transport.request[:body]).dig("provider", "require_parameters")
  end

  def test_capabilities_are_derived_from_openrouter_model_metadata
    provider = LittleGhost::Providers::OpenRouter.new(
      api_key: "secret",
      model: "openai/gpt-test",
      transport: CaptureTransport.new
    )

    capabilities = provider.capabilities(
      metadata: {supported_parameters: %w[structured_outputs tools tool_choice max_tokens]}
    )

    assert capabilities.known?
    assert capabilities.native_structured_output?
    assert capabilities.tools?
    assert capabilities.tool_choice?
    assert capabilities.supports_parameter?(:max_tokens)
    refute capabilities.supports_parameter?(:temperature)
  end

  def test_strict_requests_remove_unsupported_optional_settings
    transport = CaptureTransport.new
    provider = LittleGhost::Providers::OpenRouter.new(
      api_key: "secret",
      model: "openai/gpt-test",
      transport:
    )
    model = LittleGhost::Model.new(
      provider:,
      target: "openrouter:openai/gpt-test",
      settings: {temperature: 0.0, max_tokens: 200},
      details: LittleGhost::Models::Details.new(
        target: "openrouter:openai/gpt-test",
        attributes: {supported_parameters: %w[structured_outputs max_tokens]}
      )
    )

    model.stream(
      LittleGhost::ModelRequest.new(
        messages: [],
        output_schema: {
          name: "answer",
          schema: {type: "object", properties: {}, required: [], additionalProperties: false}
        },
        required_capabilities: [:native_structured_output]
      )
    ).to_a

    body = JSON.parse(transport.request[:body])
    refute body.key?("temperature")
    assert_equal 200, body.fetch("max_tokens")
    assert_equal true, body.dig("provider", "require_parameters")
  end

  def test_strict_tool_requests_require_compatible_provider_parameters
    transport = CaptureTransport.new
    provider = LittleGhost::Providers::OpenRouter.new(
      api_key: "secret",
      model: "tool-model",
      transport:
    )
    model = LittleGhost::Model.new(
      provider:,
      target: "openrouter:tool-model",
      details: LittleGhost::Models::Details.new(
        target: "openrouter:tool-model",
        attributes: {supported_parameters: %w[tools tool_choice]}
      )
    )

    model.stream(
      LittleGhost::ModelRequest.new(
        messages: [],
        tools: [{name: "result", description: "Submit", input_schema: {type: "object"}}],
        tool_choice: :required,
        required_capabilities: %i[tools tool_choice]
      )
    ).to_a

    body = JSON.parse(transport.request[:body])
    assert_equal "required", body.fetch("tool_choice")
    assert_equal true, body.dig("provider", "require_parameters")
  end

  def test_replays_reasoning_details_for_a_tool_continuation
    transport = CaptureTransport.new
    provider = LittleGhost::Providers::OpenRouter.new(
      api_key: "secret",
      model: "openai/gpt-test",
      transport:
    )
    reasoning_details = [
      {
        "type" => "reasoning.text", "index" => 0,
        "format" => "openai-responses-v1", "text" => "Think carefully", "signature" => "signed"
      }
    ]
    tool_use = LittleGhost::Content::ToolUse.new(id: "call-1", name: "lookup", input: {"id" => 1})
    tool_result = LittleGhost::Content::ToolResult.new(tool_use_id: "call-1", content: "found", status: :success)

    provider.stream(request(messages: [
      {
        role: :assistant,
        content: [LittleGhost::Content::Reasoning.new(text: "Think carefully", details: reasoning_details), tool_use]
      },
      {role: :tool, content: [tool_result]}
    ])).to_a

    body = JSON.parse(transport.request[:body])
    assistant = body.fetch("messages").fetch(0)
    assert_equal "Think carefully", assistant["reasoning"]
    assert_equal reasoning_details, assistant["reasoning_details"]
    assert_equal "lookup", assistant.dig("tool_calls", 0, "function", "name")
    assert_nil assistant["content"]
    assert_equal "found", body.dig("messages", 1, "content")
  end

  def test_does_not_attach_reasoning_fields_to_non_assistant_messages
    transport = CaptureTransport.new
    provider = LittleGhost::Providers::OpenRouter.new(
      api_key: "secret",
      model: "openai/gpt-test",
      transport:
    )

    provider.stream(request(messages: [
      {
        role: :user,
        content: LittleGhost::Content::Reasoning.new(
          text: "invalid",
          details: [{"type" => "reasoning.text", "index" => 0, "text" => "invalid"}]
        )
      }
    ])).to_a

    body = JSON.parse(transport.request[:body])
    assert_empty body.fetch("messages")
  end

  private

  def request(messages: [{role: :user, content: "Hello"}])
    LittleGhost::ModelRequest.new(messages:)
  end
end
