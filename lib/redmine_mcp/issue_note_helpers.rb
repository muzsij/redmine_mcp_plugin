# frozen_string_literal: true

module RedmineMcp
  # Shared by the tools that change an existing issue note, so that they find,
  # authorize, and render it the same way.
  module IssueNoteHelpers
    module EditPermissions
      # Core accepts edit_issue_notes for every note and edit_own_issue_notes for
      # the caller's own. The note's project decides, as roles differ between
      # projects. Without a readable note any project does, which also keeps the
      # challenge from confirming that a hidden note exists.
      def required_permissions(arguments = {}, user: User.current)
        note = IssueNoteHelpers.readable_note(user, arguments['journal_id'])
        return challengeable_anywhere(user, %i[edit_own_issue_notes edit_issue_notes]) if note.nil?

        candidates = note.user_id == user.id ? %i[edit_own_issue_notes edit_issue_notes] : %i[edit_issue_notes]
        challengeable(user, note.project, candidates)
      end
    end

    # The issue note with this journal id, or nil when it is missing, hidden from
    # the caller, or only records field changes. Journal.visible applies roles
    # alone, so the token's scopes are checked on the issue and on private notes.
    # Takes raw arguments: required_permissions runs before they are validated.
    def self.readable_note(user, id)
      note = Journal.visible(user).where(journalized_type: 'Issue').find_by(id: Tools::Base.numeric_id(id))
      return if note.nil? || note.notes.blank? || !note.issue.visible?(user)
      return note if !note.private_notes? || note.user_id == user.id

      note if user.allowed_to?(:view_private_notes, note.project)
    end

    private

    # One refusal whether the note is missing or hidden, so the message does not
    # confirm that it exists.
    def fetch_editable_note(id)
      note = IssueNoteHelpers.readable_note(user, id)
      raise ToolError, "No visible issue note with journal id #{id.inspect}" if note.nil?
      raise ToolError, 'You do not have permission to do that' unless note.editable_by?(user)

      note
    end

    def summarize_note(note)
      {
        journal_id: note.id,
        issue_id: note.journalized_id,
        url: issue_url(note.issue),
        user: identity(note.user),
        notes: note.notes,
        private_notes: note.private_notes?,
        created_on: iso(note.created_on),
        updated_on: iso(note.updated_on)
      }
    end
  end
end
