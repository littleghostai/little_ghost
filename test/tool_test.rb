# frozen_string_literal: true

require "test_helper"
require "little_ghost/tool"

class ToolTest < Minitest::Test
  class Weather < LittleGhost::Tool
    tool_name "weather"
    description "Looks up weather"
    input_schema(
      type: "object",
      properties: {
        city: {type: "string"},
        units: {type: "string", enum: %w[celsius fahrenheit]},
        days: {type: "array", items: {type: "integer", minimum: 1, maximum: 10}}
      },
      required: ["city"],
      additionalProperties: false
    )

    def call(input)
      {city: input[:city], request_id: context[:request_id]}
    end
  end

  def test_class_dsl_and_specification
    assert_equal "ToolTest::Weather", Weather.name
    assert_equal "weather", Weather.tool_name
    assert_equal "Looks up weather", Weather.description
    assert_equal "object", Weather.input_schema["type"]
    assert Weather.input_schema.frozen?
    assert_equal "weather", Weather.specification[:name]
  end

  def test_execute_validates_and_sanitizes_json_results
    result = Weather.new.execute(
      {city: "London", units: "celsius", days: [1, 2]},
      context: {request_id: "request-1"}
    )

    assert result.success?
    assert_equal({"city" => "London", "request_id" => "request-1"}, JSON.parse(result.content))
  end

  def test_execute_reports_all_supported_schema_errors
    result = Weather.new.execute(
      {units: "kelvin", days: ["tomorrow"], surprise: true}
    )

    assert result.error?
    assert_includes result.content, "$.city is required"
    assert_includes result.content, "$.units must be one of"
    assert_includes result.content, "$.days[0] must be integer"
    assert_includes result.content, "$.surprise is not allowed"
  end

  class Schedule < LittleGhost::Tool
    tool_name "schedule"
    description "Schedules a forecast refresh"
    input_schema(
      type: "object",
      properties: {
        city: {type: "string"},
        delay_seconds: {type: ["integer", "null"], minimum: 0},
        threshold: {type: "number"},
        notify: {type: "boolean"},
        days: {type: "array", items: {type: "integer"}},
        label: {type: ["string", "integer"]}
      },
      required: ["city"]
    )

    def call(input) = input
  end

  def test_execute_coerces_numeric_and_boolean_strings_where_the_schema_disallows_strings
    result = Schedule.new.execute(
      {city: "2024", delay_seconds: "90", threshold: "-2.5e1", notify: "true", days: ["1", "2"], label: "7"}
    )

    assert result.success?, result.content
    assert_equal(
      {"city" => "2024", "delay_seconds" => 90, "threshold" => -25.0, "notify" => true, "days" => [1, 2], "label" => "7"},
      JSON.parse(result.content)
    )
  end

  def test_execute_rejects_strings_that_are_not_exact_scalars
    result = Schedule.new.execute({"city" => "London", "delay_seconds" => "9.5", "notify" => "yes", "days" => ["1 "]})

    assert result.error?
    assert_includes result.content, "$.delay_seconds must be integer"
    assert_includes result.content, "$.notify must be boolean"
    assert_includes result.content, "$.days[0] must be integer"
  end

  def test_execute_keeps_strings_that_overflow_to_infinity
    result = Schedule.new.execute({city: "London", threshold: "1e999"})

    assert result.error?
    assert_includes result.content, "$.threshold must be number"
  end

  def test_execute_passes_input_without_coercible_strings_through_unchanged
    received = nil
    tool = LittleGhost::Tool.define(name: "lookup", description: "Look up a city.", input_schema: Schedule.input_schema) do |input|
      received = input
      "ok"
    end
    input = {"city" => "London", "delay_seconds" => 90, "days" => [1]}.freeze

    tool.new.execute(input)

    assert_same input, received
  end

  def test_execute_validates_coerced_values
    result = Schedule.new.execute({city: "London", delay_seconds: "-1"})

    assert result.error?
    assert_includes result.content, "$.delay_seconds must be at least 0"
  end

  def test_execute_rejects_an_incorrect_root_type
    result = Weather.new.execute("London")

    assert_equal :error, result.status
    assert_includes result.content, "$ must be object"
  end

  def test_execute_enforces_numeric_bounds
    result = Weather.new.execute({city: "London", days: [0, 11]})

    assert_includes result.content, "$.days[0] must be at least 1"
    assert_includes result.content, "$.days[1] must be at most 10"
  end

  def test_execute_sanitizes_tool_exceptions
    tool = LittleGhost::Tool.define(name: "broken", description: "Fails") do |_input|
      raise "secret credentials"
    end

    result = tool.new.execute({})

    assert_equal "Tool failed (RuntimeError)", result.content
    refute_includes result.content, "secret credentials"
    assert_instance_of RuntimeError, result.error
    assert_equal "secret credentials", result.error.message
  end

  def test_execute_preserves_intentional_tool_errors
    tool = LittleGhost::Tool.define(name: "denied", description: "Fails safely") do |_input|
      raise LittleGhost::ToolError, "permission denied"
    end

    result = tool.new.execute({})

    assert_equal :error, result.status
    assert_equal "permission denied", result.content
    assert_instance_of LittleGhost::ToolError, result.error
  end

  def test_execute_renders_framework_tool_errors_in_the_agent_prompt_scope
    agent = Object.new
    def agent.render_framework_prompt(key, **locals)
      "custom #{key}: #{locals.fetch(:name)}"
    end
    tool = LittleGhost::Tool.define(name: "missing", description: "Fails safely") do |_input|
      raise LittleGhost::ToolError, LittleGhost::FrameworkPrompts.reference("tools/feedback/unknown", name: "search")
    end
    binding = LittleGhost::Tool::Binding.new(agent:)

    result = tool.new(binding:).execute({})

    assert_equal "custom tools/feedback/unknown: search", result.content
    assert_equal "Unknown Tool: search", result.error.message
  end

  def test_execute_propagates_cleanup_errors
    error = LittleGhost::CleanupError.new("work is still running")
    tool = LittleGhost::Tool.define(name: "unclean", description: "Fails to stop") do |_input|
      raise error
    end

    raised = assert_raises(LittleGhost::CleanupError) { tool.new.execute({}) }

    assert_same error, raised
  end

  def test_define_supports_context_and_freezes_scalar_results
    tool = LittleGhost::Tool.define(name: "echo", description: "Echoes", input_schema: {type: "string"}) do |input, context:|
      "#{context[:prefix]}#{input}"
    end

    result = tool.new.execute("hello", context: {prefix: "> "})

    assert_equal "> hello", result.content
    assert result.content.frozen?
  end

  def test_execute_preserves_advanced_result_artifacts
    artifact = LittleGhost::Artifact.new(data: "image", media_type: "image/png")
    tool = LittleGhost::Tool.define(name: "chart", description: "Builds a chart") do
      LittleGhost::Tool::Result.new(
        value: {status: "ready"},
        artifacts: [artifact]
      )
    end

    result = tool.new.execute({})

    assert_equal({"status" => "ready"}, JSON.parse(result.content))
    assert_equal [artifact], result.artifacts
    assert_predicate result.artifacts, :frozen?
  end

  def test_result_rejects_non_artifacts
    assert_raises(ArgumentError) do
      LittleGhost::Tool::Result.new(value: "result", artifacts: ["not an artifact"])
    end
  end

  def test_tool_names_default_from_the_ruby_class_name
    klass = Class.new(LittleGhost::Tool)
    stub_const = Module.new
    stub_const.const_set(:ReadFile, klass)

    assert_match(/::ReadFile\z/, klass.name)
    assert_equal "read_file", klass.tool_name
  end

  def test_input_schema_must_be_a_hash
    assert_raises(ArgumentError) do
      Class.new(LittleGhost::Tool).input_schema([])
    end
  end

  def test_a_tool_without_inputs_declares_an_empty_object_schema
    object_schema = {"type" => "object", "properties" => {}}
    undeclared = LittleGhost::Tool.define(name: "ping", description: "Ping") { "pong" }
    empty = LittleGhost::Tool.define(name: "ping", description: "Ping", input_schema: {}) { "pong" }

    assert_equal object_schema, undeclared.input_schema
    assert_equal object_schema, empty.new.specification.fetch(:input_schema)
    assert_equal "pong", undeclared.new.execute({}).content
  end
end
