# frozen_string_literal: true

module LittleGhost
  class Agent
    # A document the current model cannot read reaches it as a notice instead.
    # When the artifacts lifecycle stored the document in the run workspace, the
    # notice names that copy so the agent can inspect or convert it with tools.
    # The conversation keeps the original block, so a later model that accepts
    # the type still receives the document itself.
    module UnreadableDocuments # :nodoc:
      private

      def request_with_readable_documents(request)
        messages = readable_documents(request.messages)
        return request if messages.equal?(request.messages)

        ModelRequest.new(
          messages:,
          tools: request.tools,
          settings: request.settings,
          output_schema: request.output_schema,
          tool_choice: request.tool_choice,
          required_capabilities: request.required_capabilities,
          cancellation_token: request.cancellation_token,
          deadline: request.deadline
        )
      end

      def readable_documents(messages)
        return messages unless messages.any? { |message| message.content.any? { |block| unreadable_document?(block) } }

        descriptors = messages.flat_map { |message| Array(message.metadata["little_ghost_artifacts"]) }
        messages.map do |message|
          next message unless message.content.any? { |block| unreadable_document?(block) }

          content = message.content.map do |block|
            unreadable_document?(block) ? unreadable_document_notice(block, descriptors) : block
          end
          Message.new(role: message.role, content:, metadata: message.metadata)
        end
      end

      def unreadable_document?(block)
        block.is_a?(Content::Document) && !model.accepts_document?(block.media_type)
      end

      def unreadable_document_notice(block, descriptors)
        bytes = block.data.bytesize
        descriptor = descriptors.find do |candidate|
          candidate["media_type"] == block.media_type && candidate["bytes"] == bytes &&
            (block.name.to_s.empty? || candidate["name"] == block.name)
        end
        Content::Text.new(
          text: render_framework_prompt(
            "artifacts/presentation/notices/unreadable_document",
            name: block.name,
            media_type: block.media_type,
            bytes:,
            reference: descriptor&.[]("reference")
          )
        )
      end
    end
  end
end
