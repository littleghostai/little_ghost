# frozen_string_literal: true

require "test_helper"
require "tmpdir"

class AgentUnreadableDocumentsTest < Minitest::Test
  XLSX = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"

  class PdfAndTextModel
    include LittleGhost::ModelInterface

    attr_reader :requests

    def initialize(*contents)
      @contents = contents
      @requests = []
    end

    def accepts_document?(media_type) = media_type == "application/pdf" || media_type.start_with?("text/")

    def stream(request)
      @requests << request
      content = @contents.shift
      stop_reason = Array(content).any?(LittleGhost::Content::ToolUse) ? :tool_use : :end_turn
      message = LittleGhost::Message.new(role: :assistant, content:)
      response = LittleGhost::ModelResponse.new(message:, stop_reason:, usage: LittleGhost::Usage.new)
      [LittleGhost::StreamEvent.build(:message_stop, response:)].each
    end
  end

  def test_unreadable_input_document_reaches_the_model_as_its_workspace_reference
    sheet = LittleGhost::Content::Document.new(data: "xlsx bytes", media_type: XLSX, name: "budget.xlsx")
    message = LittleGhost::Message.new(
      role: :user,
      content: ["Summarize this", sheet],
      metadata: {little_ghost_artifacts: [
        {reference: "workspace://artifacts/budget.xlsx", name: "budget.xlsx", media_type: XLSX, bytes: 10}
      ]}
    )
    model = PdfAndTextModel.new("done")

    result = LittleGhost::Agent.new(model:).call(message)

    sent = model.requests.first.messages.last.content
    assert_equal "Summarize this", sent.first.text
    assert_instance_of LittleGhost::Content::Text, sent.last
    assert_includes sent.last.text, "`budget.xlsx`"
    assert_includes sent.last.text, XLSX
    assert_includes sent.last.text, "workspace://artifacts/budget.xlsx"
    assert_includes result.messages.find { |item| item.role == :user }.content, sheet
  end

  def test_input_document_stored_by_the_artifacts_hook_keeps_its_reference_when_its_name_is_sanitized
    sheet = LittleGhost::Content::Document.new(data: "xlsx bytes", media_type: XLSX, name: "Presupuesto año `2024`.xlsx")
    hook = LittleGhost::Runtime::Hooks::Artifacts.configured.new
    model = PdfAndTextModel.new("done")

    with_run(LittleGhost::Message.new(role: :user, content: ["Summarize this", sheet])) do |run|
      hook.prepare_execution(run)
      LittleGhost::Agent.new(model:).call(run.invocation.message)

      reference = run.invocation.message.metadata.fetch("little_ghost_artifacts").fetch(0).fetch("reference")
      notice = model.requests.first.messages.last.content.last.text
      assert_includes notice, reference
      assert_includes notice, "`Presupuesto año _2024_.xlsx`"
      assert_equal "xlsx bytes", File.binread(run.workspace.resolve(reference))
    end
  end

  def test_unreadable_document_without_a_workspace_copy_says_so
    sheet = LittleGhost::Content::Document.new(data: "xlsx bytes", media_type: XLSX, name: "budget.xlsx")
    model = PdfAndTextModel.new("done")

    LittleGhost::Agent.new(model:).call(LittleGhost::Message.new(role: :user, content: [sheet]))

    notice = model.requests.first.messages.last.content.first
    assert_includes notice.text, "`budget.xlsx`"
    assert_includes notice.text, "no workspace copy is available"
  end

  def test_readable_documents_reach_the_model_unchanged
    pdf = LittleGhost::Content::Document.new(data: "pdf", media_type: "application/pdf", name: "guide.pdf")
    csv = LittleGhost::Content::Document.new(data: "a,b\n", media_type: "text/csv", name: "rows.csv")
    model = PdfAndTextModel.new("done")

    LittleGhost::Agent.new(model:).call(LittleGhost::Message.new(role: :user, content: [pdf, csv]))

    assert_equal [pdf, csv], model.requests.first.messages.last.content
  end

  def test_each_unreadable_tool_presentation_reaches_the_model_as_its_own_workspace_reference
    sheets = %w[first second].to_h do |name|
      [name, LittleGhost::Content::Document.new(data: "same size", media_type: XLSX, name: "report.xlsx")]
    end
    stored = sheets.to_h do |name, sheet|
      [name, LittleGhost::Artifact.materialized(
        reference: "workspace://artifacts/#{name}/report.xlsx", bytes: sheet.data.bytesize, media_type: XLSX, name: "report.xlsx"
      )]
    end
    tools = sheets.keys.map { |name| LittleGhost::Tool.define(name:, description: "Exports a sheet") { "exported" } }
    agent_class = Class.new(LittleGhost::Agent) do
      after_tool do |payload|
        result = payload.fetch(:result)
        name = payload.fetch(:tool).tool_name
        LittleGhost::Support::Callbacks.replace(
          payload.merge(
            result: LittleGhost::Tool::ExecutionResult.new(
              content: result.content, status: result.status, error: result.error,
              artifacts: [stored.fetch(name)], presentation_content: [sheets.fetch(name)]
            )
          )
        )
      end
    end
    uses = sheets.keys.map { |name| LittleGhost::Content::ToolUse.new(id: "call-#{name}", name:, input: {}) }
    model = PdfAndTextModel.new(uses, "done")
    agent = agent_class.new(model:, tools:)

    agent.call("export both")

    notices = model.requests.last.messages.last(2).map { |message| message.content.first.text }
    assert_includes notices.first, "workspace://artifacts/first/report.xlsx"
    assert_includes notices.last, "workspace://artifacts/second/report.xlsx"
  ensure
    agent&.close
  end

  private

  def with_run(message)
    Dir.mktmpdir do |root|
      workspace = LittleGhost::Workspace.new(root:, paths: {artifacts: "artifacts"}).open
      run = LittleGhost::Run.new(
        invocation: LittleGhost::Invocation.new(message:),
        runtime: TestRuntime.new,
        entrypoint_class: LittleGhost::Agent,
        workspace:
      )
      yield run
    ensure
      run&.close
      workspace&.close
    end
  end
end
