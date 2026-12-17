# frozen_string_literal: true

require File.expand_path('../test_helper', __dir__)

# Covers who may change or delete an existing issue note through the public
# endpoint, and what is left of the journal afterwards.
class IssueNoteToolsTest < Redmine::ControllerTest
  tests McpController
  fixtures :projects, :users, :email_addresses, :roles, :members, :member_roles,
           :issues, :issue_statuses, :trackers, :projects_trackers, :enumerations, :enabled_modules,
           :workflows, :journals, :journal_details

  MANAGER = 2
  DEVELOPER = 3
  READ = 'view_project view_issues'
  TOOLS = { 'update_issue_note' => { 'notes' => 'Changed' }, 'delete_issue_note' => {} }.freeze

  def setup
    Setting.rest_api_enabled = '1'
    Setting.plugin_redmine_mcp = RedmineMcp::Settings::DEFAULTS.merge('enabled' => '1', 'read_only' => '0')
    Setting.clear_cache
    User.current = nil
    Role.all.each do |role|
      role.remove_permission!(:edit_issue_notes, :edit_own_issue_notes, :set_notes_private, :view_private_notes)
    end
    @own = note(MANAGER)
    @other = note(DEVELOPER)
  end

  def teardown
    Setting.clear_cache
    User.current = nil
  end

  def test_update_replaces_the_text_and_records_the_editor
    allow_manager(:edit_issue_notes)

    result = succeed('update_issue_note', 'journal_id' => @other.id, 'notes' => 'Corrected')

    @other.reload
    assert_equal 'Corrected', @other.notes
    assert_equal MANAGER, @other.updated_by_id
    assert_equal DEVELOPER, @other.user_id
    assert_equal [@other.id, 1, 'Corrected', false],
                 result.values_at('journal_id', 'issue_id', 'notes', 'private_notes')
    assert_match %r{/issues/1\z}, result['url']
  end

  def test_delete_removes_the_note_from_the_issue
    allow_manager(:edit_own_issue_notes)

    result = succeed('delete_issue_note', 'journal_id' => @own.id)

    assert result['deleted']
    assert_equal 'Original', result['note']['notes']
    assert_not_includes journal_ids, @own.id
    refuse(/No visible issue note/, 'delete_issue_note', 'journal_id' => @own.id)
  end

  def test_delete_keeps_the_field_changes_in_the_same_journal
    allow_manager(:edit_own_issue_notes)
    @own.details.create!(property: 'attr', prop_key: 'status_id', old_value: '1', value: '2')

    succeed('delete_issue_note', 'journal_id' => @own.id)

    assert_includes journal_ids, @own.id
    assert_equal 1, @own.reload.details.size
    assert_predicate @own.notes, :blank?
  end

  def test_the_own_note_permission_does_not_reach_other_peoples_notes
    allow_manager(:edit_own_issue_notes)

    TOOLS.each do |name, arguments|
      refuse(/permission/, name, arguments.merge('journal_id' => @other.id))
      assert_equal 'Original', @other.reload.notes
      succeed(name, arguments.merge('journal_id' => @own.id))
    end
  end

  def test_the_tools_are_hidden_and_refused_without_either_permission
    post_rpc('tools/list', {}, api_key_headers)
    assert_empty TOOLS.keys & json_body['result']['tools'].pluck('name')

    TOOLS.each do |name, arguments|
      call_tool(name, arguments.merge('journal_id' => @own.id))
      assert_match(/Tool not found/, json_body.dig('error', 'data'))
      call_tool(name, arguments.merge('journal_id' => Journal.maximum(:id) + 1))
      assert_response :forbidden
    end
    assert_equal 'Original', @own.reload.notes
  end

  def test_the_challenge_follows_who_wrote_the_note
    allow_manager(:edit_own_issue_notes, :edit_issue_notes)

    TOOLS.each do |name, arguments|
      { @own => 'edit_own_issue_notes', @other => 'edit_issue_notes' }.each do |journal, scope|
        call_tool(name, arguments.merge('journal_id' => journal.id), oauth: READ)
        assert_challenge scope
      end
      call_tool(name, arguments.merge('journal_id' => @other.id), oauth: "#{READ} edit_own_issue_notes")
      assert_challenge 'edit_issue_notes'
      assert_equal 'Original', @other.reload.notes

      call_tool(name, arguments.merge('journal_id' => @other.id), oauth: "#{READ} edit_issue_notes")
      assert_not json_body['result']['isError'], name
      @other.update_column(:notes, 'Original')
    end
  end

  def test_the_challenge_follows_the_roles_in_the_notes_project
    allow_manager(:edit_issue_notes)
    Role.find(2).add_permission!(:edit_own_issue_notes)

    call_tool('delete_issue_note', { 'journal_id' => @own.id }, oauth: "#{READ} edit_own_issue_notes")

    assert_challenge 'edit_issue_notes'
  end

  def test_an_administrator_is_challenged_for_admin_despite_a_role_in_another_project
    Role.find(2).add_permission!(:edit_issue_notes)
    User.find(MANAGER).update_column(:admin, true)

    TOOLS.each do |name, arguments|
      call = arguments.merge('journal_id' => @other.id)
      [READ, "#{READ} edit_issue_notes"].each do |scopes|
        call_tool(name, call, oauth: scopes)
        assert_challenge 'admin'
      end
      call_tool(name, call, oauth: "#{READ} admin")
      assert_not json_body['result']['isError'], name
    end
  end

  def test_a_note_on_an_issue_the_token_cannot_read_is_out_of_reach
    allow_manager(:edit_issue_notes)

    TOOLS.each do |name, arguments|
      call_tool(name, arguments.merge('journal_id' => @other.id), oauth: 'view_project edit_issue_notes')
      assert_match(/No visible issue note/, error_text)
    end
    assert_equal 'Original', @other.reload.notes
  end

  def test_a_note_on_an_issue_the_user_cannot_see_is_out_of_reach
    allow_manager(:edit_issue_notes)
    Issue.find(1).update_columns(is_private: true, author_id: DEVELOPER, assigned_to_id: nil)
    Role.find(1).update!(issues_visibility: 'own')

    TOOLS.each { |name, arguments| refuse(/No visible issue note/, name, arguments.merge('journal_id' => @other.id)) }
    assert_equal 'Original', @other.reload.notes
  end

  def test_other_peoples_private_notes_need_the_private_note_permission
    allow_manager(:edit_issue_notes)
    @other.update_column(:private_notes, true)
    call = { 'journal_id' => @other.id, 'notes' => 'Changed' }

    refuse(/No visible issue note/, 'update_issue_note', call)

    allow_manager(:view_private_notes)
    call_tool('update_issue_note', call, oauth: "#{READ} edit_issue_notes")
    assert_match(/No visible issue note/, error_text)
    assert_equal 'Original', @other.reload.notes

    call_tool('update_issue_note', call, oauth: "#{READ} edit_issue_notes view_private_notes")
    assert_not json_body['result']['isError']
  end

  def test_the_challenge_does_not_reveal_a_hidden_note
    allow_manager(:edit_own_issue_notes, :edit_issue_notes, :view_private_notes, :set_notes_private)
    @other.update_column(:private_notes, true)

    challenges = [@other.id, Journal.maximum(:id) + 1].map do |id|
      call_tool('update_issue_note', { 'journal_id' => id, 'private' => false }, oauth: READ)
      assert_response :forbidden
      response.headers['WWW-Authenticate']
    end

    assert_equal 1, challenges.uniq.size
  end

  def test_changing_the_privacy_needs_its_own_permission
    allow_manager(:edit_own_issue_notes)
    refuse(/permission/, 'update_issue_note', 'journal_id' => @own.id, 'private' => true, 'notes' => 'Changed')
    assert_equal ['Original', false], [@own.reload.notes, @own.private_notes?]
    succeed('update_issue_note', 'journal_id' => @own.id, 'private' => false, 'notes' => 'Same privacy')

    allow_manager(:set_notes_private)
    scopes = "#{READ} edit_own_issue_notes"
    call_tool('update_issue_note', { 'journal_id' => @own.id, 'private' => true }, oauth: scopes)
    assert_challenge 'edit_own_issue_notes set_notes_private'

    assert succeed('update_issue_note', 'journal_id' => @own.id, 'private' => true)['private_notes']
    assert_not succeed('update_issue_note', 'journal_id' => @own.id, 'private' => false)['private_notes']
    assert_equal 'Same privacy', @own.reload.notes
  end

  def test_no_scope_is_asked_for_when_a_privacy_change_would_still_be_refused
    { @other => %i[edit_own_issue_notes set_notes_private], @own => %i[edit_own_issue_notes] }.each do |journal, granted|
      Role.find(1).remove_permission!(:set_notes_private)
      allow_manager(*granted)

      call_tool('update_issue_note', { 'journal_id' => journal.id, 'private' => true }, oauth: READ)

      assert_match(/permission/, error_text)
      assert_not journal.reload.private_notes?
    end
  end

  def test_unusable_updates_are_refused
    allow_manager(:edit_issue_notes)
    changes_only = Journal.create!(journalized: Issue.find(1), user_id: MANAGER,
                                   details: [JournalDetail.new(property: 'attr', prop_key: 'status_id', value: '2')])

    ['', "  \n", "\u00A0"].each do |blank|
      refuse(/delete_issue_note/, 'update_issue_note', 'journal_id' => @own.id, 'notes' => blank)
    end
    refuse(/Nothing to update/, 'update_issue_note', 'journal_id' => @own.id)
    refuse(/No visible issue note/, 'update_issue_note', 'journal_id' => changes_only.id, 'notes' => 'New')
    assert_equal 'Original', @own.reload.notes
  end

  private

  def note(user_id)
    Journal.create!(journalized: Issue.find(1), user_id: user_id, notes: 'Original')
  end

  def allow_manager(*permissions)
    Role.find(1).add_permission!(*permissions)
  end

  def journal_ids
    succeed('get_issue', 'id' => 1)['journals'].pluck('id')
  end

  def assert_challenge(scope)
    assert_response :forbidden
    assert_includes response.headers['WWW-Authenticate'], "scope=\"#{scope}\""
  end

  def api_key_headers
    { 'X-Redmine-API-Key' => User.find(MANAGER).api_key }
  end

  def oauth_headers(scopes)
    application = Doorkeeper::Application.create!(
      name: 'Issue note tools test', redirect_uri: 'https://client.example/callback', scopes: scopes
    )
    token = Doorkeeper::AccessToken.create!(
      application_id: application.id, resource_owner_id: MANAGER, scopes: scopes, expires_in: 7200
    )
    { 'Authorization' => "Bearer #{token.plaintext_token}" }
  end

  def post_rpc(method, params, headers)
    @request.headers.merge!('Authorization' => nil, 'X-Redmine-API-Key' => nil)
    @request.headers.merge!(headers)
    post :handle, body: { jsonrpc: '2.0', id: 1, method: method, params: params }.to_json
  end

  def call_tool(name, arguments, oauth: nil)
    post_rpc('tools/call', { 'name' => name, 'arguments' => arguments }, oauth ? oauth_headers(oauth) : api_key_headers)
  end

  def succeed(name, arguments)
    call_tool(name, arguments)
    assert_response :success
    assert_not json_body.key?('error'), json_body['error'].inspect
    assert_not json_body['result']['isError'], json_body['result']['content'].first['text']
    json_body['result']['structuredContent']
  end

  def refuse(message, name, arguments)
    call_tool(name, arguments)
    assert_match message, error_text
  end

  def error_text
    assert_response :success
    assert json_body.dig('result', 'isError'), "expected a tool error, got #{response.body[0, 300]}"
    json_body['result']['content'].first['text']
  end

  def json_body = JSON.parse(response.body)
end
