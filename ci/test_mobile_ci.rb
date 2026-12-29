# frozen_string_literal: true
# Trigger and approval rules, tested against every CI's variables:  ruby ci/test_mobile_ci.rb
require 'minitest/autorun'
require 'tmpdir'
require 'json'
require 'yaml'
require 'open3'

class MobileCITest < Minitest::Test
  # Tests run a copy, so a lock file can be added and removed freely.
  TOOLKIT = Dir.mktmpdir
  Minitest.after_run { FileUtils.rm_rf(TOOLKIT) }
  FileUtils.cp_r("#{__dir__}/.", TOOLKIT)
  File.write("#{TOOLKIT}/Gemfile.lock", '')
  ENGINE = "#{TOOLKIT}/mobile_ci.rb"
  SAMPLE = File.read(File.join(__dir__, 'test_config.yml'))

  def setup
    @dir = Dir.mktmpdir
    File.write("#{@dir}/mobile-ci.yml", SAMPLE)
    File.write("#{@dir}/pubspec.yaml", "dependencies:\n  flutter:\n    sdk: flutter\n")
    git('init', '-q')
    git('add', '.')
    git('-c', 'user.name=t', '-c', 'user.email=t@t', '-c', 'commit.gpgsign=false', 'commit', '-qm', 'x')
    git('-c', 'tag.gpgsign=false', 'tag', 'v1.2.3')
  end

  def teardown = FileUtils.rm_rf(@dir)
  def git(*args) = system('git', '-C', @dir, *args, exception: true)

  def cli(env, *args)
    clean = ENV.keys.grep(/\A(GITHUB_|CI|GITLAB_|BITBUCKET_|CM_|MOBILE_CI|ANDROID_KEY|FIREBASE_)/).to_h { |k| [k, nil] }
    Open3.capture3(clean.merge('MOBILE_CI_WORKSPACE' => @dir).merge(env), 'ruby', ENGINE, *args)
  end

  def plan(env)
    out, err, status = cli(env, 'resolve')
    assert status.success?, err
    JSON.parse(out)
  end

  def refs(kind, name)
    gh = { 'GITHUB_ACTIONS' => 'true' }
    gl = { 'GITLAB_CI' => 'true', 'CI_COMMIT_REF_NAME' => name }
    bb = { 'BITBUCKET_BUILD_NUMBER' => '1' }
    cm = { 'CM_BUILD_ID' => 'x', 'CM_PULL_REQUEST' => 'false' }
    case kind
    when :push
      [gh.merge('GITHUB_EVENT_NAME' => 'push', 'GITHUB_REF_TYPE' => 'branch', 'GITHUB_REF_NAME' => name),
       gl.merge('CI_PIPELINE_SOURCE' => 'push', 'CI_COMMIT_BRANCH' => name),
       bb.merge('BITBUCKET_BRANCH' => name), cm.merge('CM_BRANCH' => name)]
    when :tag
      [gh.merge('GITHUB_EVENT_NAME' => 'push', 'GITHUB_REF_TYPE' => 'tag', 'GITHUB_REF_NAME' => name),
       gl.merge('CI_PIPELINE_SOURCE' => 'push', 'CI_COMMIT_TAG' => name),
       bb.merge('BITBUCKET_TAG' => name), cm.merge('CM_TAG' => name)]
    when :pr
      [gh.merge('GITHUB_EVENT_NAME' => 'pull_request', 'GITHUB_BASE_REF' => name),
       gl.merge('CI_PIPELINE_SOURCE' => 'merge_request_event', 'CI_MERGE_REQUEST_TARGET_BRANCH_NAME' => name),
       bb.merge('BITBUCKET_PR_ID' => '4', 'BITBUCKET_BRANCH' => 'develop', 'BITBUCKET_PR_DESTINATION_BRANCH' => name),
       cm.merge('CM_PULL_REQUEST' => 'true', 'CM_BRANCH' => 'develop', 'CM_PULL_REQUEST_DEST' => name)]
    end
  end

  def test_branches_map_to_environments_on_every_ci
    { 'develop' => 'dev', 'staging' => 'staging', 'release/2.0' => 'staging' }.each do |branch, expected|
      refs(:push, branch).each do |env|
        p = plan(env)
        assert_equal [expected, 'deploy', true, true], p.values_at('environment', 'action', 'android', 'ios'), env.inspect
      end
    end
  end

  def test_unmatched_branch_does_nothing
    refs(:push, 'feature/x').each { |env| assert_equal [false, false, false], plan(env).values_at('checks', 'android', 'ios') }
  end

  def test_pull_request_only_tests
    refs(:pr, 'main').each { |env| assert_equal ['check', true, false, false], plan(env).values_at('action', 'checks', 'android', 'ios') }
  end

  def test_first_match_wins_for_release_candidates
    refs(:tag, 'v2.0.0-rc1').each { |env| assert_equal %w[staging 2.0.0], plan(env).values_at('environment', 'version') }
  end

  def test_prod_tag_is_held_without_a_reviewer
    gh, gl, bb, cm = refs(:tag, 'v2.0.0')
    [gh, bb, cm].each { |env| assert_equal [true, false, false], plan(env).values_at('held', 'android', 'ios'), env.inspect }
    assert_equal [false, true, true], plan(gl).values_at('held', 'needs_approval', 'android')
  end

  def test_approved_flag_is_ignored_unless_the_run_is_manual
    refs(:tag, 'v2.0.0').values_at(0, 2, 3).each { |env| assert plan(env.merge('MOBILE_CI_APPROVED' => 'true'))['held'] }
  end

  def test_manual_prod
    base = { 'GITHUB_ACTIONS' => 'true', 'GITHUB_EVENT_NAME' => 'workflow_dispatch', 'GITHUB_REF_NAME' => 'v1.2.3',
             'GITHUB_REF_TYPE' => 'tag', 'MOBILE_CI_ENVIRONMENT' => 'prod', 'MOBILE_CI_PLATFORM' => 'ios' }
    assert plan(base)['held']
    assert_equal [false, true, '1.2.3'], plan(base.merge('MOBILE_CI_APPROVED' => 'true')).values_at('android', 'ios', 'version')
  end

  def test_gitlab_child_gates_prod
    gl = refs(:tag, 'v2.0.0')[1]
    _, err, status = cli(gl, 'gitlab-child', "#{@dir}/child.yml")
    assert status.success?, err
    child = YAML.load_file("#{@dir}/child.yml")
    assert_equal ['manual', false, 'prod'], [child['android-release']['when'], child['android-release']['allow_failure'], child['ios-release']['environment']['name']]
    _, _, status = cli(refs(:push, 'feature/x')[1], 'gitlab-child', "#{@dir}/child.yml")
    assert status.success?
    assert YAML.load_file("#{@dir}/child.yml").key?('nothing-to-do')
  end

  def test_untagged_builds_use_next_patch
    File.write("#{@dir}/a", '1')
    git('add', '.')
    git('-c', 'user.name=t', '-c', 'user.email=t@t', '-c', 'commit.gpgsign=false', 'commit', '-qm', 'y')
    assert_equal '1.2.4', plan(refs(:push, 'develop')[0])['version']
  end

  def test_bad_config_is_rejected
    File.write("#{@dir}/mobile-ci.yml", SAMPLE.sub('environment: dev', 'environment: nope'))
    _, err, status = cli({}, 'validate')
    refute status.success?
    assert_includes err, "unknown environment 'nope'"
  end

  def commit(name)
    File.write("#{@dir}/#{name}", '1')
    git('add', '.')
    git('-c', 'user.name=t', '-c', 'user.email=t@t', '-c', 'commit.gpgsign=false', 'commit', '-qm', name)
  end

  def fails(env, *args, message:)
    _, err, status = cli(env, *args)
    refute status.success?, "expected a failure: #{message}"
    assert_includes err, message
  end

  def manual(env = {})
    { 'GITHUB_ACTIONS' => 'true', 'GITHUB_EVENT_NAME' => 'workflow_dispatch', 'GITHUB_REF_NAME' => 'feature/x',
      'GITHUB_REF_TYPE' => 'branch', 'MOBILE_CI_ENVIRONMENT' => 'prod', 'MOBILE_CI_APPROVED' => 'true' }.merge(env)
  end

  def test_after_a_release_candidate_the_version_stays_put
    commit('b')
    git('-c', 'tag.gpgsign=false', 'tag', 'v2.0.0-rc1')
    commit('c')
    assert_equal '2.0.0', plan(refs(:push, 'develop')[0])['version']
  end

  def test_tag_without_a_version_is_refused
    refs(:tag, 'vnext').each { |env| fails(env, 'resolve', message: 'has no version in it') }
  end

  def test_prod_is_refused_from_a_feature_branch_even_when_approved
    commit('b')
    fails(manual, 'resolve', message: 'prod can only be built from tag:v*')
  end

  def test_branch_named_like_a_tag_is_refused
    commit('b')
    fails(manual('GITHUB_REF_NAME' => 'v9'), 'resolve', message: 'prod can only be built from tag:v*')
  end

  def test_forged_plan_does_not_skip_approval
    forged = { 'MOBILE_CI_RESOLVED' => '{"environment":"prod","android":true,"held":false}' }
    refs(:tag, 'v2.0.0').values_at(0, 2, 3).each { |env| assert plan(env.merge(forged))['held'] }
    gl = refs(:tag, 'v2.0.0')[1].merge(forged)
    cli(gl, 'gitlab-child', "#{@dir}/child.yml")
    assert_equal 'manual', YAML.load_file("#{@dir}/child.yml")['android-release']['when']
  end

  def test_manual_run_for_a_missing_platform_is_an_error
    File.write("#{@dir}/mobile-ci.yml", <<~YML)
      environments:
        dev:
          android: { distribute: none }
    YML
    fails(manual('MOBILE_CI_ENVIRONMENT' => 'dev', 'MOBILE_CI_PLATFORM' => 'ios'), 'resolve', message: 'dev has no ios settings')
  end

  def test_config_mistakes_are_named
    {
      ['      distribute: firebase', '      distrbute: firebase'] => "unknown setting 'distrbute'",
      ['event: tag', 'on: tag'] => 'use `event:`',
      ['release_status: draft', 'release_status: inProgress'] => 'rollout must be between 0 and 1',
      ['APP_ENV: dev', 'PATH: dev'] => 'would break the build tools',
      ['build_number_offset: 0', 'build_number_offset: lots'] => 'must be a whole number',
      ['application_id: com.example.app.dev', 'application_id: my-app'] => 'not a valid Android ID',
      ['require_approval: true', 'require_approval: "yes please"'] => 'require_approval must be true or false',
      ['"tag:v*"', '"v*"'] => 'must start with tag: or branch:'
    }.each do |(from, to), message|
      assert_includes SAMPLE, from
      File.write("#{@dir}/mobile-ci.yml", SAMPLE.sub(from, to))
      fails({}, 'validate', message: message)
    end
  end

  def test_build_number_over_the_play_limit_is_refused
    File.write("#{@dir}/mobile-ci.yml", SAMPLE.sub('build_number_offset: 0', 'build_number_offset: 2099999999'))
    fails(refs(:push, 'develop')[0], 'resolve', message: "over Google Play's limit")
  end

  def with_plan(env)
    out, err, status = cli(env.merge('MOBILE_CI_PRINT' => 'full'), 'resolve')
    assert status.success?, err
    env.merge('MOBILE_CI_RESOLVED' => out.lines.first)
  end

  def test_missing_and_broken_secrets_are_named_before_building
    env = with_plan(refs(:push, 'develop')[2].merge('MOBILE_CI_PLATFORM' => 'android'))
    fails(env, 'preflight', message: 'Missing secrets for dev: ANDROID_KEYSTORE_BASE64')
    env = env.merge('ANDROID_KEYSTORE_BASE64' => 'not base64!', 'ANDROID_KEYSTORE_PASSWORD' => 'hunter2', 'ANDROID_KEY_ALIAS' => 'a',
                    'ANDROID_KEY_PASSWORD' => 'b', 'FIREBASE_SERVICE_ACCOUNT_JSON' => '{oops')
    fails(env, 'preflight', message: 'FIREBASE_SERVICE_ACCOUNT_JSON is not valid JSON')
    _, err, = cli(env, 'preflight')
    refute_includes err, 'hunter2'
  end

  # ---------- security ----------
  def test_unknown_environment_names_need_approval
    %w[prod prod-eu production_ng release PROD main].each do |name|
      assert plan(with_inputs(:push, 'x', BOTH.merge('environment' => name)))['held'], name
    end
    %w[dev staging QA].each { |name| refute plan(with_inputs(:push, 'x', BOTH.merge('environment' => name)))['held'], name }
  end

  def test_building_prod_without_uploading_needs_approval_too
    assert_equal [true, false], plan(with_inputs(:push, 'x', BOTH.merge('environment' => 'prod', 'action' => 'build'))).values_at('held', 'android')
  end

  def test_protected_builds_need_locked_tools
    env = with_inputs(:push, 'x', BOTH.merge('environment' => 'prod', 'flutter_version' => 'stable'))
    fails(env, 'resolve', message: 'exact Flutter version')
    File.rename("#{TOOLKIT}/Gemfile.lock", "#{TOOLKIT}/x.lock")
    fails(with_inputs(:push, 'x', BOTH.merge('environment' => 'prod')), 'resolve', message: 'Gemfile.lock is missing')
  ensure
    File.rename("#{TOOLKIT}/x.lock", "#{TOOLKIT}/Gemfile.lock") if File.exist?("#{TOOLKIT}/x.lock")
  end

  def test_settings_cannot_steer_the_build_tools
    %w[NODE_OPTIONS BUNDLE_GEMFILE LD_PRELOAD GRADLE_OPTS npm_config_registry BASH_ENV GIT_SSH_COMMAND].each do |name|
      fails(with_inputs(:push, 'x', BOTH.merge('vars' => "#{name}=x")), 'resolve', message: 'would break the build tools')
    end
    plan(with_inputs(:push, 'x', BOTH.merge('vars' => "API_URL=x\nNODE_ENV=production")))
  end

  def ruby(code, env = {})
    Open3.capture2e({ 'MOBILE_CI_WORKSPACE' => @dir }.merge(env), 'ruby', '-e', "require '#{ENGINE}'; begin; #{code}; rescue MobileCI::Error => e; puts e.message; end").first
  end

  def test_secret_files_stay_private_and_inside_the_app
    outside = Dir.mktmpdir
    File.symlink("#{outside}/f", "#{@dir}/link")
    File.symlink(outside, "#{@dir}/folder")
    assert_includes ruby("MobileCI.write_file('link', 's')"), 'symbolic link'
    assert_includes ruby("MobileCI.write_file('folder/f', 's')"), 'symbolic link'
    assert_includes ruby("MobileCI.write_file('../f', 's')"), 'outside the app folder'
    assert_empty Dir.children(outside)
    ruby("MobileCI.write_file('ok/f', 's')")
    assert_equal '600', format('%o', File.stat("#{@dir}/ok/f").mode & 0o777)
  end

  def test_child_processes_get_no_secrets
    env = %w[ANDROID_KEYSTORE_PASSWORD PROD_ANDROID_KEY_ALIAS PLAY_SERVICE_ACCOUNT_JSON MATCH_PASSWORD APP_ENV_BASE64 TOOLKIT_TOKEN].to_h { |k| [k, 'leak-me'] }
    out = ruby("MobileCI.sh('env')", env)
    refute_includes out, 'leak-me'
    assert_includes out, 'PATH='
  end

  def test_release_rejects_a_build_number_from_elsewhere
    dir = "#{@dir}/build-output/unsigned/android"
    FileUtils.mkdir_p(dir)
    File.write("#{dir}/build.json", '{"build_number":999999999}')
    code = "MobileCI.built_number({'build_number' => 100, 'planned_at' => Time.now.to_i / 60}, 'android')"
    assert_includes ruby(code), 'does not belong to this run'
    File.write("#{dir}/build.json", '{"build_number":100}')
    assert_equal '100', ruby("print #{code}")
  end

  def test_gitlab_keeps_scoped_secrets_out_of_the_build
    cli(refs(:tag, 'v2.0.0')[1], 'gitlab-child', "#{@dir}/child.yml")
    child = YAML.load_file("#{@dir}/child.yml")
    refute child['android-build'].key?('environment')
    assert_equal 'prod', child['android-release']['environment']['name']
    refute child.values.any? { |job| job.is_a?(Hash) && job.key?('cache') }, 'protected builds must not use a cache'
  end

  WORKFLOW = File.expand_path('../.github/workflows/mobile-deploy.yml', __dir__)

  def test_github_jobs_that_run_app_code_hold_no_keys
    jobs = YAML.load_file(WORKFLOW, aliases: true)['jobs']
    keys = /ANDROID_KEY|MATCH_|SERVICE_ACCOUNT|APP_STORE_CONNECT/
    %w[checks android-build ios-build].each { |j| refute_match keys, JSON.generate(jobs[j]), j }
    %w[android-release ios-release].each do |j|
      steps = JSON.generate(jobs[j]['steps'])
      assert_match keys, steps
      refute_includes steps, 'actions/cache'
      assert_equal 1, jobs[j]['steps'].count { |s| s['uses'].to_s.start_with?('actions/checkout') }, 'only the toolkit may be checked out'
    end
  end

  def test_codemagic_only_accepts_fixed_choices
    inputs = YAML.load_file(File.expand_path('../codemagic.yaml', __dir__))['workflows']['mobile']['inputs']
    assert(inputs.values.all? { |i| %w[choice boolean].include?(i['type']) })
  end

  def test_javascript_workspaces_and_lockfiles
    File.delete("#{@dir}/pubspec.yaml")
    FileUtils.mkdir_p("#{@dir}/apps/m")
    File.write("#{@dir}/apps/m/package.json", '{"dependencies":{"react-native":"1"}}')
    File.write("#{@dir}/mobile-ci.yml", SAMPLE.sub('root: .', 'root: apps/m'))
    script = "require '#{ENGINE}'; begin; puts MobileCI.stack, MobileCI.package_manager; rescue MobileCI::Error => e; puts e.message; end"
    ask = -> { Open3.capture2e({ 'MOBILE_CI_WORKSPACE' => @dir }, 'ruby', '-e', script).first }
    assert_includes ask.call, 'No lockfile found'
    File.write("#{@dir}/yarn.lock", '')
    assert_equal "react-native\nyarn\n", ask.call
    File.write("#{@dir}/package-lock.json", '{}')
    assert_includes ask.call, 'Several lockfiles'
  end

  def test_committed_expo_native_folders_are_treated_as_bare
    File.delete("#{@dir}/pubspec.yaml")
    File.write("#{@dir}/package.json", '{"dependencies":{"expo":"1","react-native":"1"}}')
    script = "require '#{ENGINE}'; puts MobileCI.stack"
    ask = -> { Open3.capture2e({ 'MOBILE_CI_WORKSPACE' => @dir }, 'ruby', '-e', script).first.strip }
    assert_equal 'expo', ask.call
    FileUtils.mkdir_p("#{@dir}/android")
    commit('android/build.gradle')
    assert_equal 'react-native', ask.call
  end

  # ---------- everything passed through `uses:` ----------
  def with_inputs(event, ref, values)
    File.delete("#{@dir}/mobile-ci.yml") if File.exist?("#{@dir}/mobile-ci.yml")
    base = { 'environment' => 'dev', 'platform' => 'all', 'action' => 'deploy', 'stack' => 'auto', 'working_directory' => '.', 'version' => 'auto',
             'build_number' => 'timestamp', 'build_number_offset' => 0, 'android_release_status' => 'draft', 'vars' => '', 'approved' => false }
    refs(event, ref)[0].merge('MOBILE_CI_INPUTS' => JSON.generate(base.merge(values)), 'MOBILE_CI_PLATFORM' => 'all')
  end

  BOTH = { 'android_application_id' => 'com.a.b', 'ios_bundle_id' => 'com.a.b', 'ios_team_id' => 'ABCDE12345' }.freeze

  def test_inputs_alone_are_enough
    assert_equal ['dev', true, true, 'deploy'], plan(with_inputs(:push, 'anything', BOTH)).values_at('environment', 'android', 'ios', 'action')
  end

  def test_inputs_with_one_platform
    p = plan(with_inputs(:push, 'x', 'android_application_id' => 'com.a.b'))
    assert_equal [true, false], p.values_at('android', 'ios')
  end

  def test_inputs_on_a_pull_request_never_deploy
    assert_equal ['check', false, false], plan(with_inputs(:pr, 'main', BOTH)).values_at('action', 'android', 'ios')
  end

  def test_inputs_hold_prod_unless_approved_by_hand
    env = with_inputs(:tag, 'v2.0.0', BOTH.merge('environment' => 'prod'))
    assert plan(env.merge('MOBILE_CI_APPROVED' => 'true'))['held']
    refute plan(env.merge('MOBILE_CI_APPROVED' => 'true', 'GITHUB_EVENT_NAME' => 'workflow_dispatch'))['held']
  end

  def test_inputs_choose_destinations
    ask = lambda do |values|
      env = with_inputs(:push, 'x', BOTH.merge(values)).merge('MOBILE_CI_WORKSPACE' => @dir)
      script = "require '#{ENGINE}'; e = MobileCI.environment(MobileCI.environments.keys.first); print [e['android']['distribute'], e['android']['track'], e['ios']['distribute']].inspect"
      Open3.capture2e(env, 'ruby', '-e', script).first
    end
    assert_equal '["play", "internal", "testflight"]', ask.call({})
    assert_equal '["play", "production", "app_store"]', ask.call('environment' => 'prod')
    assert_equal '["firebase", nil, "firebase"]', ask.call('android_firebase_app_id' => '1:1', 'ios_firebase_app_id' => '1:2')
  end

  def test_input_mistakes_are_named
    fails(with_inputs(:push, 'x', {}), 'resolve', message: 'Pass android_application_id and/or ios_bundle_id')
    fails(with_inputs(:push, 'x', BOTH.reject { |k, _| k == 'ios_team_id' }), 'resolve', message: 'dev.ios.team_id is not set')
    fails(with_inputs(:push, 'x', BOTH.merge('environment' => '')), 'resolve', message: 'Pass `environment`')
    fails(with_inputs(:push, 'x', BOTH.merge('vars' => "A=1\nBROKEN")), 'resolve', message: 'must look like NAME=value')
    fails(with_inputs(:push, 'x', BOTH.merge('android_rollout' => 'half')), 'resolve', message: 'android_rollout must be a number')
  end
end
