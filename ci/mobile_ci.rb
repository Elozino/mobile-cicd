#!/usr/bin/env ruby
# frozen_string_literal: true

# Engine behind every CI adapter. Standard library only, so it runs anywhere Ruby does.
#   validate | resolve | gitlab-child FILE | tools TARGET | checks | preflight
#   build android|ios     runs the app's code and its dependencies, and never sees a signing or store key
#   release android|ios   signs and uploads what build made, and never runs app code
require 'yaml'
require 'json'
require 'English'
require 'fileutils'
require 'net/http'
require 'open3'
require 'securerandom'
require 'shellwords'
require 'tmpdir'

Encoding.default_external = Encoding::UTF_8 # some CI images have no UTF-8 locale

module MobileCI
  class Error < StandardError; end

  CI_DIR = __dir__
  REPO = ENV['MOBILE_CI_WORKSPACE'] || ENV['GITHUB_WORKSPACE'] || Dir.pwd
  OUTPUT = File.join(REPO, 'build-output')
  STACKS = %w[flutter react-native expo native kmp].freeze
  EVENTS = %w[push tag pull_request schedule].freeze
  ACTIONS = %w[deploy build check].freeze
  DISTRIBUTE = { 'android' => %w[firebase play none], 'ios' => %w[firebase testflight app_store none] }.freeze

  # Every other environment name needs approval, so a name we don't know can't slip through.
  SAFE_ENVIRONMENTS = %w[dev development test testing qa uat staging stage preview sandbox internal demo local].freeze

  SIGNING_SECRETS = %w[ANDROID_KEYSTORE_BASE64 ANDROID_KEYSTORE_PASSWORD ANDROID_KEY_ALIAS ANDROID_KEY_PASSWORD
                       MATCH_GIT_URL MATCH_PASSWORD MATCH_GIT_BASIC_AUTHORIZATION PLAY_SERVICE_ACCOUNT_JSON
                       FIREBASE_SERVICE_ACCOUNT_JSON APP_STORE_CONNECT_KEY_ID APP_STORE_CONNECT_ISSUER_ID
                       APP_STORE_CONNECT_KEY_BASE64 TOOLKIT_TOKEN].freeze
  APP_SECRETS = %w[APP_ENV_BASE64 GOOGLE_SERVICES_JSON_BASE64 GOOGLE_SERVICE_INFO_PLIST_BASE64].freeze

  # App settings may not steer the build tools, shells or CI.
  RESERVED_VARS = /\A(PATH|HOME|SHELL|IFS|ENV|USER|TMPDIR|CI|LANG|LC_.*|BASH.*|NODE_(?!ENV\z).*|NPM_.*|YARN_.*|PNPM_.*|COREPACK_.*|
    BUN_.*|RUBY.*|GEM_.*|BUNDLE.*|GRADLE.*|ORG_GRADLE.*|JAVA_.*|JDK_.*|_JAVA_OPTIONS|KOTLIN_.*|MAVEN_.*|ANDROID_.*|FLUTTER_.*|
    DART_.*|PUB_.*|LD_.*|DYLD_.*|GIT_.*|SSH_.*|FASTLANE.*|MATCH_.*|XCODE.*|DEVELOPER_DIR|SDKROOT|COCOAPODS.*|CP_.*|PYTHON.*|PERL.*|
    CURL_.*|HTTPS?_PROXY|ALL_PROXY|NO_PROXY|GITHUB_.*|RUNNER_.*|ACTIONS_.*|CI_.*|GITLAB_.*|MOBILE_CI_.*|CM_.*|BITBUCKET_.*)\z/ix

  MAX_VERSION_CODE = 2_100_000_000 # Google Play's limit
  TRACK_STATUS = %w[draft completed inProgress halted].freeze

  # Unknown keys are errors: a typo such as `distrbute` would otherwise skip a deploy silently.
  KEYS = {
    'top' => %w[app tools triggers defaults environments runners checks],
    'app' => %w[stack root version tag_match build_number build_number_offset],
    'tools' => %w[flutter node java xcode],
    'trigger' => %w[event pattern environment action platforms],
    'env' => %w[vars env_file secret_files require_approval allowed_refs android ios],
    'android' => %w[application_id flavor build_type distribute artifact module args firebase_app_id groups track
                    release_status rollout secret_files changes_not_sent_for_review in_app_update_priority],
    'ios' => %w[secret_files bundle_id team_id scheme configuration target targets project workspace dir args distribute
                firebase_app_id groups submit_for_review automatic_release phased_release uses_non_exempt_encryption]
  }.freeze

  module_function

  # ---------- config ----------
  def config
    @config ||= inputs? ? config_from_inputs : begin
      path = File.join(REPO, ENV['MOBILE_CI_CONFIG'] || 'mobile-ci.yml')
      unless File.exist?(path)
        raise Error, 'Nothing to build. Pass android_application_id and/or ios_bundle_id, or add a mobile-ci.yml'
      end

      YAML.safe_load(File.read(path), aliases: true) || {}
    end
  end

  # ---------- `uses:` with everything passed as inputs ----------
  def inputs
    @inputs ||= JSON.parse(present('MOBILE_CI_INPUTS') || '{}').reject { |_, v| v.nil? || v.to_s.strip.empty? }
  end

  def inputs? = inputs.key?('android_application_id') || inputs.key?('ios_bundle_id')
  def list(value) = value.to_s.split(/[\n,]/).map(&:strip).reject(&:empty?)

  def pairs(key)
    inputs[key].to_s.lines.map(&:strip).reject { |l| l.empty? || l.start_with?('#') }.to_h do |line|
      k, v = line.split('=', 2)
      raise Error, "#{key}: each line must look like NAME=value (problem near '#{k}')" unless v

      [k.strip, v.strip]
    end
  end

  def number(key)
    return nil unless inputs[key]

    Float(inputs[key].to_s).then { |n| n == n.to_i ? n.to_i : n }
  rescue ArgumentError
    raise Error, "#{key} must be a number"
  end

  def config_from_inputs
    name = inputs['environment'] || raise(Error, 'Pass `environment`, such as dev, staging or prod')
    live = %w[prod production live].include?(name.downcase)
    approval = inputs['require_approval'] || 'auto'
    raise Error, 'require_approval must be auto, true or false' unless %w[auto true false].include?(approval.to_s)

    env = { 'vars' => pairs('vars'), 'env_file' => inputs['env_file'], 'allowed_refs' => list(inputs['allowed_refs']),
            'require_approval' => approval == 'auto' ? nil : approval.to_s == 'true',
            'android' => (android_inputs(live) if inputs['android_application_id']),
            'ios' => (ios_inputs(live) if inputs['ios_bundle_id']) }.compact
    config = {
      'app' => { 'stack' => inputs['stack'], 'root' => inputs['working_directory'], 'version' => inputs['version'],
                 'tag_match' => inputs['tag_match'], 'build_number' => inputs['build_number'],
                 'build_number_offset' => number('build_number_offset') }.compact,
      'tools' => %w[flutter node java xcode].to_h { |t| [t, inputs["#{t}_version"]] }.compact,
      'runners' => { 'github' => { 'linux' => inputs['linux_runner'], 'macos' => inputs['macos_runner'] }.compact },
      'environments' => { name => env }
    }
    config['checks'] = inputs['checks'].lines.map(&:strip).reject(&:empty?) if inputs['checks']
    config
  end

  def android_inputs(live)
    firebase = inputs['android_firebase_app_id']
    dist = inputs['android_distribute'] || (firebase ? 'firebase' : 'play')
    cfg = { 'application_id' => inputs['android_application_id'], 'flavor' => inputs['android_flavor'], 'distribute' => dist,
            'firebase_app_id' => firebase, 'module' => inputs['android_module'], 'artifact' => inputs['android_artifact'],
            'build_type' => inputs['android_build_type'] }
    cfg['groups'] = list(inputs['tester_groups']) if dist == 'firebase' && inputs['tester_groups']
    if dist == 'play'
      cfg.merge!('track' => inputs['android_track'] || (live ? 'production' : 'internal'),
                 'release_status' => inputs['android_release_status'], 'rollout' => number('android_rollout'))
    end
    path = inputs['android_google_services_path'] ||
           (google_path('GOOGLE_SERVICES_JSON_BASE64', 'android_google_services_path', 'flutter' => 'android/app/google-services.json',
                                                                                       'react-native' => 'android/app/google-services.json'))
    cfg['secret_files'] = { path => 'GOOGLE_SERVICES_JSON_BASE64' } if path
    cfg.compact
  end

  def ios_inputs(live)
    firebase = inputs['ios_firebase_app_id']
    dist = inputs['ios_distribute'] || (firebase ? 'firebase' : (live ? 'app_store' : 'testflight'))
    cfg = { 'bundle_id' => inputs['ios_bundle_id'], 'team_id' => inputs['ios_team_id'], 'scheme' => inputs['ios_scheme'],
            'configuration' => inputs['ios_configuration'], 'target' => inputs['ios_target'], 'distribute' => dist,
            'firebase_app_id' => firebase, 'submit_for_review' => inputs['ios_submit_for_review'] == true }
    cfg['targets'] = pairs('ios_extension_targets') if inputs['ios_extension_targets']
    cfg['groups'] = list(inputs['tester_groups']) if inputs['tester_groups'] && dist != 'app_store'
    encryption = inputs['ios_uses_non_exempt_encryption']
    cfg['uses_non_exempt_encryption'] = encryption.to_s == 'true' unless encryption.nil?
    path = inputs['ios_google_service_info_path'] ||
           google_path('GOOGLE_SERVICE_INFO_PLIST_BASE64', 'ios_google_service_info_path', 'flutter' => 'ios/Runner/GoogleService-Info.plist')
    cfg['secret_files'] = { path => 'GOOGLE_SERVICE_INFO_PLIST_BASE64' } if path
    cfg.compact
  end

  # Restores the Firebase config file where the stack expects it, when its secret is set.
  def google_path(secret_name, input, defaults)
    return nil unless present(secret_name)

    kind = inputs['stack'] && inputs['stack'] != 'auto' ? inputs['stack'] : detect_stack(File.expand_path(inputs['working_directory'] || '.', REPO))
    defaults[kind] || raise(Error, "#{secret_name} is set but its location isn't known for #{kind}. Pass #{input}")
  end

  def app = config['app'] || {}
  def tools = config['tools'] || {}
  def root = File.expand_path(app['root'] || '.', REPO)
  def environments = config['environments'] || {}

  def deep_merge(a, b)
    (a || {}).merge(b || {}) { |_, x, y| x.is_a?(Hash) && y.is_a?(Hash) ? deep_merge(x, y) : y }
  end

  def environment(name)
    raise Error, "Unknown environment '#{name}'. Defined: #{environments.keys.join(', ')}" unless environments.key?(name)

    own = environments[name] || {}
    merged = deep_merge(config['defaults'], own)
    %w[android ios].each { |p| merged.delete(p) unless own.key?(p) }
    merged
  end

  def validate
    errors = key_errors
    return errors unless errors.empty?

    offset = app['build_number_offset'] || 0
    errors << 'app.build_number_offset must be a whole number, 0 or more' unless offset.is_a?(Integer) && offset >= 0
    errors << 'app.build_number must be timestamp or ci' unless [nil, 'timestamp', 'ci'].include?(app['build_number'])
    unless [nil, 'auto'].include?(app['version']) || app['version'].to_s.match?(/\A\d+\.\d+\.\d+\z/)
      errors << 'app.version must be auto or a quoted "1.2.3"'
    end
    errors << "app.stack must be auto or one of #{STACKS.join(', ')}" unless (STACKS + ['auto', nil]).include?(app['stack'])
    errors << 'no environments are defined' if environments.empty?
    (config['triggers'] || []).each_with_index do |t, i|
      at = "triggers[#{i}]"
      errors << "#{at}: event must be one of #{EVENTS.join(', ')}" unless EVENTS.include?(t['event'])
      errors << "#{at}: action must be one of #{ACTIONS.join(', ')}" unless ACTIONS.include?(t['action'] || 'deploy')
      unless (Array(t['platforms']) - %w[android ios]).empty?
        errors << "#{at}: platforms may only list android and ios"
      end
      next if t['action'] == 'check'

      errors << "#{at}: unknown environment '#{t['environment']}'" unless environments.key?(t['environment'])
    end
    environments.each_key do |name|
      errors << "environment '#{name}': use letters, digits, - and _ only" unless name.to_s.match?(/\A[A-Za-z0-9_-]+\z/)
      e = environment(name)
      errors.concat(env_errors(name, e))
      %w[android ios].each do |platform|
        next unless (c = e[platform])

        at = "#{name}.#{platform}"
        dist = c['distribute'] || 'none'
        errors << "#{at}.distribute must be one of #{DISTRIBUTE[platform].join(', ')}" unless DISTRIBUTE[platform].include?(dist)
        errors.concat(play_errors(at, c)) if dist == 'play'
        errors << "#{at}.application_id is not a valid Android ID" if c['application_id'] && !c['application_id'].to_s.match?(/\A[A-Za-z]\w*(\.[A-Za-z]\w*)+\z/)
        errors << "#{at}.bundle_id may only use letters, digits, - and ." if c['bundle_id'] && !c['bundle_id'].to_s.match?(/\A[A-Za-z0-9.-]+\z/)
        need = []
        need << 'application_id' if platform == 'android' && dist == 'play'
        need += %w[bundle_id team_id] if platform == 'ios'
        need << 'firebase_app_id' if dist == 'firebase'
        need.each { |k| errors << "#{at}.#{k} is not set" if [nil, '', 'CHANGE_ME'].include?(c[k]) }
      end
    end
    errors
  end

  def key_errors
    errors = []
    check = lambda do |hash, kind, at|
      next if hash.nil?
      next errors << "#{at} must be a group of settings" unless hash.is_a?(Hash)

      (hash.keys.map(&:to_s) - KEYS[kind]).reject { |k| k.start_with?('x-') }.each do |k|
        hint = k == 'true' ? ' (use `event:`, because YAML reads `on:` as true)' : ''
        errors << "#{at}: unknown setting '#{k}'#{hint}"
      end
    end
    check.call(config, 'top', 'mobile-ci.yml')
    check.call(config['app'], 'app', 'app')
    check.call(config['tools'], 'tools', 'tools')
    return errors << 'triggers must be a list' unless [NilClass, Array].any? { |c| config['triggers'].is_a?(c) }

    (config['triggers'] || []).each_with_index { |t, i| check.call(t, 'trigger', "triggers[#{i}]") }
    return errors << 'environments must be a group of settings' unless environments.is_a?(Hash)

    { 'defaults' => config['defaults'] }.merge(environments).each do |name, e|
      check.call(e, 'env', name)
      next unless e.is_a?(Hash)

      %w[android ios].each { |p| check.call(e[p], p, "#{name}.#{p}") }
    end
    errors
  end

  def env_errors(name, env)
    errors = []
    (env['vars'] || {}).each do |k, v|
      errors << "#{name}.vars.#{k}: not a valid variable name" unless k.to_s.match?(/\A[A-Za-z_]\w*\z/)
      errors << "#{name}.vars.#{k}: this name would break the build tools" if k.to_s.match?(RESERVED_VARS)
      errors << "#{name}.vars.#{k}: must be a single-line value" if v.is_a?(Hash) || v.is_a?(Array) || v.to_s.include?("\n")
    end
    Array(env['allowed_refs']).each do |r|
      errors << "#{name}.allowed_refs: '#{r}' must start with tag: or branch:" unless r.to_s.match?(/\A(tag|branch):./)
    end
    unless [nil, true, false].include?(env['require_approval'])
      errors << "#{name}.require_approval must be true or false"
    end
    errors
  end

  def play_errors(at, cfg)
    status = cfg['release_status'] || 'draft'
    rollout = cfg['rollout']
    errors = []
    errors << "#{at}.release_status must be one of #{TRACK_STATUS.join(', ')}" unless TRACK_STATUS.include?(status)
    if status == 'inProgress' && !(rollout.is_a?(Numeric) && rollout.positive? && rollout < 1)
      errors << "#{at}.rollout must be between 0 and 1 (such as 0.1) when release_status is inProgress"
    elsif status != 'inProgress' && rollout
      errors << "#{at}.rollout only works with release_status: inProgress"
    end
    errors
  end

  # ---------- which CI, which event ----------
  def present(key) = ENV[key].to_s.strip.empty? ? nil : ENV[key].strip

  def provider
    return 'github' if ENV['GITHUB_ACTIONS']
    return 'gitlab' if ENV['GITLAB_CI']
    return 'bitbucket' if ENV['BITBUCKET_BUILD_NUMBER']
    return 'codemagic' if ENV['CM_BUILD_ID'] || ENV['CM_BRANCH']

    'generic'
  end

  # Returns [event, ref]. MOBILE_CI_EVENT / MOBILE_CI_REF support any other CI.
  def context
    return [ENV['MOBILE_CI_EVENT'], ENV['MOBILE_CI_REF'].to_s] if present('MOBILE_CI_EVENT')

    case provider
    when 'github'
      event = ENV['GITHUB_EVENT_NAME']
      return ['pull_request', ENV['GITHUB_BASE_REF']] if event.to_s.start_with?('pull_request')
      return ['manual', ENV['GITHUB_REF_NAME']] if %w[workflow_dispatch repository_dispatch].include?(event)
      return ['schedule', ENV['GITHUB_REF_NAME']] if event == 'schedule'

      [ENV['GITHUB_REF_TYPE'] == 'tag' ? 'tag' : 'push', ENV['GITHUB_REF_NAME']]
    when 'gitlab'
      source = ENV['CI_PIPELINE_SOURCE']
      return ['pull_request', ENV['CI_MERGE_REQUEST_TARGET_BRANCH_NAME']] if source == 'merge_request_event'

      event = { 'schedule' => 'schedule', 'push' => 'push' }.fetch(source, 'manual')
      event = 'tag' if event == 'push' && present('CI_COMMIT_TAG')
      [event, ENV['CI_COMMIT_REF_NAME']]
    when 'bitbucket'
      return ['pull_request', ENV['BITBUCKET_PR_DESTINATION_BRANCH']] if present('BITBUCKET_PR_ID')
      return ['manual', ENV['BITBUCKET_TAG'] || ENV['BITBUCKET_BRANCH']] if present('MOBILE_CI_ENVIRONMENT')

      present('BITBUCKET_TAG') ? ['tag', ENV['BITBUCKET_TAG']] : ['push', ENV['BITBUCKET_BRANCH']]
    when 'codemagic'
      return ['pull_request', ENV['CM_PULL_REQUEST_DEST']] if ENV['CM_PULL_REQUEST'] == 'true'
      return ['manual', ENV['CM_BRANCH']] unless [nil, 'auto'].include?(present('MOBILE_CI_ENVIRONMENT'))

      present('CM_TAG') ? ['tag', ENV['CM_TAG']] : ['push', ENV['CM_BRANCH']]
    else
      ['manual', ENV['MOBILE_CI_REF'].to_s]
    end
  end

  def match_trigger(event, ref)
    (config['triggers'] || []).find do |t|
      t['event'] == event && Array(t['pattern'] || '*').any? { |p| File.fnmatch(p.to_s, ref.to_s, File::FNM_EXTGLOB) }
    end
  end

  # ---------- decide what this run does ----------
  # Later jobs reuse the first job's decision instead of deciding again.
  def current_plan
    present('MOBILE_CI_RESOLVED') ? JSON.parse(ENV['MOBILE_CI_RESOLVED']) : resolve
  end

  # Always decides from scratch, so a hand-set MOBILE_CI_RESOLVED can't skip an approval.
  def resolve
    errors = validate
    raise Error, "#{inputs? ? 'The workflow inputs have' : 'mobile-ci.yml has'} problems:\n  - #{errors.join("\n  - ")}" unless errors.empty?

    event, ref = context
    chosen = present('MOBILE_CI_ENVIRONMENT')
    chosen = nil if chosen == 'auto'
    if inputs?
      # The caller's own `on:` already chose the environment. Pull requests only ever run tests.
      action = event == 'pull_request' ? 'check' : (inputs['action'] || 'deploy')
      raise Error, "action must be one of #{ACTIONS.join(', ')}" unless ACTIONS.include?(action)

      rule = { 'environment' => environments.keys.first, 'action' => action }
    elsif event == 'manual' && chosen
      rule = { 'environment' => chosen, 'action' => present('MOBILE_CI_ACTION') || 'deploy' }
      raise Error, "Unknown action '#{rule['action']}'" unless ACTIONS.include?(rule['action'])
    else
      on_tag = ENV['GITHUB_REF_TYPE'] == 'tag' || present('CI_COMMIT_TAG') || present('BITBUCKET_TAG') || present('CM_TAG')
      rule = match_trigger(event == 'manual' ? (on_tag ? 'tag' : 'push') : event, ref)
    end
    base = { 'event' => event, 'ref' => ref, 'action' => 'none', 'environment' => '', 'checks' => false,
             'android' => false, 'ios' => false, 'needs_approval' => false, 'held' => false,
             'protected' => false, 'planned_at' => Time.now.to_i / 60,
             'version' => '', 'build_number' => build_number }
    return base.merge('reason' => "No trigger matches #{event} '#{ref}'") unless rule

    action = rule['action'] || 'deploy'
    return base.merge('action' => action, 'checks' => true, 'reason' => 'Tests only') if action == 'check'

    base['version'] = version(event, ref)

    name = rule['environment']
    env = environment(name)
    wanted = present('MOBILE_CI_PLATFORM')
    wanted = nil if wanted == 'all'
    raise Error, "Unknown platform '#{wanted}'" if wanted && !DISTRIBUTE.key?(wanted)

    raise Error, "#{name} has no #{wanted} settings in mobile-ci.yml" if wanted && !env.key?(wanted)

    check_ref(name, env, event, ref)
    allowed = wanted ? [wanted] : (rule['platforms'] || %w[android ios])
    # Any build of a protected environment is gated, uploaded or not: a signed prod app is worth protecting.
    gated = protected?(name, env)
    check_pins if gated
    held = gated && !approved?(name)
    base.merge('action' => action, 'environment' => name, 'checks' => !held, 'held' => held, 'needs_approval' => gated, 'protected' => gated,
               'stack' => stack, 'cfg' => env.slice('android', 'ios'), 'tools' => tools.slice('java', 'xcode'),
               'notes' => git('log', '-5', '--no-merges', '--pretty=- %s')[0, 450],
               'android' => !held && allowed.include?('android') && env.key?('android'),
               'ios' => !held && allowed.include?('ios') && env.key?('ios'),
               'reason' => held ? held_message(name) : "#{action} #{name}")
  end

  def protected?(name, env)
    env['require_approval'].nil? ? !SAFE_ENVIRONMENTS.include?(name.downcase) : env['require_approval'] == true
  end

  # What ships to real users must be built with exactly the tools that were reviewed.
  def check_pins
    unless File.exist?(File.join(CI_DIR, 'Gemfile.lock'))
      raise Error, 'ci/Gemfile.lock is missing, so tool versions are not locked. Run the "Lock tool versions" workflow and commit its file'
    end
    flutter = tools['flutter']
    return unless stack == 'flutter' && flutter && !flutter.to_s.match?(/\A\d+\.\d+\.\d+\z/)

    raise Error, "Protected environments need an exact Flutter version such as #{DEFAULT_FLUTTER}, not '#{flutter}'"
  end

  DEFAULT_FLUTTER = '3.50.4'
  DEFAULT_NODE = '24.24.0'

  # allowed_refs stops, say, a manual prod deploy from a feature branch.
  def check_ref(name, env, event, ref)
    rules = Array(env['allowed_refs'])
    return if rules.empty?

    tags = git('tag', '--points-at', 'HEAD').split("\n").map { |t| "tag:#{t}" }
    here = event == 'tag' ? ["tag:#{ref}"] : ["branch:#{ref}", *tags]
    return if rules.any? { |r| here.any? { |h| File.fnmatch(r, h, File::FNM_EXTGLOB) } }

    raise Error, "#{name} can only be built from #{rules.join(', ')}. This run is on #{here.first}"
  end

  # Approval counts when a person ticks it on a manual run, or when the CI itself
  # pauses the deploy job for a reviewer (GitHub reviewers, GitLab manual jobs).
  def approved?(name)
    return true if ENV['MOBILE_CI_APPROVED'] == 'true' && context.first == 'manual'
    return true if provider == 'gitlab'

    provider == 'github' && github_reviewers?(name)
  end

  def github_reviewers?(name)
    return false unless ENV['GITHUB_TOKEN'] && ENV['GITHUB_REPOSITORY']

    uri = URI("#{ENV['GITHUB_API_URL'] || 'https://api.github.com'}/repos/#{ENV['GITHUB_REPOSITORY']}/environments/#{name}")
    res = Net::HTTP.get_response(uri, { 'Authorization' => "Bearer #{ENV['GITHUB_TOKEN']}",
                                        'Accept' => 'application/vnd.github+json' })
    return false unless res.is_a?(Net::HTTPSuccess)

    (JSON.parse(res.body)['protection_rules'] || []).any? { |r| r['type'] == 'required_reviewers' }
  rescue StandardError => e
    warn "Could not read environment protection rules: #{e.message}"
    false
  end

  def held_message(name)
    return "#{name} needs approval. Start a manual run on this same tag or branch, passing approved: true" if inputs?

    "#{name} needs approval. Start a manual run on this same tag or branch with environment=#{name} and approved=true"
  end

  # ---------- versions ----------
  def git(*args)
    out, status = Open3.capture2('git', '-c', 'safe.directory=*', '-C', REPO, *args, err: File::NULL)
    status.success? ? out.strip : ''
  end

  def version(event, ref)
    fixed = app['version'].to_s
    return fixed unless ['', 'auto'].include?(fixed)

    git('fetch', '--unshallow', '--tags') if git('rev-parse', '--is-shallow-repository') == 'true'
    match = app['tag_match'] || 'v[0-9]*'
    if event == 'tag'
      return ref[/\d+\.\d+\.\d+/] || raise(Error, "Tag '#{ref}' has no version in it. Use a tag like v1.2.3")
    end
    if (exact = git('describe', '--tags', '--exact-match', '--match', match)[/\d+\.\d+\.\d+/])
      return exact
    end

    # Untagged builds use the next patch: TestFlight rejects builds of a version already released.
    tag = git('describe', '--tags', '--abbrev=0', '--match', match)
    last = tag[/\d+\.\d+\.\d+/]
    return '0.1.0' unless last
    return last if tag.match?(/\d+\.\d+\.\d+-/) # after v2.0.0-rc1 we are still heading for 2.0.0

    major, minor, patch = last.split('.').map(&:to_i)
    "#{major}.#{minor}.#{patch + 1}"
  end

  def build_number
    base = if app['build_number'].to_s == 'ci'
             ENV['GITHUB_RUN_NUMBER'] || ENV['CI_PIPELINE_IID'] || ENV['BITBUCKET_BUILD_NUMBER'] ||
               ENV['PROJECT_BUILD_NUMBER'] || raise(Error, 'build_number: ci is set but this CI has no run number')
           else
             Time.now.to_i / 60
           end
    number = base.to_i + app['build_number_offset'].to_i
    raise Error, "Build number #{number} is over Google Play's limit of #{MAX_VERSION_CODE}" if number > MAX_VERSION_CODE

    number
  end

  # ---------- stack detection ----------
  def stack
    @stack ||= begin
      set = app['stack'] || 'auto'
      set == 'auto' ? detect_stack : set
    end
  end

  def detect_stack(root = self.root)
    pubspec = File.join(root, 'pubspec.yaml')
    return 'flutter' if File.exist?(pubspec) && File.read(pubspec).match?(/^\s+sdk:\s*flutter/)

    if File.exist?(File.join(root, 'package.json'))
      deps = package_json(root)['dependencies'] || {}
      # Bare React Native apps may use Expo modules, so committed native folders decide.
      return 'expo' if deps.key?('expo') && !native_committed?(root)
      return 'react-native' if deps.key?('react-native')
    end
    gradle = Dir.glob(File.join(root, '{,*/,*/*/}*.gradle{,.kts}')) + [File.join(root, 'gradle/libs.versions.toml')]
    return 'kmp' if gradle.any? { |f| File.exist?(f) && File.read(f).match?(/kotlin\.multiplatform|kotlinMultiplatform|kotlin\("multiplatform"\)/) }
    return 'native' if gradle.any? { |f| File.exist?(f) } || Dir.glob(File.join(root, '{,ios/}*.xcodeproj')).any?

    raise Error, "Could not detect the app stack in #{root}. Set app.stack in mobile-ci.yml"
  end

  def js? = %w[react-native expo].include?(stack)
  def package_json(root = self.root) = JSON.parse(File.read(File.join(root, 'package.json')))

  def native_committed?(root = self.root) = !git('ls-files', '--', File.join(root, 'android'), File.join(root, 'ios')).empty?

  LOCKFILES = { 'pnpm-lock.yaml' => 'pnpm', 'yarn.lock' => 'yarn', 'bun.lock' => 'bun', 'bun.lockb' => 'bun',
                'package-lock.json' => 'npm' }.freeze

  # Workspaces keep the lockfile at the repo root, so look upwards from the app.
  def lockfile
    @lockfile ||= begin
      dir = root
      loop do
        found = LOCKFILES.keys.map { |f| File.join(dir, f) }.select { |f| File.exist?(f) }
        kinds = found.map { |f| LOCKFILES[File.basename(f)] }.uniq
        raise Error, "Several lockfiles in #{dir}: #{found.map { |f| File.basename(f) }.join(', ')}. Keep one" if kinds.length > 1
        break found.first if found.any?
        raise Error, 'No lockfile found. Commit package-lock.json, yarn.lock, pnpm-lock.yaml or bun.lock' if dir == File.expand_path(REPO) || dir == '/'

        dir = File.dirname(dir)
      end
    end
  end

  def package_manager = LOCKFILES.fetch(File.basename(lockfile))

  def gradle_root
    [root, File.join(root, 'android')].find { |d| File.exist?(File.join(d, 'gradlew')) } ||
      raise(Error, "No gradlew found in #{root} or its android folder")
  end

  # Used by ci/setup.sh to install only what this job needs.
  def required_tools(target)
    platform, phase = target.split('-')
    if phase == 'release'
      plan = current_plan
      uploads = plan['action'] == 'deploy' && (plan['cfg'][platform]['distribute'] || 'none') != 'none'
      need = platform == 'android' ? ["JAVA=#{plan['tools']['java'] || 17}", 'ANDROID=1'] : []
      need << 'GEMS=1' if platform == 'ios' || uploads
      need << "XCODE=#{plan['tools']['xcode']}" if platform == 'ios' && plan['tools']['xcode']
      return need
    end

    need = []
    need << "FLUTTER=#{tools['flutter'] || DEFAULT_FLUTTER}" if stack == 'flutter'
    need << "NODE=#{tools['node'] || DEFAULT_NODE}" if js?
    need << 'BUN=1' if js? && package_manager == 'bun'
    gradle_stack = %w[native kmp].include?(stack) && (File.exist?(File.join(root, 'gradlew')) || File.exist?(File.join(root, 'android/gradlew')))
    java = platform == 'android' || (target == 'checks' && gradle_stack) || (platform == 'ios' && stack == 'kmp')
    need << "JAVA=#{tools['java'] || 17}" << 'ANDROID=1' if java
    need << 'GEMS=1' if platform == 'ios'
    need << "XCODE=#{tools['xcode']}" if platform == 'ios' && tools['xcode']
    need
  end

  # ---------- helpers ----------
  def sh(*cmd, dir: root, env: {})
    puts "\n$ #{cmd.length == 1 ? cmd.first : cmd.shelljoin}"
    $stdout.flush
    system(without_secrets.merge(env), *cmd, chdir: dir) || raise(Error, "Command failed: #{cmd.first(3).join(' ')}")
  end

  # Child processes start with no secrets. A caller that needs one passes it by name.
  def without_secrets
    names = SIGNING_SECRETS + APP_SECRETS + custom_secret_names
    ENV.keys.select { |k| names.any? { |n| k == n || k.end_with?("_#{n}") } }.to_h { |k| [k, nil] }
  end

  def custom_secret_names
    return [] if present('MOBILE_CI_RESOLVED') && !inputs? && !File.exist?(File.join(REPO, ENV['MOBILE_CI_CONFIG'] || 'mobile-ci.yml'))

    environments.keys.flat_map { |n| e = environment(n); [e, e['android'], e['ios']].compact.flat_map { |c| (c['secret_files'] || {}).values } }
  end

  # For downloads only. Uploads are never retried: a store may have accepted the first try.
  def retrying(attempts = 3)
    tries = 0
    begin
      tries += 1
      yield
    rescue Error => e
      raise if tries >= attempts

      warn "#{e.message}. Trying again (#{tries + 1} of #{attempts})"
      sleep(tries * (ENV['MOBILE_CI_RETRY_WAIT'] || 10).to_i)
      retry
    end
  end

  # PROD_NAME wins over NAME, so CIs without per-environment secrets still work.
  def secret(name, env_name)
    prefix = env_name.upcase.tr('-', '_')
    present("#{prefix}_#{name}") || present(name)
  end

  # What the release step needs to sign and upload.
  def release_secrets(platform, plan)
    name = plan['environment']
    dist = plan['action'] == 'deploy' ? (plan['cfg'][platform]['distribute'] || 'none') : 'none'
    need = platform == 'android' ? %w[ANDROID_KEYSTORE_BASE64 ANDROID_KEYSTORE_PASSWORD ANDROID_KEY_ALIAS ANDROID_KEY_PASSWORD] : %w[MATCH_GIT_URL MATCH_PASSWORD]
    need << 'MATCH_GIT_BASIC_AUTHORIZATION' if platform == 'ios' && secret('MATCH_GIT_URL', name).to_s.start_with?('https://')
    need << 'FIREBASE_SERVICE_ACCOUNT_JSON' if dist == 'firebase'
    need << 'PLAY_SERVICE_ACCOUNT_JSON' if dist == 'play'
    need += %w[APP_STORE_CONNECT_KEY_ID APP_STORE_CONNECT_ISSUER_ID APP_STORE_CONNECT_KEY_BASE64] if %w[testflight app_store].include?(dist)
    need
  end

  def secret_files(env, platform) = (env['secret_files'] || {}).merge(env[platform]['secret_files'] || {})

  def check_secrets(needed, name)
    needed = needed.uniq
    missing = needed.reject { |s| secret(s, name) }
    unless missing.empty?
      hint = provider == 'github' ? "\nPass them under secrets: in the caller. Custom names must also be listed in mobile-deploy.yml" : ''
      raise Error, "Missing secrets for #{name}: #{missing.join(', ')}#{hint}"
    end
    bad = needed.filter_map { |s| (problem = secret_problem(s, secret(s, name))) && "#{s} #{problem}" }
    raise Error, "Unusable secrets for #{name}:\n  - #{bad.join("\n  - ")}" unless bad.empty?
  end

  # GitHub hides a secret as it was saved, not its decoded form, so register that too.
  def mask_decoded(needed, name)
    return unless provider == 'github'

    needed.each do |s|
      value = secret(s, name)
      text = if s.end_with?('SERVICE_ACCOUNT_JSON')
               key = JSON.parse(json_secret(value))['private_key']
               [key, JSON.generate(key)[1..-2]].join("\n")
             elsif s == 'APP_STORE_CONNECT_KEY_BASE64' then value.unpack1('m')
             elsif s == 'MATCH_GIT_BASIC_AUTHORIZATION' then [value.unpack1('m'), value.unpack1('m').split(':', 2).last].join("\n")
             end
      text.to_s.lines.map(&:strip).reject { |l| l.length < 8 || l.start_with?('-----') }.each { |l| puts "::add-mask::#{l}" }
    end
  end

  # Catches paste mistakes in seconds rather than after a 20-minute build. Never prints a value.
  def secret_problem(name, value)
    case name
    when 'PLAY_SERVICE_ACCOUNT_JSON', 'FIREBASE_SERVICE_ACCOUNT_JSON'
      data = JSON.parse(json_secret(value))
      'is not a service account key' unless data.is_a?(Hash) && data['client_email'] && data['private_key']
    when 'APP_STORE_CONNECT_KEY_BASE64'
      'is not a base64-encoded .p8 key' unless value.unpack1('m').include?('BEGIN PRIVATE KEY')
    when 'MATCH_GIT_BASIC_AUTHORIZATION'
      'is not base64 of username:token' unless value.unpack1('m').include?(':')
    when /_BASE64\z/
      'is not valid base64' if value.gsub(/\s/, '').then { |v| v.unpack1('m').empty? || !v.match?(%r{\A[A-Za-z0-9+/]+=*\z}) }
    end
  rescue JSON::ParserError
    'is not valid JSON'
  end

  # Some CIs mangle multi-line values, so base64 of the JSON works too.
  def json_secret(value) = value.start_with?('{') ? value : value.unpack1('m')

  # fastlane reads plain names, so hand it the values chosen for this environment.
  def fastlane_env(platform, plan)
    name = plan['environment']
    release_secrets(platform, plan).to_h do |s|
      value = secret(s, name)
      [s, s.end_with?('SERVICE_ACCOUNT_JSON') ? json_secret(value) : value]
    end
  end

  def write_file(path, content)
    full = File.expand_path(path, root)
    raise Error, "#{path} is outside the app folder" unless full.start_with?("#{root}/")
    raise Error, "#{path} is a symbolic link, so nothing was written" if File.symlink?(full)

    parent = File.dirname(full)
    parent = File.dirname(parent) until File.exist?(parent)
    inside = "#{File.realpath(parent)}/".start_with?("#{File.realpath(root)}/")
    raise Error, "#{path} leads outside the app folder through a symbolic link" unless inside

    (@originals ||= {})[full] ||= [File.exist?(full) ? File.binread(full) : nil]
    FileUtils.mkdir_p(File.dirname(full))
    File.open(full, File::WRONLY | File::CREAT | File::TRUNC | File::NOFOLLOW, 0o600) { |f| f.binmode.write(content) }
    File.chmod(0o600, full)
    full
  end

  # Self-hosted machines keep their disk, so leave no secrets behind.
  def restore_files
    (@originals || {}).each { |path, (content)| content ? File.binwrite(path, content) : FileUtils.rm_f(path) }
  end

  def app_env_file(env, name)
    vars = (env['vars'] || {}).transform_values(&:to_s)
    return nil if vars.empty? && !env['env_file']

    lines = vars.map { |k, v| "#{k}=#{v.match?(/[\s#'"\\]/) ? "\"#{v.gsub(/[\\"]/) { |c| "\\#{c}" }}\"" : v}" }
    extra = secret('APP_ENV_BASE64', name)
    lines << extra.unpack1('m').force_encoding('UTF-8').strip if extra && env['env_file']
    write_file(env['env_file'] || 'build/mobile-ci.env', "#{lines.join("\n")}\n")
  end

  def install_dependencies
    if stack == 'flutter'
      retrying { sh('flutter', 'pub', 'get') }
    elsif js?
      cmd = { 'npm' => %w[npm ci], 'pnpm' => %w[pnpm install --frozen-lockfile],
              'yarn' => %w[yarn install --immutable], 'bun' => %w[bun install --frozen-lockfile] }[package_manager]
      cmd = %w[yarn install --frozen-lockfile] if package_manager == 'yarn' && File.read(lockfile).include?('yarn lockfile v1')
      retrying { sh(*cmd, dir: File.dirname(lockfile)) }
    end
  end

  # ---------- commands ----------
  def checks
    plan = current_plan
    return puts("Skipping checks: #{plan['reason']}") unless plan['checks']

    install_dependencies
    custom = config['checks']
    return custom.each { |c| sh(c) } if custom

    case stack
    when 'flutter'
      sh('flutter', 'analyze')
      sh('flutter', 'test') if Dir.exist?(File.join(root, 'test'))
    when 'react-native', 'expo'
      scripts = package_json['scripts'] || {}
      %w[lint test].each { |s| sh(package_manager, 'run', s, env: { 'CI' => 'true' }) if scripts.key?(s) }
    else
      gradle = [root, File.join(root, 'android')].find { |d| File.exist?(File.join(d, 'gradlew')) }
      return puts('No Gradle project here. Set `checks:` in mobile-ci.yml to run tests') unless gradle

      sh('bash', './gradlew', stack == 'kmp' ? 'allTests' : 'test', '--stacktrace', dir: gradle)
    end
  end

  def plan_for(platform)
    raise Error, 'Choose android or ios' unless DISTRIBUTE.key?(platform)

    plan = current_plan
    puts "Skipping #{platform}: #{plan['reason']}" unless plan[platform]
    plan[platform] ? plan : nil
  end

  def unsigned_dir(platform) = File.join(OUTPUT, 'unsigned', platform)
  def release_dir = File.join(OUTPUT, 'release').tap { |d| FileUtils.mkdir_p(d) }
  def build_secrets(plan, platform) = secret_files(environment(plan['environment']), platform).values

  # Bad or missing keys should fail in a minute, not after a long build.
  def preflight
    plan = current_plan
    %w[android ios].select { |p| plan[p] }.each do |platform|
      needed = release_secrets(platform, plan)
      check_secrets(needed, plan['environment'])
      with_keystore(plan['environment']) { nil } if platform == 'android'
      puts "#{platform}: #{needed.length} secrets are present and usable"
    end
  end

  # Runs the app's own code and everything it depends on, so treat this whole step as untrusted.
  def build(platform)
    return unless (plan = plan_for(platform))

    name = plan['environment']
    env = environment(name)
    check_secrets(build_secrets(plan, platform), name)
    # Number the build when it starts, not when it was planned. A full re-run then
    # still gets a number higher than anything already uploaded.
    plan['build_number'] = build_number

    puts "build #{platform} | #{name} | #{stack} | #{plan['version']} (#{plan['build_number']})"
    (env['vars'] || {}).each { |k, v| ENV[k] = v.to_s }
    ENV['EXPO_NO_TELEMETRY'] = '1'
    env_file = app_env_file(env, name)
    secret_files(env, platform).each { |path, s| write_file(path, secret(s, name).unpack1('m')) }
    dir = unsigned_dir(platform)
    FileUtils.rm_rf(dir)
    FileUtils.mkdir_p(dir)
    install_dependencies
    if stack == 'expo' && !native_committed? # prebuild --clean would erase committed native code
      sh('npx', 'expo', 'prebuild', '--platform', platform, '--no-install', '--clean')
    end
    platform == 'android' ? build_android(plan, env['android'], env_file, dir) : build_ios(plan, env['ios'], env_file, dir)
    File.write(File.join(dir, 'build.json'), JSON.generate('build_number' => plan['build_number']))
  ensure
    restore_files
  end

  # Runs on a clean machine in GitHub and GitLab. Everything from the build step is checked, not trusted.
  def release(platform)
    return unless (plan = plan_for(platform))

    needed = release_secrets(platform, plan)
    check_secrets(needed, plan['environment'])
    mask_decoded(needed, plan['environment'])
    plan['build_number'] = built_number(plan, platform)
    puts "release #{platform} | #{plan['environment']} | #{plan['version']} (#{plan['build_number']})"
    platform == 'android' ? release_android(plan) : release_ios(plan)
  end

  def built_number(plan, platform)
    file = File.join(unsigned_dir(platform), 'build.json')
    raise Error, "No build found for #{platform}. Run the build step first" unless File.file?(file)

    number = JSON.parse(File.read(file))['build_number']
    newest = plan['build_number'] + (Time.now.to_i / 60) - plan['planned_at']
    return number if number.is_a?(Integer) && number.between?(plan['build_number'], newest)

    raise Error, "Build number #{number.inspect} does not belong to this run"
  end

  def fastlane(lane, plan, extra, env = {})
    Dir.mktmpdir do |dir|
      file = File.join(dir, 'job.json')
      File.write(file, JSON.generate({ 'plan' => plan, 'config' => plan['cfg'][lane.split.first] }.merge(extra)))
      sh('bundle', 'exec', 'fastlane', *lane.split, dir: CI_DIR,
         env: { **env, 'MOBILE_CI_JOB' => file, 'FASTLANE_SKIP_UPDATE_CHECK' => '1', 'FASTLANE_HIDE_CHANGELOG' => '1',
                'FASTLANE_OPT_OUT_USAGE' => '1' })
    end
  end

  # ---------- Android ----------
  def build_android(plan, cfg, env_file, out)
    artifact = cfg['artifact'] || (cfg['distribute'] == 'play' ? 'aab' : 'apk')
    raise Error, "android.artifact must be apk or aab" unless %w[apk aab].include?(artifact)

    started = Time.now - 2
    with_gradle_injection(plan, cfg) do
      if stack == 'flutter'
        cmd = ['flutter', 'build', artifact == 'aab' ? 'appbundle' : 'apk', "--#{cfg['build_type'] || 'release'}",
               '--build-name', plan['version'], '--build-number', plan['build_number'].to_s]
        cmd += ['--flavor', cfg['flavor']] if cfg['flavor']
        cmd += ['--dart-define-from-file', env_file] if env_file
        cmd += Array(cfg['args'])
        sh(*cmd)
      else
        cap = ->(s) { s.to_s.sub(/\A./, &:upcase) }
        task = "#{artifact == 'aab' ? 'bundle' : 'assemble'}#{cap.call(cfg['flavor'])}#{cap.call(cfg['build_type'] || 'release')}"
        sh('bash', './gradlew', ":#{android_module(cfg)}:#{task}", '--stacktrace', *Array(cfg['args']), dir: gradle_root)
      end
    end

    file = newest_artifact(artifact, started)
    check_identity(plan, cfg, started)
    FileUtils.cp(file, File.join(out, "app.#{artifact}"))
    mapping = Dir.glob(File.join(root, '**/build/**/outputs/mapping/**/mapping.txt')).select { |f| File.mtime(f) >= started }
    FileUtils.cp(mapping.max_by { |f| File.mtime(f) }, File.join(out, 'mapping.txt')) if mapping.any? # to read crash reports
  end

  def release_android(plan)
    cfg = plan['cfg']['android']
    source = Dir.glob(File.join(unsigned_dir('android'), 'app.{apk,aab}'))
    raise Error, 'Expected exactly one Android build' unless source.length == 1 && !File.symlink?(source.first)

    ext = File.extname(source.first)
    target = File.join(release_dir, "#{plan['environment']}-#{plan['version']}-#{plan['build_number']}#{ext}")
    ext == '.apk' ? sign_apk(plan, source.first, target) : sign_aab(plan, source.first, target)
    check_android_package(plan, cfg, target)
    mapping = File.join(unsigned_dir('android'), 'mapping.txt')
    FileUtils.cp(mapping, "#{target}.mapping.txt") if File.file?(mapping) && !File.symlink?(mapping)
    puts "Signed #{File.basename(target)}"
    return if plan['action'] == 'build' || (cfg['distribute'] || 'none') == 'none'

    fastlane('android upload', plan, { 'artifact' => target }, fastlane_env('android', plan))
  end

  def sdk_tool(name)
    sdk = ENV['ANDROID_HOME'] || ENV['ANDROID_SDK_ROOT']
    found = Dir.glob("#{sdk}/build-tools/*/#{name}").reject { |f| f.include?('-rc') }
    found.max_by { |f| Gem::Version.new(f[%r{build-tools/([\d.]+)}, 1] || '0') } || raise(Error, "#{name} not found in the Android SDK (#{sdk})")
  end

  # Yields the real keystore, its passwords (as environment variables) and its certificate's fingerprint.
  def with_keystore(name)
    Dir.mktmpdir do |dir|
      store = File.join(dir, 'upload.keystore')
      File.binwrite(store, secret('ANDROID_KEYSTORE_BASE64', name).unpack1('m'))
      File.chmod(0o600, store)
      check_keystore(store, name)
      env = { 'MCI_STORE' => secret('ANDROID_KEYSTORE_PASSWORD', name), 'MCI_KEY' => secret('ANDROID_KEY_PASSWORD', name) }
      key_alias = secret('ANDROID_KEY_ALIAS', name)
      cert, status = Open3.capture2(env, 'keytool', '-exportcert', '-keystore', store, '-storepass:env', 'MCI_STORE', '-alias', key_alias,
                                    binmode: true, err: File::NULL)
      raise Error, 'Could not read the certificate from the keystore' unless status.success?

      require 'digest'
      yield store, key_alias, env, Digest::SHA256.hexdigest(cert)
    end
  end

  def sign_apk(plan, source, target)
    signer = sdk_tool('apksigner')
    with_keystore(plan['environment']) do |store, key_alias, env, fingerprint|
      sh(signer, 'sign', '--ks', store, '--ks-key-alias', key_alias, '--ks-pass', 'env:MCI_STORE', '--key-pass', 'env:MCI_KEY',
         '--out', target, source, dir: OUTPUT, env: env)
      out, status = Open3.capture2e(signer, 'verify', '--print-certs', target)
      check_fingerprint(status.success? ? out.scan(/certificate SHA-256 digest: (\h+)/).flatten : [], fingerprint)
    end
  end

  def sign_aab(plan, source, target)
    FileUtils.cp(source, target)
    # Remove the throwaway signature, or the bundle would carry two signers. 12 means there was none.
    system('zip', '-q', '-d', target, 'META-INF/MANIFEST.MF', 'META-INF/*.SF', 'META-INF/*.RSA', 'META-INF/*.DSA', 'META-INF/*.EC')
    raise Error, 'Could not clear the temporary signature' unless [0, 12].include?($CHILD_STATUS.exitstatus)

    with_keystore(plan['environment']) do |store, key_alias, env, fingerprint|
      sh('jarsigner', '-keystore', store, '-storepass:env', 'MCI_STORE', '-keypass:env', 'MCI_KEY', '-digestalg', 'SHA-256', target, key_alias,
         dir: OUTPUT, env: env)
      verified = system('jarsigner', '-verify', target, out: File::NULL)
      out, = Open3.capture2e('keytool', '-printcert', '-jarfile', target)
      signers = out.scan(/^Signer #\d+:/).length
      first = out[/SHA256: ([\h:]+)/, 1].to_s.delete(':').downcase
      check_fingerprint(verified && signers == 1 ? [first] : [], fingerprint)
    end
  end

  def check_fingerprint(found, expected)
    raise Error, 'The app is not signed by your upload key alone' unless found.uniq == [expected]
  end

  def check_android_package(plan, cfg, file)
    want = { 'name' => cfg['application_id'], 'versionCode' => plan['build_number'].to_s, 'versionName' => plan['version'] }.compact
    if file.end_with?('.apk')
      out, status = Open3.capture2e(sdk_tool('aapt2'), 'dump', 'badging', file)
      raise Error, 'Could not read the built APK' unless status.success?

      want.each do |key, value|
        got = out[/^package:.*?\b#{key}='([^']*)'/, 1]
        raise Error, "The built app has #{key} '#{got}', expected '#{value}'" unless got == value
      end
    else
      # Bundles hold a binary manifest. Play checks the ID again on upload.
      manifest, = Open3.capture2('unzip', '-p', file, 'base/manifest/AndroidManifest.xml', binmode: true, err: File::NULL)
      want.each { |key, value| raise Error, "The built bundle does not have #{key} '#{value}'" unless manifest.include?(value.b) }
    end
  end

  def android_module(cfg)
    return cfg['module'] if cfg['module']

    found = Dir.glob(File.join(gradle_root, '*/build.gradle{,.kts}')).select do |f|
      File.read(f).match?(/com\.android\.application|plugins\.android\.?application/i)
    end
    names = found.map { |f| File.basename(File.dirname(f)) }.uniq
    raise Error, "Set android.module in mobile-ci.yml (application modules found: #{names.join(', ').then { |s| s.empty? ? 'none' : s }})" unless names.length == 1

    names.first
  end

  # Versions any Gradle build, and signs it with a key that exists only for this build, without edits to the app's own Gradle files.
  # Everything lives in the user's Gradle home for the length of the build, then goes.
  def with_gradle_injection(plan, cfg)
    home = ENV['GRADLE_USER_HOME'] || File.join(Dir.home, '.gradle')
    init = File.join(home, 'init.d', 'mobile-ci.init.gradle')
    props = File.join(home, 'gradle.properties')
    FileUtils.mkdir_p(home)
    lock = File.open(File.join(home, 'mobile-ci.lock'), 'w')
    lock.flock(File::LOCK_EX) # two builds on one self-hosted machine must not swap keys
    original = File.exist?(props) ? File.read(props) : nil
    # Drop anything a killed build left behind.
    original = original&.sub(/\n?#{PROPS_MARK} start.*#{PROPS_MARK} end\n?/m, '')
    Dir.mktmpdir do |dir|
      store = File.join(dir, 'throwaway.keystore')
      password = SecureRandom.hex(24)
      made = system({ 'MCI_STORE' => password }, 'keytool', '-genkeypair', '-keystore', store, '-storetype', 'PKCS12', '-storepass:env', 'MCI_STORE',
                    '-keypass:env', 'MCI_STORE', '-alias', 'throwaway', '-dname', 'CN=Throwaway build key', '-keyalg', 'RSA', '-keysize', '2048',
                    '-validity', '2', out: File::NULL, err: File::NULL)
      raise Error, 'Could not create the temporary signing key' unless made

      values = { 'store.file' => store, 'store.password' => password, 'key.alias' => 'throwaway', 'key.password' => password }
      lines = values.map { |k, v| "android.injected.signing.#{k}=#{escape_property(v)}" }
      lines << "mobileCi.versionCode=#{plan['build_number']}" << "mobileCi.versionName=#{plan['version']}"
      lines << "mobileCi.applicationId=#{cfg['application_id']}" if cfg['application_id'] && !cfg['flavor']
      FileUtils.mkdir_p(File.dirname(init))
      FileUtils.cp(File.join(CI_DIR, 'mobile-ci.init.gradle'), init)
      File.open(props, 'wb', 0o600) { |f| f.write([original, "#{PROPS_MARK} start", *lines, "#{PROPS_MARK} end"].compact.join("\n") + "\n") }
      File.chmod(0o600, props)
      yield
    ensure
      original ? File.write(props, original) : FileUtils.rm_f(props)
      FileUtils.rm_f(init)
      lock.close
    end
  end

  PROPS_MARK = '# mobile-ci'

  def check_keystore(store, name)
    env = { 'MCI_STORE' => secret('ANDROID_KEYSTORE_PASSWORD', name) }
    key_alias = secret('ANDROID_KEY_ALIAS', name)
    out, status = Open3.capture2e(env, 'keytool', '-list', '-keystore', store, '-storepass:env', 'MCI_STORE', '-alias', key_alias)
    return if status.success?

    raise Error, 'ANDROID_KEY_ALIAS does not match any key in the keystore' if out.include?('does not exist')
    raise Error, 'ANDROID_KEYSTORE_PASSWORD is wrong for this keystore' if out.match?(/password was incorrect|tampered/i)

    raise Error, 'ANDROID_KEYSTORE_BASE64 is not a usable keystore. Encode it again from the original file'
  end

  # Java .properties escaping.
  def escape_property(value)
    value.each_char.with_index.map do |c, i|
      if c == '\\' then '\\\\'
      elsif c == ' ' && i.zero? then '\\ '
      elsif c.ord > 126 then c.encode('UTF-16BE').unpack('n*').map { |u| format('\\u%04x', u) }.join
      else c
      end
    end.join
  end

  def newest_artifact(ext, since)
    files = Dir.glob(File.join(root, '**', 'build', '**', "*.#{ext}"))
               .reject { |f| f.include?('/node_modules/') || f.include?('/intermediates/') || f.include?('androidTest') }
               .select { |f| File.mtime(f) >= since }
    raise Error, "The build finished but produced no .#{ext}" if files.empty?

    require 'digest'
    files = files.group_by { |f| Digest::SHA256.file(f).hexdigest }.values.map(&:first) # Flutter keeps two copies
    return files.first if files.length == 1

    universal = files.select { |f| File.basename(f).include?('universal') }
    return universal.first if universal.length == 1

    raise Error, "The build produced several .#{ext} files: #{files.map { |f| File.basename(f) }.sort.join(', ')}. " \
                 'Turn off ABI splits or enable a universal APK'
  end

  # Reads what the build actually produced, in case the app's own Gradle code overrides our values.
  def check_identity(plan, cfg, since)
    manifests = Dir.glob(File.join(root, '**/build/**/intermediates/{merged_manifest,merged_manifests,packaged_manifests,bundle_manifest}/**/AndroidManifest.xml'))
                   .select { |f| File.mtime(f) >= since && !f.include?('/node_modules/') }.map { |f| File.read(f) }
                   .select { |x| x.include?('android:versionCode=') }
    return warn('WARNING: no merged manifest found, so the app ID and version were not checked') if manifests.empty?

    found = manifests.map { |x| [x[/\bpackage="([^"]+)"/, 1], x[/android:versionCode="(\d+)"/, 1], x[/android:versionName="([^"]*)"/, 1]] }.uniq
    want = [cfg['application_id'], plan['build_number'].to_s, plan['version']]
    return if found.any? { |f| f.zip(want).all? { |a, b| b.nil? || a == b } }

    raise Error, "Built the wrong app identity.\n  expected: #{want.compact.join(' ')}\n  built:    #{found.map { |f| f.join(' ') }.join(' | ')}\n" \
                 'Check application_id and flavor in mobile-ci.yml, and any suffix or version code logic in your Gradle files'
  end

  # ---------- iOS ----------
  def build_ios(plan, cfg, env_file, out)
    dir = cfg['dir'] ? File.expand_path(cfg['dir'], root) : find_ios_dir
    if stack == 'flutter'
      cmd = ['flutter', 'build', 'ios', '--release', '--config-only', '--no-codesign',
             '--build-name', plan['version'], '--build-number', plan['build_number'].to_s]
      cmd += ['--flavor', cfg['scheme']] if cfg['scheme'] && cfg['scheme'] != 'Runner'
      cmd += ['--dart-define-from-file', env_file] if env_file
      sh(*cmd, *Array(cfg['args']))
    elsif File.exist?(File.join(dir, 'Podfile'))
      retrying { sh('bundle', 'exec', 'pod', 'install', dir: dir) }
    end
    check_xcode(cfg)
    archive = File.join(out, 'app.xcarchive')
    fastlane('ios archive', plan, 'ios_dir' => dir, 'stack' => stack, 'archive' => archive)
    sh('tar', '-czf', 'app.xcarchive.tgz', 'app.xcarchive', dir: out) # keeps links and permissions intact between machines
    FileUtils.rm_rf(archive)
  end

  def release_ios(plan)
    packed = File.join(unsigned_dir('ios'), 'app.xcarchive.tgz')
    raise Error, 'Expected an iOS archive' unless File.file?(packed) && !File.symlink?(packed)

    names, status = Open3.capture2('tar', '-tzf', packed)
    unsafe = names.lines.map(&:chomp).reject { |n| n.match?(%r{\Aapp\.xcarchive(/|\z)}) && !n.split('/').include?('..') }
    raise Error, 'The iOS archive has unexpected contents' unless status.success? && unsafe.empty?

    Dir.mktmpdir do |dir|
      sh('tar', '-xzf', packed, '-C', dir, dir: OUTPUT)
      fastlane('ios release', plan, { 'archive' => File.join(dir, 'app.xcarchive'), 'output' => release_dir }, fastlane_env('ios', plan))
    end
  end

  # Apple has refused uploads from older versions since 28 April 2026.
  MIN_XCODE = 26

  def check_xcode(cfg)
    return unless %w[testflight app_store].include?(cfg['distribute'])

    major = Open3.capture2e('xcodebuild', '-version').first[/Xcode (\d+)/, 1].to_i
    raise Error, "Apple needs Xcode #{MIN_XCODE} or later and this runner uses #{major}. Set tools.xcode" if major < MIN_XCODE
  end

  def find_ios_dir
    %w[ios iosApp .].map { |d| File.expand_path(d, root) }
                    .find { |d| Dir.glob(File.join(d, '*.xc{odeproj,workspace}')).any? } ||
      raise(Error, 'No Xcode project found. Set ios.dir in mobile-ci.yml')
  end

  # ---------- adapter output ----------
  def runners(ci) = (config['runners'] || {})[ci] || {}

  def print_plan(plan)
    puts JSON.pretty_generate(plan.reject { |k, _| %w[cfg notes].include?(k) }) unless ENV['MOBILE_CI_PRINT'] == 'full'
    puts JSON.generate(plan) if ENV['MOBILE_CI_PRINT'] == 'full'
    warn "WARNING: #{plan['reason']}" if plan['held']
    return unless provider == 'github' && ENV['GITHUB_OUTPUT']

    r = runners('github')
    out = plan.slice('action', 'environment', 'version', 'held', 'protected', 'checks', 'android', 'ios')
              .merge('plan' => JSON.generate(plan), 'linux' => r['linux'] || 'ubuntu-24.04', 'macos' => r['macos'] || 'macos-26')
    raise Error, 'A value contains a line break' if out.values.any? { |v| v.to_s.match?(/[\r\n]/) }

    File.open(ENV['GITHUB_OUTPUT'], 'a') { |f| out.each { |k, v| f.puts "#{k}=#{v}" } }
    puts "::warning::#{plan['reason']}" if plan['held']
    summary = "**#{plan['reason']}** (#{plan['version']}, build #{plan['build_number']})"
    File.open(ENV['GITHUB_STEP_SUMMARY'], 'a') { |f| f.puts summary } if ENV['GITHUB_STEP_SUMMARY']
  end

  def gitlab_child(path)
    plan = resolve
    r = runners('gitlab')
    cache = lambda do |os|
      # Nothing cached reaches a protected build, and environments never share a cache.
      plan['protected'] ? {} : { 'cache' => { 'key' => "mobile-#{plan['environment']}-#{stack}-#{os}", 'paths' => ['.mobile-ci-cache/'] } }
    end
    linux = { 'image' => { 'name' => r['linux_image'] || 'cimg/android:2026.12.1', 'docker' => { 'user' => 'root' } } }
    mac = { 'tags' => [r['macos_tag'] || 'saas-macos-medium-m1'], 'image' => r['macos_image'] || 'macos-26-xcode-26' }
    # A value GitLab would expand must have its $ doubled.
    doc = { 'variables' => { 'GIT_DEPTH' => '0', 'MOBILE_CI_RESOLVED' => JSON.generate(plan).gsub('$', '$$') },
            'workflow' => { 'rules' => [{ 'when' => 'always' }] }, 'stages' => %w[checks build release] }
    doc['checks'] = linux.merge('stage' => 'checks', 'script' => ['bash ci/run.sh checks']) if plan['checks']
    { 'android' => linux, 'ios' => mac }.each do |platform, base|
      next unless plan[platform]

      # The build job names no environment, so secrets scoped to one never reach it.
      doc["#{platform}-build"] = base.merge(cache.call(platform == 'ios' ? 'macos' : 'linux')).merge(
        'stage' => 'build', 'script' => ["bash ci/run.sh #{platform}-build"],
        'artifacts' => { 'paths' => ["build-output/unsigned/#{platform}/"], 'expire_in' => plan['protected'] ? '7 days' : '1 day' }
      )
      job = base.merge('stage' => 'release', 'script' => ["bash ci/run.sh #{platform}-release"], 'needs' => ["#{platform}-build"],
                       'environment' => { 'name' => plan['environment'] }, 'resource_group' => "#{plan['environment']}-#{platform}",
                       'artifacts' => { 'paths' => ['build-output/release/'], 'expire_in' => plan['protected'] ? '1 day' : '7 days' })
      job.merge!('when' => 'manual', 'allow_failure' => false) if plan['needs_approval']
      doc["#{platform}-release"] = job
    end
    unless plan['checks'] || plan['android'] || plan['ios']
      doc['nothing-to-do'] = { 'stage' => 'checks', 'image' => 'alpine:3', 'script' => ['echo "No trigger matched this ref"'] }
    end
    File.write(path, YAML.dump(JSON.parse(JSON.generate(doc)))) # round trip drops YAML aliases
    puts JSON.pretty_generate(plan)
  end

  def main(argv)
    case argv.first
    when 'validate'
      errors = validate
      raise Error, "#{inputs? ? 'The workflow inputs have' : 'mobile-ci.yml has'} problems:\n  - #{errors.join("\n  - ")}" unless errors.empty?

      puts "mobile-ci.yml is valid (stack: #{stack})"
    when 'resolve' then print_plan(resolve)
    when 'gitlab-child' then gitlab_child(argv[1] || raise(Error, 'Give an output path'))
    when 'tools' then puts required_tools(argv[1])
    when 'should-run'
      plan = current_plan
      exit(plan[argv[1].split('-').first] ? 0 : 3)
    when 'checks' then checks
    when 'preflight' then preflight
    when 'build' then build(argv[1])
    when 'release' then release(argv[1])
    else raise Error, 'Usage: mobile_ci.rb validate|resolve|checks|preflight|build PLATFORM|release PLATFORM'
    end
  end
end

if $PROGRAM_NAME == __FILE__
  $stdout.sync = true
  begin
    MobileCI.main(ARGV)
  rescue MobileCI::Error => e
    warn "ERROR: #{e.message}"
    exit 1
  end
end
