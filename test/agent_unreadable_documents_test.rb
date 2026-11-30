# frozen_string_literal: true

require "test_helper"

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

  def test_unreadable_tool_presentation_reaches_the_model_as_its_workspace_reference
    sheet = LittleGhost::Content::Document.new(data: "xlsx bytes", media_type: XLSX, name: "export.xlsx")
    stored = LittleGhost::Artifact.materialized(
      reference: "workspace://artifacts/export.xlsx", bytes: 10, media_type: XLSX, name: "export.xlsx"
    )
    tool = LittleGhost::Tool.define(name: "export", description: "Exports a sheet") { "exported" }
    agent_class = Class.new(LittleGhost::Agent) do
      after_tool do |payload|
        result = payload.fetch(:result)
        LittleGhost::Support::Callbacks.replace(
          payload.merge(
            result: LittleGhost::Tool::ExecutionResult.new(
              content: result.content, status: result.status, error: result.error,
              artifacts: [stored], presentation_content: [sheet]
            )
          )
        )
      end
    end
    tool_use = LittleGhost::Content::ToolUse.new(id: "call-1", name: "export", input: {})
    model = PdfAndTextModel.new([tool_use], "done")
    agent = agent_class.new(model:, tools: [tool])

    agent.call("export it")

    presentation = model.requests.last.messages.last
    assert_equal :user, presentation.role
    assert_includes presentation.content.first.text, "workspace://artifacts/export.xlsx"
  ensure
    agent&.close
  end
end
