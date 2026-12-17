# frozen_string_literal: true

module RedmineMcp
  module Tools
    class UpdateIssueNote < Base
      include IssueNoteHelpers
      extend IssueNoteHelpers::EditPermissions

      tool_name 'update_issue_note'
      title 'Update issue note'
      description 'Replace the text of an existing issue note (comment), or change whether it is private. ' \
                  'Only the fields given are changed. To remove a note, use delete_issue_note.'
      permission :edit_own_issue_notes
      write true
      input_schema(
        'type' => 'object',
        'properties' => {
          'journal_id' => { 'type' => 'integer',
                            'description' => 'Journal id of the note, from get_issue or add_issue_note. ' \
                                             'Not the issue id, and not the #note-N number shown in the browser.' },
          'notes' => { 'type' => 'string',
                       'description' => 'The complete new text. It replaces the old text, so include the parts to keep.' },
          'private' => { 'type' => 'boolean',
                         'description' => 'Make the note private or public. Also applies to field changes recorded ' \
                                          'in the same journal. Requires the set_notes_private permission.' }
        },
        'required' => %w[journal_id],
        'additionalProperties' => false
      )

      def self.required_permissions(arguments = {}, user: User.current)
        permissions = super
        return permissions unless arguments.key?('private')

        note = IssueNoteHelpers.readable_note(user, arguments['journal_id'])
        return permissions if note.nil? || note.private_notes? == arguments['private']

        # The call needs both, so when no role grants one of them, asking for the
        # other would be futile. With nothing to ask for, perform refuses it.
        privacy = challengeable(user, note.project, %i[set_notes_private])
        permissions.empty? || privacy.empty? ? [] : permissions + privacy
      end

      private

      def perform(arguments)
        note = fetch_editable_note(arguments['journal_id'])
        raise ToolError, 'Nothing to update' unless arguments.key?('notes') || arguments.key?('private')

        if arguments.key?('notes')
          if arguments['notes'].blank?
            raise ToolError, 'notes must not be empty. Use delete_issue_note to remove a note.'
          end

          note.notes = arguments['notes']
        end
        if arguments.key?('private') && arguments['private'] != note.private_notes?
          authorize!(:set_notes_private, note.project)
          note.private_notes = arguments['private']
        end

        if note.changed?
          note.updated_by = user
          raise ToolError, "Could not update note: #{note.errors.full_messages.join('; ')}" unless note.save
        end

        summarize_note(note)
      end
    end
  end
end
