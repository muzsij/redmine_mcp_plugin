# frozen_string_literal: true

require File.expand_path('../test_helper', __dir__)

class RedmineMcpDcrPolicyTest < ActiveSupport::TestCase
  DCR = RedmineMcp::DynamicClientRegistration

  def teardown
    Setting.clear_cache
  end

  def with_settings_hash(hash)
    Setting.plugin_redmine_mcp = hash
    Setting.clear_cache
    yield
  end

  def all_on(overrides = {})
    RedmineMcp::Settings::DEFAULTS
      .merge('enabled' => '1', 'auth_oauth2' => '1', 'dcr_enabled' => '1')
      .merge(overrides)
  end

  def params(overrides = {})
    ActionController::Parameters.new(
      { token_endpoint_auth_method: 'none',
        redirect_uris: ['http://127.0.0.1:8080/callback'] }.merge(overrides)
    )
  end

  def test_gate_open_only_when_enabled_oauth2_and_dcr_all_on
    with_settings_hash(all_on)                              { assert DCR.gate_open? }
    with_settings_hash(all_on('enabled' => '0'))           { assert_not DCR.gate_open? }
    with_settings_hash(all_on('auth_oauth2' => '0'))       { assert_not DCR.gate_open? }
    with_settings_hash(all_on('dcr_enabled' => '0'))       { assert_not DCR.gate_open? }
  end

  def test_gate_closed_on_defaults
    with_settings_hash(RedmineMcp::Settings::DEFAULTS) { assert_not DCR.gate_open? }
  end

  def test_advertised_auth_methods_are_accepted
    assert DCR.accepted_auth_method?(params('token_endpoint_auth_method' => 'none'))
    assert DCR.accepted_auth_method?(params('token_endpoint_auth_method' => 'client_secret_basic'))
    assert DCR.accepted_auth_method?(params('token_endpoint_auth_method' => 'client_secret_post'))
  end

  def test_missing_auth_method_defaults_to_an_accepted_method
    assert DCR.accepted_auth_method?(ActionController::Parameters.new(redirect_uris: ['https://a.example/cb']))
  end

  def test_unadvertised_auth_methods_are_refused
    assert_not DCR.accepted_auth_method?(params('token_endpoint_auth_method' => 'private_key_jwt'))
    assert_not DCR.accepted_auth_method?(params('token_endpoint_auth_method' => 'tls_client_auth'))
  end

  def test_loopback_and_https_redirects_are_acceptable
    assert DCR.acceptable_redirect_uri?('http://127.0.0.1:8080/cb')
    assert DCR.acceptable_redirect_uri?('http://localhost:1234/cb')
    assert DCR.acceptable_redirect_uri?('http://[::1]:9000/cb')
    assert DCR.acceptable_redirect_uri?('https://app.example.com/cb')
  end

  def test_non_loopback_http_and_garbage_redirects_are_refused
    assert_not DCR.acceptable_redirect_uri?('http://evil.example.com/cb')
    assert_not DCR.acceptable_redirect_uri?('http://192.168.1.10/cb')
    assert_not DCR.acceptable_redirect_uri?('not a uri')
    assert_not DCR.acceptable_redirect_uri?('')
  end

  def test_loopback_redirects_cannot_use_other_schemes_or_omit_the_scheme
    %w[ftp://localhost/cb custom://127.0.0.1/cb //localhost/cb].each do |uri|
      assert_not DCR.acceptable_redirect_uri?(uri), uri
    end
  end

  def test_redirects_require_a_host_and_cannot_embed_credentials_or_fragments
    %w[https:/callback https:callback https://user:secret@app.example/cb
       https://app.example/cb#fragment http://localhost/cb#fragment].each do |uri|
      assert_not DCR.acceptable_redirect_uri?(uri), uri
    end
  end

  def test_every_redirect_uri_must_pass_and_at_least_one_is_required
    assert DCR.redirect_uris_acceptable?(params(redirect_uris: ['https://a.example/cb', 'http://localhost/cb']))
    assert_not DCR.redirect_uris_acceptable?(params(redirect_uris: ['https://a.example/cb', 'http://evil.example/cb']))
    assert_not DCR.redirect_uris_acceptable?(params(redirect_uris: []))
    assert_not DCR.redirect_uris_acceptable?(ActionController::Parameters.new({}))
  end

  def test_permitted_requires_gate_accepted_auth_method_and_good_redirects
    with_settings_hash(all_on) do
      assert DCR.permitted?(params)
      assert DCR.permitted?(params('token_endpoint_auth_method' => 'client_secret_post'))
      assert_not DCR.permitted?(params('token_endpoint_auth_method' => 'private_key_jwt'))
      assert_not DCR.permitted?(params(redirect_uris: ['http://evil.example/cb']))
    end
  end

  def test_refusal_reason_names_the_failed_check
    with_settings_hash(all_on) do
      assert_nil DCR.refusal_reason(params)
      assert_equal 'unsupported token endpoint auth method',
                   DCR.refusal_reason(params('token_endpoint_auth_method' => 'private_key_jwt'))
      assert_equal 'redirect URI not HTTPS or loopback',
                   DCR.refusal_reason(params(redirect_uris: ['http://evil.example/cb']))
    end
    with_settings_hash(all_on('dcr_enabled' => '0')) do
      assert_equal 'registration disabled', DCR.refusal_reason(params)
    end
  end

  def test_permitted_is_false_when_gate_closed_even_for_a_clean_request
    with_settings_hash(all_on('dcr_enabled' => '0')) { assert_not DCR.permitted?(params) }
  end

  def test_access_grant_has_openid_request_association_exactly_once
    skip 'doorkeeper-openid_connect unavailable' unless DCR.available?

    # Route drawing calls this, but Rails 8 defers drawing to the first request,
    # and until the gem is configured it only queues the association.
    DCR.configure!

    grant = Doorkeeper.config.access_grant_model
    DCR.attach_openid_request!
    DCR.attach_openid_request!
    assert grant.reflect_on_association(:openid_request)
    assert_equal 1, grant.ancestors.count(Doorkeeper::OpenidConnect::AccessGrant)
  end
end
