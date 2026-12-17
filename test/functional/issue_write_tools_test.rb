# frozen_string_literal: true

require File.expand_path('../test_helper', __dir__)

# Covers what the issue write tools may touch and what they report back: an
# issue the token cannot read stays out of reach, and a field Redmine does not
# let the caller set is an error rather than a success that changed nothing.
class IssueWriteToolsTest < Redmine::ControllerTest
  tests McpController
  fixtures :projects, :users, :email_addresses, :roles, :members, :member_roles,
           :issues, :issue_statuses, :trackers, :projects_trackers, :enumerations, :enabled_modules,
           :time_entries, :issue_categories, :versions, :issue_relations, :workflows,
           :journals, :journal_details, :custom_fields, :custom_fields_projects,
           :custom_fields_trackers, :custom_values

  MANAGER = 2
  DEVELOPER = 3

  def setup
    Setting.rest_api_enabled = '1'
    Setting.plugin_redmine_mcp = RedmineMcp::Settings::DEFAULTS.merge('enabled' => '1', 'read_only' => '0')
    Setting.clear_cache
    User.current = nil
  end

  def teardown
    Setting.clear_cache
    User.current = nil
  end

  # --- issues the token cannot read -----------------------------------------

  def test_writes_refuse_an_issue_the_token_cannot_read
    writes = {
      'update_issue' => ['edit_issues', { 'id' => 1, 'subject' => 'Blind edit' }],
      'add_issue_note' => ['add_issue_notes', { 'id' => 1, 'notes' => 'Blind note' }],
      'add_issue_relation' => ['manage_issue_relations', { 'issue_id' => 1, 'issue_to_id' => 3 }],
      'create_time_entry' => ['log_time', { 'issue_id' => 1, 'hours' => 1, 'activity' => 'Design' }],
      'create_issue' => ['add_issues manage_subtasks',
                         { 'project' => 'ecookbook', 'subject' => 'Blind child', 'parent_issue_id' => 1 }]
    }

    writes.each do |name, (scopes, arguments)|
      assert_no_difference %w[Journal.count IssueRelation.count TimeEntry.count Issue.count], name do
        call_tool(name, arguments, oauth: "view_project #{scopes}")
        assert_match(/No visible issue with id 1/, error_text, name)
      end
      assert_equal 'Cannot print recipes', Issue.find(1).subject

      call_tool(name, arguments, oauth: "view_project view_issues #{scopes}")
      assert_not json_body['result']['isError'], "#{name}: #{json_body['result']['content'].first['text']}"
      Issue.find(1).update_column(:subject, 'Cannot print recipes')
    end
  end

  # --- notes ----------------------------------------------------------------

  def test_update_issue_notes_need_the_note_permission
    Role.all.each { |role| role.remove_permission!(:add_issue_notes) }

    assert_no_difference 'Journal.count' do
      call_tool('update_issue', { 'id' => 1, 'notes' => 'Not allowed' })
      assert_response :forbidden
    end
    succeed('update_issue', 'id' => 1, 'subject' => 'Still editable')
  end

  def test_notes_honor_the_tracker_level_note_permission
    restrict_manager_to_trackers(:add_issue_notes, [2])

    assert_no_difference 'Journal.count' do
      refuse(/permission/, 'update_issue', 'id' => 1, 'notes' => 'Not allowed')
      refuse(/permission/, 'add_issue_note', 'id' => 1, 'notes' => 'Not allowed')
    end
  end

  # Core sets the tracker first, so the note needs permission on the new one.
  def test_notes_are_authorized_against_the_tracker_the_update_sets
    change = { 'id' => 1, 'tracker' => 'Feature request', 'notes' => 'With a new tracker' }

    restrict_manager_to_trackers(:add_issue_notes, [1])
    assert_no_difference 'Journal.count' do
      refuse(/permission/, 'update_issue', change)
    end
    assert_equal 1, Issue.find(1).tracker_id

    restrict_manager_to_trackers(:add_issue_notes, [2])
    succeed('update_issue', change)
    assert_equal 2, Issue.find(1).tracker_id
    assert_equal 'With a new tracker', Issue.find(1).journals.order(:id).last.notes
  end

  # --- dates, estimate, privacy ---------------------------------------------

  def test_update_issue_sets_dates_estimate_and_privacy
    Role.find(1).add_permission!(:set_issues_private)

    result = succeed('update_issue', 'id' => 1, 'start_date' => '2026-12-01', 'due_date' => '2026-12-24',
                                     'estimated_hours' => 2.5, 'is_private' => true)

    issue = Issue.find(1)
    assert_equal [Date.new(2026, 12, 1), Date.new(2026, 12, 24), 2.5, true],
                 [issue.start_date, issue.due_date, issue.estimated_hours, issue.is_private?]
    assert_equal ['2026-12-01', '2026-12-24', 2.5, true],
                 result.values_at('start_date', 'due_date', 'estimated_hours', 'is_private')
    assert_equal %w[due_date estimated_hours is_private start_date],
                 issue.journals.order(:id).last.details.map(&:prop_key).sort
  end

  def test_update_issue_clears_dates_and_estimate_with_none
    Issue.find(1).update_columns(start_date: '2026-12-01', due_date: '2026-12-24', estimated_hours: 3)

    succeed('update_issue', 'id' => 1, 'start_date' => 'none', 'due_date' => 'none', 'estimated_hours' => 'none')

    issue = Issue.find(1)
    assert_equal [nil, nil, nil], [issue.start_date, issue.due_date, issue.estimated_hours]
  end

  def test_create_issue_sets_dates_estimate_and_privacy
    Role.find(1).add_permission!(:set_issues_private)

    result = succeed('create_issue', 'project' => 'ecookbook', 'tracker' => 'Bug', 'subject' => 'Planned',
                                     'start_date' => '2026-12-01', 'due_date' => '2026-12-24',
                                     'estimated_hours' => 4, 'is_private' => true)

    issue = Issue.find(result['id'])
    assert_equal [Date.new(2026, 12, 1), Date.new(2026, 12, 24), 4.0, true],
                 [issue.start_date, issue.due_date, issue.estimated_hours, issue.is_private?]
    assert_equal ['2026-12-01', '2026-12-24', 4.0, true],
                 result.values_at('start_date', 'due_date', 'estimated_hours', 'is_private')
  end

  def test_malformed_dates_and_hours_are_refused
    { 'due_date' => 'next friday', 'start_date' => '2026-13-01', 'estimated_hours' => 'a lot' }.each do |field, value|
      refuse(/#{field} must be/, 'update_issue', 'id' => 1, field => value)
    end
    refuse(/Due date must be greater than start date/, 'update_issue',
           'id' => 1, 'start_date' => '2026-12-24', 'due_date' => '2026-12-01')
  end

  def test_privacy_needs_the_role_permission
    Role.find(1).remove_permission!(:set_issues_private, :set_own_issues_private)

    refuse(/Not allowed to set is_private/, 'update_issue', 'id' => 1, 'is_private' => true)
    refuse(/Not allowed to set is_private/, 'create_issue',
           'project' => 'ecookbook', 'tracker' => 'Bug', 'subject' => 'x', 'is_private' => true)

    assert_not Issue.find(1).is_private?
  end

  def test_own_privacy_permission_does_not_reach_other_peoples_issues
    Role.all.each { |role| role.remove_permission!(:set_issues_private) }
    Role.find(1).add_permission!(:set_own_issues_private)
    own = Issue.generate!(project_id: 1, author_id: MANAGER)
    foreign = Issue.generate!(project_id: 1, author_id: DEVELOPER)

    succeed('update_issue', 'id' => own.id, 'is_private' => true)
    refuse(/Not allowed to set is_private/, 'update_issue', 'id' => foreign.id, 'is_private' => true)

    assert own.reload.is_private?
    assert_not foreign.reload.is_private?
  end

  def test_privacy_challenges_for_the_scope_the_issue_needs
    Role.find(1).add_permission!(:set_issues_private, :set_own_issues_private)
    foreign = Issue.generate!(project_id: 1, author_id: DEVELOPER)
    private_issue = Issue.generate!(project_id: 1, author_id: DEVELOPER, is_private: true)
    own = Issue.generate!(project_id: 1, author_id: MANAGER)
    scopes = 'view_project view_issues edit_issues'

    [[foreign, true, scopes],
     [foreign, true, "#{scopes} set_own_issues_private"],
     [private_issue, false, scopes]].each do |issue, value, granted|
      call_tool('update_issue', { 'id' => issue.id, 'is_private' => value }, oauth: granted)
      assert_response :forbidden
      assert_match(/scope="[^"]*\bset_issues_private\b/, response.headers['WWW-Authenticate'])
      assert_equal !value, issue.reload.is_private?
    end

    call_tool('update_issue', { 'id' => own.id, 'is_private' => true }, oauth: "#{scopes} set_own_issues_private")
    assert_not json_body['result']['isError']
    assert own.reload.is_private?
  end

  # The user is Manager (role 1) in ecookbook and Developer (role 2) in
  # onlinestore. Only the role in the issue's own project can make it private,
  # so a scope that would work elsewhere must not be asked for.
  def test_privacy_challenge_follows_the_roles_in_the_issues_project
    Role.all.each { |role| role.remove_permission!(:set_issues_private, :set_own_issues_private) }
    Role.find(1).add_permission!(:set_own_issues_private)
    Role.find(2).add_permission!(:set_issues_private)
    own = Issue.generate!(project_id: 1, author_id: MANAGER)
    foreign = Issue.generate!(project_id: 1, author_id: DEVELOPER)
    scopes = 'view_project view_issues edit_issues add_issues'
    calls = [['update_issue', { 'id' => own.id, 'is_private' => true }],
             ['create_issue', { 'project' => 'ecookbook', 'tracker' => 'Bug', 'subject' => 'x', 'is_private' => true }]]

    calls.each do |name, arguments|
      [scopes, "#{scopes} set_issues_private"].each do |granted|
        call_tool(name, arguments, oauth: granted)
        assert_response :forbidden, "#{name} with #{granted}"
        assert_match(/scope="[^"]*\bset_own_issues_private\b/, response.headers['WWW-Authenticate'])
        assert_no_match(/\bset_issues_private\b/, response.headers['WWW-Authenticate'])
      end
      call_tool(name, arguments, oauth: "#{scopes} set_own_issues_private")
      assert_not json_body['result']['isError'], name
    end

    call_tool('update_issue', { 'id' => foreign.id, 'is_private' => true }, oauth: scopes)
    assert_match(/Not allowed to set is_private/, error_text, 'no scope can help here, so none is asked for')
  end

  def test_privacy_challenges_an_administrator_without_a_role_for_the_admin_scope
    Role.all.each { |role| role.remove_permission!(:set_issues_private, :set_own_issues_private) }
    User.find(MANAGER).update_column(:admin, true)

    call_tool('update_issue', { 'id' => 1, 'is_private' => true }, oauth: 'view_project view_issues edit_issues')

    assert_response :forbidden
    assert_includes response.headers['WWW-Authenticate'], 'scope="admin"'
  end

  # A scope that a role elsewhere grants does not help in this project.
  def test_an_administrator_is_challenged_for_admin_despite_a_role_in_another_project
    permissions = %i[set_issues_private set_own_issues_private edit_time_entries edit_own_time_entries]
    Role.all.each { |role| role.remove_permission!(*permissions) }
    Role.find(2).add_permission!(*permissions)
    User.find(MANAGER).update_column(:admin, true)
    entry = TimeEntry.generate!(user_id: MANAGER, author_id: MANAGER, project_id: 1, issue_id: 1)
    scopes = 'view_project view_issues view_time_entries edit_issues'

    { 'update_issue' => { 'id' => 1, 'is_private' => true },
      'update_time_entry' => { 'id' => entry.id, 'comments' => 'Changed' } }.each do |name, arguments|
      [scopes, "#{scopes} #{permissions.join(' ')}"].each do |granted|
        call_tool(name, arguments, oauth: granted)
        assert_response :forbidden, name
        assert_includes response.headers['WWW-Authenticate'], 'scope="admin"'
      end
      call_tool(name, arguments, oauth: "#{scopes} admin")
      assert_not json_body['result']['isError'], name
    end
  end

  # --- lookups that must not guess ------------------------------------------

  # Ruby reads "1-webshop" as 1, which would write to an unrelated project.
  def test_a_mistyped_identifier_is_not_taken_for_the_number_it_starts_with
    assert_no_difference ['Issue.count', 'TimeEntry.count', 'WikiPage.count', 'Version.count'] do
      refuse(/No visible project matching "1-webshop"/, 'create_issue', 'project' => '1-webshop', 'subject' => 'x')
      refuse(/No visible project/, 'create_wiki_page', 'project' => '1-webshop', 'title' => 'X', 'text' => 'x')
      refuse(/No visible project/, 'create_version', 'project' => '1-webshop', 'name' => 'x')
    end
    refuse(/No visible issue with id "1-foo"/, 'update_issue', 'id' => 2, 'parent_issue_id' => '1-foo')
    refuse(/No group matching "10-foo"/, 'get_group', 'group' => '10-foo')
    assert_nil Issue.find(2).parent_id
  end

  def test_numeric_ids_are_accepted_as_numbers_and_strings
    [1, '1', 'ecookbook'].each do |project|
      assert_equal 'ecookbook', succeed('create_issue', 'project' => project, 'subject' => 'x')['project_identifier']
    end
    [1, '1', '#1'].each do |parent|
      Issue.find(2).update!(parent_issue_id: nil)
      assert_equal 1, succeed('update_issue', 'id' => 2, 'parent_issue_id' => parent)['parent_id']
    end
    [10, '10'].each { |group| assert_equal 10, succeed('get_group', 'group' => group)['id'] }
  end

  def test_a_version_name_shared_by_two_projects_is_refused_and_an_id_decides
    shared = Version.create!(project_id: 2, name: 'Same', sharing: 'system', status: 'open')
    own = Version.create!(project_id: 1, name: 'Same', status: 'open')

    message = /more than one version named "Same".*fixed_version_id.*#{shared.id}, #{own.id}/
    refuse(message, 'update_issue', 'id' => 1, 'fixed_version' => 'Same')
    refuse(message, 'create_issue', 'project' => 'ecookbook', 'subject' => 'x', 'fixed_version' => 'Same')
    assert_nil Issue.find(1).fixed_version_id

    [own, shared].each do |version|
      succeed('update_issue', 'id' => 1, 'fixed_version_id' => version.id)
      assert_equal version.id, Issue.find(1).fixed_version_id
      created = succeed('create_issue', 'project' => 'ecookbook', 'subject' => 'x', 'fixed_version_id' => version.id)
      assert_equal version.id, Issue.find(created['id']).fixed_version_id
    end
  end

  def test_fixed_version_id_accepts_only_versions_the_issue_can_target
    closed = Version.create!(project_id: 1, name: 'Closed', status: 'closed')
    foreign = Version.create!(project_id: 2, name: 'Not shared', sharing: 'none', status: 'open')

    [closed.id, foreign.id, 999_999].each do |id|
      refuse(/No open version with id #{id} is available in ecookbook/, 'update_issue', 'id' => 1, 'fixed_version_id' => id)
    end
    refuse(/either fixed_version or fixed_version_id/, 'update_issue',
           'id' => 1, 'fixed_version' => 'none', 'fixed_version_id' => closed.id)
  end

  # --- paging ---------------------------------------------------------------

  # Bulk edits give many issues the same timestamp; without a tie-breaker the
  # database may order them differently for each page.
  def test_search_pages_do_not_overlap_when_timestamps_are_equal
    time = Time.utc(2030, 1, 1, 12)
    ids = Array.new(4) { Issue.generate!(project_id: 1, subject: 'Same moment').id }
    Issue.where(id: ids).update_all(updated_on: time, created_on: time)

    { nil => ids.reverse, 'updated_on' => ids, 'created_on' => ids, 'created_on:desc' => ids.reverse }.each do |sort, expected|
      filters = { 'subject' => { 'operator' => '~', 'values' => ['Same moment'] } }
      pages = [0, 2].flat_map do |offset|
        arguments = { 'filters' => filters, 'limit' => 2, 'offset' => offset, 'sort' => sort }.compact
        succeed('search_issues', arguments)['issues'].map { |issue| issue['id'] }
      end
      assert_equal expected, pages, sort.inspect
    end
  end

  def test_list_users_breaks_ties_between_equal_names
    assert_queries_match(/ORDER BY .*lastname.*firstname.*id/) { succeed('list_users', {}) }
  end

  # --- changing the tracker -------------------------------------------------

  # Redmine 6.1.6 and later offer another tracker only to a token with
  # add_issues; earlier releases look at the roles alone.
  def test_changing_the_tracker_challenges_for_add_issues
    scopes = 'view_project view_issues edit_issues'
    calls = { 'update_issue' => { 'id' => 1 }, 'list_issue_custom_fields' => { 'issue_id' => 1 } }

    calls.each do |name, arguments|
      change = arguments.merge('tracker' => 'Feature request')
      call_tool(name, change, oauth: scopes)
      assert_response :forbidden, name
      assert_match(/scope="[^"]*\badd_issues\b/, response.headers['WWW-Authenticate'])

      call_tool(name, arguments.merge('tracker' => 'Bug'), oauth: scopes)
      assert_not json_body['result']['isError'], "#{name} with the current tracker"

      call_tool(name, change, oauth: "#{scopes} add_issues")
      assert_not json_body['result']['isError'], name
      Issue.find(1).update_column(:tracker_id, 1)
    end
  end

  def test_changing_the_tracker_explains_what_no_scope_can_fix
    restrict_manager_to_trackers(:add_issues, [1])
    refuse(/Not allowed to set tracker/, 'update_issue', 'id' => 1, 'tracker' => 'Feature request')

    { 'update_issue' => 'id', 'list_issue_custom_fields' => 'issue_id' }.each do |name, id|
      call_tool(name, { id => 1, 'tracker' => 'Feature request' }, oauth: 'view_project view_issues edit_issues')
      assert_match(/Not allowed to set tracker/, error_text, name)
    end

    Role.find(1).remove_permission!(:add_issues)
    call_tool('update_issue', { 'id' => 1, 'tracker' => 'Feature request' },
              oauth: 'view_project view_issues edit_issues')
    assert_match(/Not allowed to set tracker/, error_text)

    call_tool('update_issue', { 'id' => 1, 'tracker' => 'Feature request' }, oauth: 'view_project edit_issues')
    assert_match(/No visible issue/, error_text)
  end

  def test_repeating_the_current_privacy_needs_no_extra_scope
    call_tool('update_issue', { 'id' => 1, 'is_private' => false, 'subject' => 'Renamed' },
              oauth: 'view_project view_issues edit_issues')

    assert_not json_body['result']['isError']
    assert_equal 'Renamed', Issue.find(1).subject
  end

  # The challenge must not tell an unreadable issue from a missing one.
  def test_privacy_challenge_discloses_nothing_about_an_unreadable_issue
    Role.find(1).add_permission!(:set_issues_private)
    [1, 999_999, [1]].each do |id|
      call_tool('update_issue', { 'id' => id, 'is_private' => true }, oauth: 'view_project edit_issues')
      assert_nil response.headers['WWW-Authenticate']
      assert_match(/No visible issue|Invalid arguments/, error_text)
    end
  end

  # Sign-in must keep asking only for what existing OAuth applications allow:
  # one unknown scope makes Doorkeeper refuse the whole authorization.
  def test_privacy_scopes_are_not_requested_at_sign_in
    assert_empty RedmineMcp::OauthScopes.initial & %w[set_issues_private set_own_issues_private]
  end

  # --- clearing and defaulting fields ---------------------------------------

  # Redmine 6.1 ignores a nil assignee instead of clearing it.
  def test_update_issue_clears_named_fields_with_none
    Issue.find(1).update_columns(assigned_to_id: DEVELOPER, category_id: 1, fixed_version_id: 2)

    result = succeed('update_issue', 'id' => 1, 'assigned_to' => 'none', 'category' => 'none', 'fixed_version' => 'None')

    issue = Issue.find(1)
    assert_equal [nil, nil, nil], [issue.assigned_to_id, issue.category_id, issue.fixed_version_id]
    assert_equal [nil, nil, nil], result.values_at('assigned_to_id', 'category', 'fixed_version')
  end

  def test_update_issue_refuses_a_blank_assignee
    Issue.find(1).update_column(:assigned_to_id, DEVELOPER)

    ['', ' '].each do |blank|
      refuse(/assigned_to must not be empty.*"none"/, 'update_issue', 'id' => 1, 'assigned_to' => blank)
    end
    assert_equal DEVELOPER, Issue.find(1).assigned_to_id
  end

  def test_create_issue_applies_the_default_start_date_setting
    create = { 'project' => 'ecookbook', 'tracker' => 'Bug', 'subject' => 'x' }
    today = User.find(MANAGER).today

    with_settings(default_issue_start_date_to_creation_date: '1') do
      assert_equal today.iso8601, succeed('create_issue', create)['start_date']
      assert_equal '2020-01-02', succeed('create_issue', create.merge('start_date' => '2020-01-02'))['start_date']
      assert_nil succeed('create_issue', create.merge('start_date' => 'none'))['start_date']
    end
    with_settings(default_issue_start_date_to_creation_date: '0') do
      assert_nil succeed('create_issue', create)['start_date']
    end
  end

  # --- uploads --------------------------------------------------------------

  # Core sets the tracker first, so the file needs permission on the new one.
  def test_uploads_are_authorized_against_the_tracker_the_update_sets
    Role.find(1).remove_permission!(:add_issue_notes)
    upload = Attachment.create!(file: StringIO.new('data'), filename: 'data.txt', author_id: MANAGER)
    change = { 'id' => 1, 'tracker' => 'Feature request', 'uploads' => [{ 'token' => upload.token }] }

    restrict_manager_to_trackers(:edit_issues, [1])
    refuse(/permission to attach files/, 'update_issue', change)
    assert_nil upload.reload.container_id
    assert_equal 1, Issue.find(1).tracker_id

    Role.find(1).tap { |role| role.set_permission_trackers(:edit_issues, :all) }.save!
    succeed('update_issue', change)
    assert_equal Issue.find(1), upload.reload.container
    assert_includes Issue.find(1).journals.order(:id).last.details.map(&:property), 'attachment'
  end

  # --- own time entries -----------------------------------------------------

  # The user is Manager (role 1) in ecookbook and Developer (role 2) in
  # onlinestore; only the role in the entry's project can allow the edit.
  def test_time_entry_challenge_follows_the_roles_in_the_entrys_project
    Role.all.each { |role| role.remove_permission!(:edit_time_entries, :edit_own_time_entries) }
    Role.find(1).add_permission!(:edit_time_entries)
    Role.find(2).add_permission!(:edit_own_time_entries)
    scopes = 'view_project view_issues view_time_entries'

    { 'update_time_entry' => { 'comments' => 'Changed' }, 'delete_time_entry' => {} }.each do |name, arguments|
      entry = TimeEntry.generate!(user_id: MANAGER, author_id: MANAGER, project_id: 1, issue_id: 1)
      call = arguments.merge('id' => entry.id)

      [scopes, "#{scopes} edit_own_time_entries"].each do |granted|
        call_tool(name, call, oauth: granted)
        assert_response :forbidden, "#{name} with #{granted}"
        assert_match(/scope="[^"]*\bedit_time_entries\b/, response.headers['WWW-Authenticate'])
      end
      call_tool(name, call, oauth: "#{scopes} edit_time_entries")
      assert_not json_body['result']['isError'], name
    end
  end

  def test_time_entry_permission_is_not_asked_for_when_no_role_in_the_project_has_it
    Role.all.each { |role| role.remove_permission!(:edit_time_entries, :edit_own_time_entries) }
    Role.find(2).add_permission!(:edit_own_time_entries)

    call_tool('update_time_entry', { 'id' => 1, 'comments' => 'Changed' },
              oauth: 'view_project view_issues view_time_entries')

    assert_match(/permission/, error_text)
    assert_equal 'My hours', TimeEntry.find(1).comments
  end

  # --- custom fields on an existing issue -----------------------------------

  def test_update_issue_sets_and_clears_custom_fields
    result = succeed('update_issue', 'id' => 1,
                                     'custom_fields' => [{ 'name' => 'Database', 'value' => 'Oracle' },
                                                         { 'id' => 2, 'value' => 'needle' }])

    assert_equal %w[Oracle needle], custom_values(1, 1, 2)
    assert_equal 'Oracle', result['custom_fields'].find { |field| field['id'] == 1 }['value']
    assert_equal [%w[cf 1], %w[cf 2]],
                 Issue.find(1).journals.order(:id).last.details.map { |d| [d.property, d.prop_key] }.sort

    succeed('update_issue', 'id' => 1, 'custom_fields' => [{ 'id' => 2, 'value' => '' }])
    assert_equal ['Oracle', ''], custom_values(1, 1, 2)
  end

  def test_update_issue_refuses_custom_fields_it_cannot_set
    refuse(/No custom field "Nope"/, 'update_issue', 'id' => 1, 'custom_fields' => [{ 'name' => 'Nope', 'value' => 'x' }])
    refuse(/Database is not included in the list/, 'update_issue',
           'id' => 1, 'custom_fields' => [{ 'id' => 1, 'value' => 'Access' }])

    WorkflowPermission.create!(tracker_id: 1, old_status_id: 1, role_id: 1, field_name: '1', rule: 'readonly')
    refuse(/No custom field 1 can be set/, 'update_issue',
           'id' => 1, 'custom_fields' => [{ 'id' => 1, 'value' => 'Oracle' }])
  end

  # A role can hold edit_issues for some trackers only. The project-wide check
  # passes then, and core drops every attribute without a word.
  def test_update_issue_honors_tracker_level_edit_permission
    restrict_manager_to_trackers(:edit_issues, [2])

    refuse(/Not allowed to set custom_fields/, 'update_issue',
           'id' => 1, 'custom_fields' => [{ 'id' => 1, 'value' => 'Oracle' }])
    refuse(/Not allowed to set subject/, 'update_issue', 'id' => 1, 'subject' => 'Changed')
  end

  def test_list_issue_custom_fields_describes_an_existing_issue
    WorkflowPermission.create!(tracker_id: 1, old_status_id: 1, role_id: 1, field_name: '2', rule: 'readonly')

    result = succeed('list_issue_custom_fields', 'issue_id' => 1)

    assert_equal [1, 'ecookbook', 'Bug'], result.values_at('issue_id', 'project_identifier', 'tracker')
    ids = result['custom_fields'].pluck('id')
    assert_includes ids, 1
    assert_not_includes ids, 2, 'a field read-only in the current status cannot be set'
  end

  def test_list_issue_custom_fields_previews_another_tracker
    result = succeed('list_issue_custom_fields', 'issue_id' => 1, 'tracker' => 'Support request')

    assert_equal 'Support request', result['tracker']
    assert_not_includes result['custom_fields'].pluck('id'), 1
    assert_equal 1, Issue.find(1).tracker_id
  end

  def test_list_issue_custom_fields_offers_nothing_the_new_tracker_forbids
    restrict_manager_to_trackers(:edit_issues, [1])

    refuse(/permission/, 'list_issue_custom_fields', 'issue_id' => 1, 'tracker' => 'Feature request')
    succeed('list_issue_custom_fields', 'issue_id' => 1)
  end

  # A role can hold add_issues for some trackers only.
  def test_list_issue_custom_fields_matches_the_trackers_create_issue_accepts
    restrict_manager_to_trackers(:add_issues, [3])

    listed = succeed('list_issue_custom_fields', 'project' => 'ecookbook')['tracker']
    assert_equal 'Support request', listed
    assert_equal listed, succeed('create_issue', 'project' => 'ecookbook', 'subject' => 'x')['tracker']

    refuse(/may not create Bug issues in ecookbook/, 'list_issue_custom_fields',
           'project' => 'ecookbook', 'tracker' => 'Bug')
    refuse(/has no tracker named "Nope"/, 'list_issue_custom_fields', 'project' => 'ecookbook', 'tracker' => 'Nope')

    restrict_manager_to_trackers(:add_issues, [])
    refuse(/may not create issues/, 'list_issue_custom_fields', 'project' => 'ecookbook')
  end

  def test_list_issue_custom_fields_takes_exactly_one_context
    refuse(/exactly one of project or issue_id/, 'list_issue_custom_fields', {})
    refuse(/exactly one of project or issue_id/, 'list_issue_custom_fields', 'project' => 1, 'issue_id' => 1)
  end

  def test_list_issue_custom_fields_for_an_issue_needs_edit_permission
    restrict_manager_to_trackers(:edit_issues, [2])
    refuse(/permission/, 'list_issue_custom_fields', 'issue_id' => 1)

    Role.all.each { |role| role.remove_permission!(:edit_issues) }
    call_tool('list_issue_custom_fields', { 'issue_id' => 1 })
    assert_response :forbidden
  end

  def test_list_issue_custom_fields_is_offered_to_editors_who_cannot_add_issues
    Role.all.each { |role| role.remove_permission!(:add_issues) }

    post_rpc('tools/list', {}, api_key_headers)

    assert_includes json_body['result']['tools'].pluck('name'), 'list_issue_custom_fields'
    succeed('list_issue_custom_fields', 'issue_id' => 1)
  end

  # --- fields Redmine would drop silently -----------------------------------

  READ_ONLY_CHANGES = {
    'subject' => %w[subject Changed],
    'description' => %w[description Changed],
    'priority_id' => %w[priority Urgent],
    'assigned_to_id' => %w[assigned_to dlopper],
    'category_id' => %w[category Printing],
    'start_date' => %w[start_date 2020-01-01],
    'due_date' => %w[due_date 2030-01-01],
    'estimated_hours' => ['estimated_hours', 7],
    'done_ratio' => ['done_ratio', 70]
  }.freeze

  def test_update_issue_refuses_every_workflow_read_only_field
    Issue.find(1).update_columns(category_id: nil, assigned_to_id: nil)
    READ_ONLY_CHANGES.each_key do |attribute|
      WorkflowPermission.create!(tracker_id: 1, old_status_id: 1, role_id: 1, field_name: attribute, rule: 'readonly')
    end
    before = Issue.find(1).attributes

    READ_ONLY_CHANGES.each_value do |(argument, value)|
      refuse(/\ANot allowed to set #{argument} on this issue\z/, 'update_issue', 'id' => 1, argument => value)
    end

    assert_equal before, Issue.find(1).attributes
  end

  def test_a_refused_field_keeps_the_whole_update_from_being_saved
    WorkflowPermission.create!(tracker_id: 1, old_status_id: 1, role_id: 1, field_name: 'priority_id', rule: 'readonly')

    assert_no_difference 'Journal.count' do
      refuse(/Not allowed to set priority/, 'update_issue',
             'id' => 1, 'priority' => 'Urgent', 'subject' => 'Changed', 'notes' => 'Both')
    end
    assert_equal 'Cannot print recipes', Issue.find(1).subject
  end

  def test_create_issue_refuses_a_read_only_field
    WorkflowPermission.create!(tracker_id: 1, old_status_id: 1, role_id: 1, field_name: 'priority_id', rule: 'readonly')

    assert_no_difference 'Issue.count' do
      refuse(/Not allowed to set priority/, 'create_issue',
             'project' => 'ecookbook', 'tracker' => 'Bug', 'subject' => 'x', 'priority' => 'Urgent')
    end
  end

  def test_create_issue_refuses_a_tracker_the_role_may_not_use
    restrict_manager_to_trackers(:add_issues, [2])

    assert_no_difference 'Issue.count' do
      refuse(/Not allowed to set tracker/, 'create_issue',
             'project' => 'ecookbook', 'tracker' => 'Bug', 'subject' => 'x')
    end
  end

  # Redmine reformats some values as it stores them; that is not a refusal.
  def test_values_redmine_normalizes_or_that_do_not_change_are_accepted
    succeed('update_issue', 'id' => 1, 'description' => "one\ntwo\r\nthree", 'estimated_hours' => 1.333)
    assert_equal "one\r\ntwo\r\nthree", Issue.find(1).description

    WorkflowPermission.create!(tracker_id: 1, old_status_id: 1, role_id: 1, field_name: 'priority_id', rule: 'readonly')
    succeed('update_issue', 'id' => 1, 'priority' => Issue.find(1).priority.name, 'subject' => 'Changed')
    assert_equal 'Changed', Issue.find(1).subject
  end

  private

  def api_key_headers
    { 'X-Redmine-API-Key' => User.find(MANAGER).api_key }
  end

  def oauth_headers(scopes)
    application = Doorkeeper::Application.create!(
      name: 'Issue write tools test', redirect_uri: 'https://client.example/callback', scopes: scopes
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

  def custom_values(issue_id, *field_ids)
    issue = Issue.find(issue_id)
    field_ids.map { |id| issue.custom_field_value(id).to_s }
  end

  def restrict_manager_to_trackers(permission, tracker_ids)
    role = Role.find(1)
    role.set_permission_trackers(permission, tracker_ids)
    role.save!
  end
end
