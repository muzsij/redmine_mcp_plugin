# frozen_string_literal: true

module RedmineMcp
  module Tools
    class DeleteIssueNote < Base
      include IssueNoteHelpers
      extend IssueNoteHelpers::EditPermissions

      tool_name 'delete_issue_note'
      title 'Delete issue note'
      description 'Delete the text of an issue note (comment). Field changes recorded in the same journal, ' \
                  'and files attached with the note, are kept.'
      permission :edit_own_issue_notes
      write true
      destructive true
      input_schema(
        'type' => 'object',
        'properties' => {
          'journal_id' => { 'type' => 'integer',
                            'description' => 'Journal id of the note, from get_issue or add_issue_note. ' \
                                             'Not the issue id, and not the #note-N number shown in the browser.' }
        },
        'required' => %w[journal_id],
        'additionalProperties' => false
      )

      private

      # Redmine deletes a note by blanking its text: the journal may also hold
      # field changes, and one left with neither is not shown.
      def perform(arguments)
        note = fetch_editable_note(arguments['journal_id'])
        summary = summarize_note(note)

        note.notes = ''
        note.updated_by = user
        raise ToolError, "Could not delete note: #{note.errors.full_messages.join('; ')}" unless note.save

        { deleted: true, note: summary }
      end
    end
  end
end
