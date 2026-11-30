# frozen_string_literal: true

module LittleGhost
  class Agent
    # A document the current model cannot read reaches it as a notice instead.
    # When the artifacts lifecycle stored the document in the run workspace, the
    # notice names that copy so the agent can inspect or convert it with tools.
    # The conversation keeps the original block, so a later model that accepts
    # the type still receives the document itself.
    module UnreadableDocuments # :nodoc:
      NOTICE_NAME_BYTES = 200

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
        return messages unless messages.any? { |message| unreadable_documents?(message) }

        tool_descriptors = []
        messages.map do |message|
          descriptors = Array(message.metadata["little_ghost_artifacts"])
          tool_descriptors = descriptors.dup if message.role == :tool
          next message unless unreadable_documents?(message)

          references = if message.metadata["little_ghost_artifact_presentation"]
            presentation_references(message, tool_descriptors)
          else
            input_references(message, descriptors)
          end
          content = message.content.each_with_index.map do |block, index|
            unreadable_document?(block) ? unreadable_document_notice(block, references[index]) : block
          end
          Message.new(role: message.role, content:, metadata: message.metadata)
        end
      end

      def unreadable_documents?(message) = message.content.any? { |block| unreadable_document?(block) }

      def unreadable_document?(block)
        block.is_a?(Content::Document) && !model.accepts_document?(block.media_type)
      end

      # The artifacts lifecycle stores an input message's images and documents
      # in content order and records one descriptor per stored block.
      def input_references(message, descriptors)
        media = message.content.each_with_index.select do |block, _index|
          block.is_a?(Content::Image) || block.is_a?(Content::Document)
        end
        return {} unless media.length == descriptors.length

        media.zip(descriptors).to_h do |(block, index), descriptor|
          [index, (descriptor["reference"] if same_bytes?(block, descriptor))]
        end
      end

      # A presentation carries a stored Tool artifact under its stored name;
      # the descriptors live on the preceding Tool result message.
      def presentation_references(message, descriptors)
        message.content.each_with_index.to_h do |block, index|
          position = descriptors.index do |descriptor|
            same_bytes?(block, descriptor) && descriptor["name"] == block.name
          end
          [index, position && descriptors.delete_at(position)["reference"]]
        end
      end

      def same_bytes?(block, descriptor)
        descriptor["media_type"] == block.media_type && descriptor["bytes"] == block.data.bytesize
      end

      def unreadable_document_notice(block, reference)
        Content::Text.new(
          text: render_framework_prompt(
            "artifacts/presentation/notices/unreadable_document",
            name: notice_value(block.name),
            media_type: notice_value(block.media_type),
            bytes: block.data.bytesize,
            reference:
          )
        )
      end

      # Names come from uploads; keep them on one line inside the code span.
      def notice_value(value)
        value.to_s.gsub(/[[:cntrl:]`]/, "_").byteslice(0, NOTICE_NAME_BYTES).scrub("")
      end
    end
  end
end
