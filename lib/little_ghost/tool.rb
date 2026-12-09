# frozen_string_literal: true

require "json"

module LittleGhost
  # Give an agent a validated way to call application code. Every tool declares a
  # model-visible name, description, and input shape before implementing its
  # operation.
  #
  #   class TicketStatusTool < LittleGhost::Tool
  #     tool_name "ticket_status"
  #     description "Look up a support ticket's status."
  #     input_schema type: "object", properties: {
  #       ticket_id: {type: "string"}
  #     }, required: ["ticket_id"], additionalProperties: false
  #
  #     def call(input)
  #       {ticket_id: input.fetch("ticket_id"), status: "waiting_on_customer"}
  #     end
  #   end
  #
  #   class CustomerSupportAgent < LittleGhost::Agent
  #     tools TicketStatusTool
  #   end
  #
  #   run = CustomerSupportAgent.ask("What is happening with ticket SUP-481?")
  #   run.response
  #
  # Use application context for authorization, never model-selected input:
  #
  #   class OrderStatusTool < LittleGhost::Tool
  #     description "Look up an order for the current account."
  #     input_schema type: "object", properties: {
  #       order_number: {type: "string"}
  #     }, required: ["order_number"], additionalProperties: false
  #
  #     def call(input)
  #       Orders.status_for(
  #         actor_id: run.invocation.actor_id,
  #         account_id: run.invocation.context.fetch("account_id"),
  #         order_number: input.fetch("order_number")
  #       )
  #     end
  #   end
  #
  #   class OrderSupportAgent < LittleGhost::Agent
  #     tools OrderStatusTool
  #   end
  #
  #   OrderSupportAgent.ask(
  #     "Where is order 481?",
  #     actor_id: authenticated_user.id,
  #     context: {account_id: authenticated_user.account_id}
  #   )
  #
  # Each value comes from a different part of the run:
  #
  # [<tt>input</tt>]
  #   Arguments selected by the model. The schema checks their shape, not their
  #   permission to perform an operation.
  # [<tt>run.invocation.context</tt>]
  #   Current request values supplied by the application. Use these for
  #   authorization after the application authenticates the caller.
  # [<tt>context.state</tt>]
  #   Mutable working state for the run. It may include values restored from a
  #   Session, so check saved values again before trusting them.
  # [Tool::Binding]
  #   Run-scoped objects such as the Agent, Run, Runtime, workspace, and sandbox.
  #   The Binding supplies #run; it does not contain model arguments.
  #
  # The class DSL produces the specification sent to models. During an Agent
  # run, the tool registry creates and binds one Tool instance. Tests and custom
  # integrations may call +execute+ directly; it validates the arguments, calls
  # +call+, and returns a normalized internal result. Tool.define offers the
  # same contract for an embedded implementation.
  #
  # Mutable Tool instance state belongs to one Agent run. Registries close tool
  # instances that implement +close+; <tt>exclusive true</tt> prevents that tool
  # from overlapping other exclusive tools in the same run.
  #
  # Validation and application ToolError failures become error results. A
  # ToolError message is visible to the model and must be safe to disclose;
  # unexpected exception messages are replaced with their class name.
  # Cancellation, deadlines, and cleanup errors propagate instead of becoming
  # ordinary tool output. The configured sandbox, not Tool itself, enforces
  # filesystem and process isolation.
  #
  # See the {Tools guide}[rdoc-ref:docs/guides/tools.md] for the complete path
  # from model-selected input to application context, sandbox
  # delegation, concurrency, and code mode.
  class Tool
    UNSET_RESULT_VALUE = Object.new.freeze # :nodoc:
    RESERVED_EVENT_TYPES = %i[
      agent_stream subagent model_retry context_compaction agent_interjection_delivered trace_context
      run_start run_partial run_cancel run_stop run_error invocation_stop invocation_error
      message_start reasoning_delta text_delta message_stop tool_call_start tool_call_delta tool_call_stop
      tool_stop usage harness
    ].freeze # :nodoc:

    # Supply run-scoped collaborators when tools are instantiated outside an agent.
    # A binding can be copied with selected collaborators replaced.
    #
    # Tool instances expose the bound agent, run, runtime, model, workspace, and
    # sandbox through matching accessors. A Binding does not carry model Tool
    # arguments or application state; the current RunContext carries that state.
    # ToolRegistry and Agent normally create bindings on behalf of application
    # code.
    class Binding
      # Agent, run, runtime, model, workspace, and sandbox available to a tool.
      attr_reader :agent, :run, :runtime, :model, :workspace, :sandbox

      # Creates a binding from any available run-scoped collaborators.
      def initialize(agent: nil, run: nil, runtime: nil, model: nil, workspace: nil, sandbox: nil)
        @agent = agent
        @run = run
        @runtime = runtime
        @model = model
        @workspace = workspace
        @sandbox = sandbox
      end

      # Copies the binding, replacing only the supplied collaborators.
      def with(agent: self.agent, run: self.run, runtime: self.runtime, model: self.model,
        workspace: self.workspace, sandbox: self.sandbox)
        self.class.new(agent:, run:, runtime:, model:, workspace:, sandbox:)
      end

      # Instantiates each supplied tool class against this binding.
      def build(*tool_classes)
        tool_classes.flatten.map { |tool_class| tool_class.new(binding: self) }
      end
    end

    Result = Data.define(:value, :artifacts) do # :nodoc:
      def initialize(value:, artifacts: [])
        values = Array(artifacts)
        unless values.all? { |artifact| artifact.is_a?(Artifact) }
          raise ArgumentError, "artifacts must contain only LittleGhost::Artifact values"
        end

        super(value:, artifacts: values.dup.freeze)
      end
    end

    # Returns a Ruby value together with files or media produced by a Tool.
    # Tools without artifacts should return their Ruby value directly.
    class Result < Data # :doc:
      ##
      # :singleton-method: new
      # :call-seq:
      #   new(value:, artifacts: []) -> Result
      #
      # Creates a result from the Ruby +value+ and an Array of Artifact objects.

      ##
      # :attr_reader: value
      # The ordinary Ruby value returned to application callers and code mode.

      ##
      # :attr_reader: artifacts
      # The frozen Array of Artifact objects produced by the Tool.
    end

    # Internal normalized outcome used between Tool, Agent, and code mode.
    ExecutionResult = Data.define(:value, :content, :status, :error, :artifacts, :presentation_content) do # :nodoc:
      def initialize(
        status:,
        content: UNSET_RESULT_VALUE,
        value: UNSET_RESULT_VALUE,
        error: nil,
        artifacts: [],
        presentation_content: []
      )
        if content.equal?(UNSET_RESULT_VALUE) && value.equal?(UNSET_RESULT_VALUE)
          raise ArgumentError, "tool result requires content or value"
        end
        content = value if content.equal?(UNSET_RESULT_VALUE)
        value = content if value.equal?(UNSET_RESULT_VALUE)

        presentations = Array(presentation_content)
        unless presentations.all? do |block|
          block.is_a?(Content::Text) || block.is_a?(Content::Image) || block.is_a?(Content::Document)
        end
          raise ArgumentError, "artifact presentation must contain only text, images, or documents"
        end

        artifact_values = Array(artifacts)
        unless artifact_values.all? { |artifact| artifact.is_a?(Artifact) }
          raise ArgumentError, "artifacts must contain only LittleGhost::Artifact values"
        end

        status = status.to_sym
        raise ArgumentError, "tool result status must be success or error" unless %i[success error].include?(status)

        super(
          value:,
          content:,
          status:,
          error:,
          artifacts: artifact_values.dup.freeze,
          presentation_content: presentations.dup.freeze
        )
      end

      def success?
        status == :success
      end

      def error?
        status == :error
      end
    end

    extend Support::ClassAttributes

    # Input schema of a Tool that takes no arguments. Providers such as Bedrock
    # and Anthropic require an object schema even when a Tool has no inputs.
    EMPTY_INPUT_SCHEMA = {"type" => "object", "properties" => {}.freeze}.freeze

    class_attribute :tool_name_value
    class_attribute :description_value
    class_attribute :input_schema_value
    class_attribute :validate_input_schema_value, default: true
    class_attribute :exclusive_value, default: false
    class_attribute :availability_value

    class << self
      # :call-seq:
      #   tool_name()       -> String
      #   tool_name(value)  -> value
      #
      # The model-visible tool name.
      #
      # Named classes derive a snake-cased default; passing +value+ replaces it.
      def tool_name(*values)
        return configured_name if values.empty?

        self.tool_name_value = String(values.fetch(0)).freeze
      end

      # :call-seq:
      #   description()       -> String
      #   description(value)  -> value
      #
      # The model-visible description used to decide when the tool applies.
      def description(*values)
        return description_value if values.empty?

        self.description_value = String(values.fetch(0)).freeze
      end

      # :call-seq:
      #   input_schema()        -> Hash
      #   input_schema(schema)  -> schema
      #
      # The frozen JSON Schema subset used to validate model input.
      #
      # Setting a non-Hash schema raises ArgumentError. Keys are normalized to
      # strings and the entire value is deeply frozen. A Tool without a schema,
      # or with an empty one, reports EMPTY_INPUT_SCHEMA.
      def input_schema(*values)
        return input_schema_value || EMPTY_INPUT_SCHEMA if values.empty?

        value = values.fetch(0)
        raise ArgumentError, "input_schema must be a hash" unless value.is_a?(Hash)

        self.input_schema_value = value.empty? ? EMPTY_INPUT_SCHEMA : deep_freeze(value)
      end

      # :call-seq:
      #   exclusive()       -> true or false
      #   exclusive(value)  -> value
      #
      # Whether calls acquire the run-wide exclusive tool lock.
      def exclusive(*values)
        return !!exclusive_value if values.empty?

        self.exclusive_value = !!values.fetch(0)
      end

      # Declares whether this Tool is available for a run-scoped +binding+.
      # With no block, returns the configured predicate or nil. ToolRegistry
      # omits a Tool whose predicate returns false before constructing it.
      def available_if(&predicate)
        return availability_value unless predicate

        self.availability_value = predicate
      end

      # Returns whether this Tool should be registered for +binding+.
      def available?(binding)
        !availability_value || !!availability_value.call(binding)
      end

      # Creates an anonymous Tool subclass backed by +implementation+.
      # The block receives +input+ and may also accept the +context:+ keyword.
      #
      #   tool = LittleGhost::Tool.define(
      #     name: "echo", description: "Echo text.",
      #     input_schema: {type: "object"}
      #   ) { |input| input.fetch("text") }
      def define(name:, description:, input_schema: {}, &implementation)
        raise ArgumentError, "A tool implementation block is required" unless implementation

        Class.new(self) do
          tool_name(name)
          description(description)
          input_schema(input_schema)

          define_method(:call) do |input|
            accepts_context = implementation.parameters.any? do |kind, parameter|
              kind == :keyrest || (%i[key keyreq].include?(kind) && parameter == :context)
            end
            if accepts_context
              implementation.call(input, context: context)
            else
              implementation.call(input)
            end
          end
        end
      end

      # The frozen model-facing name, description, and input schema.
      def specification
        {
          name: tool_name,
          description: description,
          input_schema: input_schema
        }.freeze
      end

      private

      def configured_name
        return tool_name_value if tool_name_value

        class_name = Module.instance_method(:name).bind_call(self)
        return if class_name.nil?

        class_name.split("::").last
          .gsub(/([a-z\d])([A-Z])/, "\\1_\\2")
          .downcase
      end

      def deep_freeze(value)
        case value
        when Hash
          value.each_with_object({}) do |(key, child), result|
            result[key.to_s.freeze] = deep_freeze(child)
          end.freeze
        when Array
          value.map { |child| deep_freeze(child) }.freeze
        else
          value.freeze
        end
      end
    end

    # RunContext supplied to the current #execute call, or nil outside execution.
    attr_reader :context

    # Model-visible name declared by the tool class.
    def tool_name = self.class.tool_name

    # Model-visible description declared by the tool class.
    def description = self.class.description

    # Normalized JSON input schema declared by the tool class.
    def input_schema = self.class.input_schema

    # Frozen provider-facing tool specification.
    def specification
      {name: tool_name, description:, input_schema:}.freeze
    end

    # Indicates whether calls use the run-wide exclusive-tool lock.
    def exclusive? = self.class.exclusive

    # Creates a tool with the run-scoped collaborators in +binding+.
    def initialize(binding: Binding.new)
      @binding = binding
      @state = {}
    end

    # Bound agent, when the tool belongs to an agent run.
    def agent = binding.agent
    # Bound run, when available.
    def run = binding.run
    # Bound runtime, when available.
    def runtime = binding.runtime
    # Bound model, when available.
    def model = binding.model
    # Bound workspace, when available.
    def workspace = binding.workspace
    # Bound sandbox, when available.
    def sandbox = binding.sandbox

    # Validates +input+ and invokes the Tool, returning its normalized outcome.
    # Where the input schema does not accept a string, a string that exactly
    # spells an integer, number, or boolean is converted to that value before
    # validation, and the Tool receives the converted input.
    #
    # Cancellation, deadline, and cleanup exceptions remain control-flow
    # exceptions. ToolError and unexpected failures become sanitized error
    # results; unexpected exception messages are not exposed to the model.
    def execute(input, context: RunContext.new)
      context ||= RunContext.new
      errors = if self.class.validate_input_schema_value
        input = ScalarCoercion.new(self.class.input_schema).coerce(input)
        SchemaValidator.new(self.class.input_schema, prompt_renderer: method(:framework_prompt)).validate(input)
      else
        []
      end
      unless errors.empty?
        message = framework_prompt("tools/feedback/invalid_input", errors:)
        return failure(message, error: ToolError.new(message))
      end

      value = bound_for(context).call(input)
      return normalize_execution_result(value) if value.is_a?(ExecutionResult)
      return success(value.value, artifacts: value.artifacts) if value.is_a?(Result)

      success(value)
    rescue CancelledError, DeadlineExceededError, CleanupError
      raise
    rescue ToolError => error
      content = if error.framework_prompt
        framework_prompt(error.framework_prompt.key, **error.framework_prompt.locals)
      else
        error.message
      end
      failure(content, error:)
    rescue => error
      failure(framework_prompt("tools/errors/unexpected_failure", error_class: error.class.name), error:)
    end

    # Publishes a StreamEvent of +type+ to the bound Run while the tool works
    # and returns it, or returns nil when the tool is not bound to a Run.
    #
    # Applications streaming the Run receive the event in order with the
    # Run's other events, which lets a long-running tool report progress:
    #
    #   def call(input)
    #     publish_event(:help_center_sync, phase: "fetching", article_count: 12)
    #     HelpCenter.sync(input.fetch("collection"))
    #   end
    #
    # Choose a type that describes your tool. Raises ArgumentError for types
    # the framework itself publishes: Run and invocation lifecycle events,
    # provider progress such as +:text_delta+, +:agent_stream+, +:subagent+,
    # +:model_retry+, +:harness+, and +:assembly_+ events. +data+ is
    # delivered as given; keep credentials and data the audience should not
    # see out of it.
    def publish_event(type, **data)
      type = type.to_sym
      if RESERVED_EVENT_TYPES.include?(type) || type.start_with?("assembly_")
        raise ArgumentError, "tool events cannot use the framework event type #{type.inspect}"
      end

      run&.publish(type, **data)
    end

    # Implements the model-requested operation.
    #
    # Subclasses must override this method. The current RunContext is available
    # through +context+ while the call executes.
    def call(_input)
      raise AbstractMethodError, "#{self.class} must implement #call"
    end

    # Releases resources owned by this tool. Subclasses may override it.
    def close
    end

    protected

    attr_reader :binding
    attr_writer :context

    private

    def bound_for(context)
      dup.tap { |tool| tool.context = context }
    end

    attr_reader :state

    def sanitize(value)
      case value
      when String then value
      when nil then ""
      when Hash, Array then JSON.generate(value)
      else value.to_s
      end
    rescue JSON::GeneratorError
      raise ToolError, framework_prompt("tools/errors/unserializable_result")
    end

    def success(value, artifacts: [])
      ExecutionResult.new(value:, content: sanitize(value).freeze, status: :success, artifacts:)
    end

    def failure(content, error:)
      ExecutionResult.new(content: content.freeze, status: :error, error:)
    end

    def normalize_execution_result(result)
      ExecutionResult.new(
        value: result.value,
        content: sanitize(result.content).freeze,
        status: result.status,
        error: result.error,
        artifacts: result.artifacts,
        presentation_content: result.presentation_content
      )
    end

    def framework_prompt(key, **locals)
      return agent.render_framework_prompt(key, **locals) if agent
      FrameworkPrompts.for_runtime(runtime).render(key, locals:)
    end

    # Models sometimes quote scalars, such as <tt>"90"</tt> for an integer.
    class ScalarCoercion # :nodoc:
      INTEGER = /\A-?\d+\z/
      NUMBER = /\A-?\d+(?:\.\d+)?(?:[eE][-+]?\d+)?\z/

      def initialize(schema)
        @schema = schema
      end

      def coerce(value) = coerce_value(@schema, value)

      private

      def coerce_value(schema, value)
        return value unless schema.is_a?(Hash)

        case value
        when String then coerce_string(Array(schema["type"]).map(&:to_s), value)
        when Hash then coerce_object(schema, value)
        when Array then coerce_array(schema["items"], value)
        else value
        end
      end

      def coerce_object(schema, value)
        properties = schema.fetch("properties", {})
        additional = schema["additionalProperties"]
        changes = value.each_with_object({}) do |(key, child), result|
          coerced = coerce_value(properties[key.to_s] || (additional if additional.is_a?(Hash)), child)
          result[key] = coerced unless coerced.equal?(child)
        end
        changes.empty? ? value : value.to_h.merge(changes)
      end

      def coerce_array(schema, value)
        return value unless schema.is_a?(Hash)

        coerced = value.map { |child| coerce_value(schema, child) }
        unchanged = coerced.zip(value).all? { |new_value, old_value| new_value.equal?(old_value) }
        unchanged ? value : coerced
      end

      def coerce_string(types, value)
        return value if types.empty? || types.include?("string")

        if types.include?("integer") && value.match?(INTEGER)
          Integer(value, 10)
        elsif types.include?("number") && value.match?(NUMBER)
          number = value.match?(INTEGER) ? Integer(value, 10) : Float(value)
          number.finite? ? number : value
        elsif types.include?("boolean") && %w[true false].include?(value)
          value == "true"
        else
          value
        end
      end
    end

    class SchemaValidator # :nodoc:
      REGEXP_TIMEOUT = 0.05

      def initialize(schema, prompt_renderer: nil)
        @schema = schema
        prompts = FrameworkPrompts.new
        @prompt_renderer = prompt_renderer || ->(key, **locals) { prompts.render(key, locals:) }
      end

      def validate(value)
        errors = []
        validate_value(@schema, value, "$", errors)
        errors
      end

      private

      def validate_value(schema, value, path, errors)
        return unless schema.is_a?(Hash)

        validate_type(schema["type"], value, path, errors)
        validate_enum(schema["enum"], value, path, errors)
        validate_number(schema, value, path, errors) if value.is_a?(Numeric)
        validate_string(schema, value, path, errors) if value.is_a?(String)
        validate_object(schema, value, path, errors) if value.is_a?(Hash)
        validate_array(schema, value, path, errors) if value.is_a?(Array)
      end

      def validate_type(type, value, path, errors)
        return if type.nil? || Array(type).any? { |candidate| type_matches?(candidate, value) }

        errors << prompt("tools/validation/schema/type", path:, types: Array(type))
      end

      def validate_enum(enum, value, path, errors)
        return if enum.nil? || enum.include?(value)

        errors << prompt("tools/validation/schema/enum", path:, values: enum)
      end

      def validate_number(schema, value, path, errors)
        minimum = schema["minimum"]
        maximum = schema["maximum"]
        errors << prompt("tools/validation/schema/minimum", path:, minimum:) if minimum && value < minimum
        errors << prompt("tools/validation/schema/maximum", path:, maximum:) if maximum && value > maximum
      end

      def validate_object(schema, value, path, errors)
        properties = schema.fetch("properties", {})
        required = schema.fetch("required", [])

        required.each do |key|
          errors << prompt("tools/validation/schema/required", path: "#{path}.#{key}") unless key?(value, key)
        end

        value.each do |key, child|
          property_schema = properties[key.to_s]
          if property_schema
            validate_value(property_schema, child, "#{path}.#{key}", errors)
          elsif schema["additionalProperties"] == false
            errors << prompt("tools/validation/schema/additional_property", path: "#{path}.#{key}")
          elsif schema["additionalProperties"].is_a?(Hash)
            validate_value(schema["additionalProperties"], child, "#{path}.#{key}", errors)
          end
        end
      end

      def validate_string(schema, value, path, errors)
        minimum = schema["minLength"]
        maximum = schema["maxLength"]
        pattern = schema["pattern"]
        errors << prompt("tools/validation/schema/min_length", path:, minimum:) if minimum && value.length < minimum
        errors << prompt("tools/validation/schema/max_length", path:, maximum:) if maximum && value.length > maximum
        if pattern && !Regexp.new(pattern, timeout: REGEXP_TIMEOUT).match?(value)
          errors << prompt("tools/validation/schema/invalid_format", path:)
        end
      rescue Regexp::TimeoutError
        errors << prompt("tools/validation/schema/invalid_format", path:)
      rescue RegexpError
        errors << prompt("tools/validation/schema/invalid_pattern", path:)
      end

      def validate_array(schema, value, path, errors)
        minimum = schema["minItems"]
        maximum = schema["maxItems"]
        errors << prompt("tools/validation/schema/min_items", path:, minimum:) if minimum && value.length < minimum
        errors << prompt("tools/validation/schema/max_items", path:, maximum:) if maximum && value.length > maximum
        return unless schema["items"].is_a?(Hash)

        value.each_with_index do |child, index|
          validate_value(schema["items"], child, "#{path}[#{index}]", errors)
        end
      end

      def type_matches?(type, value)
        case type.to_s
        when "object" then value.is_a?(Hash)
        when "array" then value.is_a?(Array)
        when "string" then value.is_a?(String)
        when "integer" then value.is_a?(Integer)
        when "number" then value.is_a?(Numeric)
        when "boolean" then value == true || value == false
        when "null" then value.nil?
        else false
        end
      end

      def key?(value, key)
        value.key?(key) || value.key?(key.to_sym)
      end

      def prompt(key, **locals)
        @prompt_renderer.call(key, **locals)
      end
    end
  end
end
