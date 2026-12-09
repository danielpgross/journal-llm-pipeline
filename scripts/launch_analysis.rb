#!/usr/bin/env ruby
# frozen_string_literal: true

require 'date'
require 'digest'
require 'etc'
require 'fileutils'
require 'json'
require 'net/http'
require 'open3'
require 'openssl'
require 'optparse'
require 'shellwords'
require 'time'
require 'tmpdir'
require 'uri'

class JournalAnalysisLauncher
  class Error < StandardError; end

  BACKENDS = %w[grok bedrock].freeze
  DEFAULT_BACKEND = 'grok'

  XAI_API_HOST = 'api.x.ai'
  XAI_KEYCHAIN_SERVICE = 'journal-analysis-xai-api-key'
  GROK_SAFE_TOKEN_CEILING = 420_000
  GROK_HARD_TOKEN_LIMIT = 500_000

  BEDROCK_REGION = 'us-east-1'
  MIN_AWS_CLI = [2, 43, 3].freeze # Supports in-memory AssumeRole caching.

  BACKEND_CONFIG = {
    'grok' => {
      provider: 'xai',
      default_model: 'grok-4.7',
      models: %w[grok-4.7].freeze,
      thinking_levels: %w[low medium high xhigh].freeze,
      default_nono_profile: 'journals-grok'
    }.freeze,
    'bedrock' => {
      provider: 'amazon-bedrock',
      default_model: 'us.anthropic.claude-opus-5-5',
      models: %w[us.anthropic.claude-opus-5-5 us.anthropic.claude-sonnet-5-5].freeze,
      thinking_levels: %w[off minimal low medium high xhigh max].freeze,
      default_nono_profile: 'journals'
    }.freeze
  }.freeze

  MANIFEST_KEYS = %w[
    schema_version created_at start_date end_date recording_type counts omissions
    global_context_included redactions_applied estimated_tokens corpus_sha256
  ].freeze
  TYPES = %w[journals discussions both].freeze
  DELIVERY_FLAGS = %w[
    textDataDeliveryEnabled imageDataDeliveryEnabled embeddingDataDeliveryEnabled
    videoDataDeliveryEnabled audioDataDeliveryEnabled
  ].freeze
  CREDENTIAL_KEYS = {
    'AccessKeyId' => 'AWS_ACCESS_KEY_ID',
    'SecretAccessKey' => 'AWS_SECRET_ACCESS_KEY',
    'SessionToken' => 'AWS_SESSION_TOKEN'
  }.freeze

  SETTINGS_TEMPLATE = File.expand_path('../config/pi/settings.json', __dir__)
  ADHOC_INSTRUCTIONS_PATH = File.expand_path('../prompts/adhoc_analysis_system.txt', __dir__)
  ISO_TIMESTAMP = /\A\d{4}-\d{2}-\d{2}T(?:[01]\d|2[0-3]):[0-5]\d:[0-5]\d(?:\.\d+)?(?:Z|[+-](?:[01]\d|2[0-3]):[0-5]\d)\z/.freeze
  XML_ENTITIES = { '&' => '&amp;', '<' => '&lt;', '>' => '&gt;' }.freeze
  SYSTEM_PATH = %w[/usr/bin /bin].freeze
  TOOL_PATH = %w[/opt/homebrew/bin /usr/local/bin].freeze

  def initialize(argv)
    @home = Dir.home
    base = File.join(@home, 'Library/Application Support/JournalAnalysis')
    @options = {
      backend: DEFAULT_BACKEND,
      thinking: 'high',
      adhoc: false,
      snapshot_root: File.join(base, 'snapshots'),
      agent_dir: File.join(base, 'pi'),
      voice_notes_root: File.join(@home, 'Library/Mobile Documents/com~apple~CloudDocs/VoiceNotes'),
      global_context_path: File.join(@home, 'Library/Application Support/VoiceNotesPipeline/global_context.txt'),
      local_transcript_ext: File.join(@home, '.pi/agent/extensions/local-transcript/index.ts'),
      enable_local_transcript: true
    }

    parser = OptionParser.new do |opts|
      opts.banner = 'Usage: launch_analysis.rb [options] [<snapshot-path-or-hash> | --adhoc]'
      opts.on('--backend NAME', 'Backend: grok (default) or bedrock') { |v| @options[:backend] = v }
      opts.on('--model MODEL', 'Model ID (default: grok-4.7 for grok, us.anthropic.claude-opus-5-5 for bedrock)') { |v| @options[:model] = v }
      opts.on('--thinking LEVEL', 'Thinking effort (default: high)') { |v| @options[:thinking] = v }
      opts.on('--adhoc', 'Ad-hoc mode without a snapshot (loads unredacted global_context.txt; read-only VoiceNotes + CWD)') { @options[:adhoc] = true }
      opts.on('--snapshot PATH_OR_HASH', 'Snapshot target (alternative to positional argument)') { |v| @options[:snapshot] = v }
      opts.on('--snapshot-root PATH', 'Directory to search for a snapshot hash prefix') { |v| @options[:snapshot_root] = v }
      opts.on('--voice-notes-root PATH', 'VoiceNotes root for read-only @path attachments in --adhoc mode') { |v| @options[:voice_notes_root] = v }
      opts.on('--global-context PATH', 'Global context path for --adhoc mode') { |v| @options[:global_context_path] = v }
      opts.on('--local-transcript-ext PATH', 'Path to whitelisted local-transcript Pi extension entrypoint') { |v| @options[:local_transcript_ext] = v }
      opts.on('--no-local-transcript', 'Disable loading the whitelisted local-transcript extension') { @options[:enable_local_transcript] = false }
      opts.on('--nono-profile NAME', 'Nono profile override (default: journals-grok or journals)') { |v| @options[:nono_profile] = v }
      opts.on('--agent-dir PATH', 'Dedicated Pi configuration directory') { |v| @options[:agent_dir] = v }
      opts.on('--dry-run', 'Run preflight checks, but do not start Nono or Pi') { @options[:dry_run] = true }
      opts.on('-h', '--help', 'Show this help') { puts opts; exit 0 }
    end

    args = parser.parse(argv)
    @backend = @options[:backend]
    raise Error, "Backend must be one of: #{BACKENDS.join(', ')}." unless BACKENDS.include?(@backend)

    @config = BACKEND_CONFIG.fetch(@backend)
    @model = @options[:model] || @config[:default_model]
    raise Error, "Model for #{@backend} must be one of: #{@config[:models].join(', ')}." unless @config[:models].include?(@model)

    unless @config[:thinking_levels].include?(@options[:thinking])
      raise Error, "Thinking level for #{@backend} must be one of: #{@config[:thinking_levels].join(', ')}."
    end

    @nono_profile = @options[:nono_profile] || @config[:default_nono_profile]
    unless @nono_profile.match?(/\A[A-Za-z0-9]+(?:-[A-Za-z0-9]+)*\z/)
      raise Error, 'Invalid Nono profile name.'
    end

    target_count = args.size + (@options[:snapshot] ? 1 : 0)
    if @options[:adhoc]
      raise Error, 'Do not pass a snapshot path or hash together with --adhoc.' unless target_count.zero?
    else
      @target = (args + [@options[:snapshot]].compact).first
      unless target_count == 1 && !@target.empty?
        raise Error, "Specify one snapshot path/hash or --adhoc. Run #{File.basename($PROGRAM_NAME)} --help for usage."
      end
    end

    raise Error, 'Agent directory path must not be empty.' if @options[:agent_dir].empty?

    @tool_dirs = (ENV.fetch('PATH', '').split(File::PATH_SEPARATOR).select { |dir| dir.start_with?('/') } +
                  TOOL_PATH + SYSTEM_PATH).uniq
  end

  def run
    ephemeral_dir = nil
    begin
      if @options[:adhoc]
        ephemeral_dir, system_prompt_path, read_grants, bypass_grants = prepare_adhoc_session
        protected_dir = ephemeral_dir
      else
        snapshot_dir = resolve_snapshot
        system_prompt_path = File.join(snapshot_dir, 'corpus_prompt.md')
        manifest_path = File.join(snapshot_dir, 'manifest.json')
        require_regular_file(manifest_path)
        manifest = json_object(File.binread(manifest_path), 'Snapshot manifest')
        validate_manifest(manifest)
        verify_corpus(system_prompt_path, manifest)
        show_snapshot_summary(snapshot_dir, manifest)
        confirm_snapshot_if_needed(manifest)
        read_grants = [snapshot_dir]
        bypass_grants = []
        protected_dir = snapshot_dir
      end

      ext_path = resolve_local_transcript_ext
      read_grants << File.dirname(ext_path) if ext_path
      agent_dir = prepare_agent_dir(protected_dir)

      backend_env = run_backend_preflight
      # Re-verify snapshot integrity after network preflight.
      verify_corpus(system_prompt_path, manifest) unless @options[:adhoc]

      env = build_sanitized_env(agent_dir, backend_env)
      cmd = build_launch_command(agent_dir, system_prompt_path, ext_path, read_grants, bypass_grants)

      if @options[:dry_run]
        puts "Launch environment keys: #{env.keys.sort.join(', ')}"
        puts "Dry run (not started): #{cmd.shelljoin}"
        return
      end

      $stdout.flush
      raise Error, 'Sandboxed Pi did not exit successfully.' unless system(env, *cmd, unsetenv_others: true)
    ensure
      FileUtils.rm_rf(ephemeral_dir) if ephemeral_dir && File.exist?(ephemeral_dir)
    end
  end

  private

  def resolve_local_transcript_ext
    return nil unless @options[:enable_local_transcript]

    path = File.expand_path(@options[:local_transcript_ext])
    require_regular_file(path)
    File.realpath(path)
  end

  def prepare_adhoc_session
    require_regular_file(ADHOC_INSTRUCTIONS_PATH)
    instructions = sanitize_utf8(File.binread(ADHOC_INSTRUCTIONS_PATH)).strip
    raise Error, 'Ad-hoc system instructions prompt is empty.' if instructions.empty?

    global_context = load_optional_global_context_unredacted
    sections = ["<instructions>\n#{xml_escape(instructions)}\n</instructions>"]
    sections << "<personal_context>\n#{xml_escape(global_context)}\n</personal_context>" if global_context
    prompt_body = sections.join("\n\n") + "\n"

    ephemeral_dir = Dir.mktmpdir('journal-adhoc-')
    File.chmod(0o700, ephemeral_dir)
    prompt_path = File.join(ephemeral_dir, 'system_prompt.md')
    File.open(prompt_path, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |f| f.write(prompt_body) }

    read_grants = [File.realpath(ephemeral_dir)]
    bypass_grants = []

    voice_notes = File.expand_path(@options[:voice_notes_root])
    if File.directory?(voice_notes)
      real_vn = File.realpath(voice_notes)
      bypass_grants << real_vn
      read_grants << real_vn
    end

    cwd = File.realpath(Dir.pwd)
    read_grants << cwd unless denied_sensitive_path?(cwd)

    puts "Mode: adhoc | Backend: #{@backend} | Model: #{@model}"
    puts "global_context_included: #{!global_context.nil?} (unredacted)"
    puts "Read-only directories: #{read_grants.reject { |d| d == File.realpath(ephemeral_dir) }.join(', ')}"
    [File.realpath(ephemeral_dir), File.realpath(prompt_path), read_grants.uniq, bypass_grants.uniq]
  end

  def load_optional_global_context_unredacted
    path = File.expand_path(@options[:global_context_path])
    begin
      File.lstat(path)
    rescue Errno::ENOENT
      return nil
    end
    require_regular_file(path)
    raw = File.binread(path)
    raw.force_encoding(Encoding::UTF_8)
    raise Error, 'Global context must be valid UTF-8 text.' unless raw.valid_encoding? && !raw.include?("\u0000")

    text = raw.delete_prefix("\uFEFF").strip
    text.empty? ? nil : text
  end

  def denied_sensitive_path?(path)
    denied = [
      File.join(@home, '.aws'),
      File.join(@home, '.ssh'),
      File.join(@home, 'Library/Application Support/VoiceNotesPipeline')
    ].map do |p|
      begin
        resolve_new_path(p)
      rescue SystemCallError
        File.expand_path(p)
      end
    end
    denied.any? { |root| path == root || path.start_with?(File.join(root, '')) }
  end

  def sanitize_utf8(value)
    text = value.to_s.dup
    text.force_encoding(Encoding::UTF_8)
    text.scrub('').delete("\u0000")
  end

  def xml_escape(text)
    text.gsub(/[&<>]/, XML_ENTITIES)
  end

  def resolve_snapshot
    if @target.match?(/\A[0-9a-fA-F]{1,64}\z/)
      @hash_prefix = @target.downcase
      root = File.expand_path(@options[:snapshot_root])
      candidates = Dir.children(root).select do |name|
        name.match?(/\A[0-9a-f]{1,64}\z/) &&
          (name.start_with?(@hash_prefix) || @hash_prefix.start_with?(name)) &&
          File.directory?(File.join(root, name))
      end
      chosen = if candidates.include?(@hash_prefix)
                 @hash_prefix
               elsif candidates.size == 1
                 candidates.first
               else
                 raise Error, "Snapshot hash prefix matched #{candidates.size} directories under #{root.inspect}."
               end
      dir = File.join(root, chosen)
    else
      dir = File.expand_path(@target)
    end
    raise Error, "Snapshot is not a directory: #{dir.inspect}" unless File.directory?(dir)

    File.realpath(dir)
  end

  def require_regular_file(path)
    unless File.lstat(path).file? && File.readable?(path)
      raise Error, "Expected a readable regular file (not a symlink): #{path.inspect}"
    end
  rescue Errno::ENOENT
    raise Error, "Missing required file: #{path.inspect}"
  end

  def json_object(text, label)
    result = JSON.parse(text)
    raise Error, "#{label} must be a JSON object." unless result.is_a?(Hash)

    result
  rescue JSON::ParserError
    # Parser exceptions can include raw response payloads, including credentials.
    raise Error, "#{label} returned invalid JSON."
  end

  def parse_date(value)
    return unless value.is_a?(String) && value.match?(/\A\d{4}-\d{2}-\d{2}\z/)

    Date.iso8601(value, Date::GREGORIAN)
  rescue ArgumentError
    nil
  end

  def parse_timestamp(value)
    return unless value.is_a?(String) && value.match?(ISO_TIMESTAMP)

    DateTime.iso8601(value, Date::GREGORIAN).to_time.utc
  rescue ArgumentError
    nil
  end

  def validate_manifest(m)
    unless m.keys.sort == MANIFEST_KEYS.sort && m['schema_version'].eql?(1)
      raise Error, 'Snapshot manifest must have the exact version 1 schema.'
    end
    start_date = parse_date(m['start_date'])
    end_date = parse_date(m['end_date'])
    unless parse_timestamp(m['created_at']) && start_date && end_date && start_date <= end_date
      raise Error, 'Snapshot manifest dates or date range are invalid.'
    end
    counts = m['counts']
    unless TYPES.include?(m['recording_type']) && counts.is_a?(Hash) && counts.keys.sort == %w[discussions journals] &&
           counts.values.all? { |n| n.is_a?(Integer) && n >= 0 } &&
           (m['recording_type'] != 'journals' || counts['discussions'].zero?) &&
           (m['recording_type'] != 'discussions' || counts['journals'].zero?)
      raise Error, 'Snapshot manifest recording type or counts are invalid.'
    end
    unless m['omissions'].is_a?(Array) && [true, false].include?(m['global_context_included']) &&
           %w[redactions_applied estimated_tokens].all? { |key| m[key].is_a?(Integer) && m[key] >= 0 }
      raise Error, 'Snapshot manifest omissions, global context, redactions, or token estimate are invalid.'
    end
    unless m['corpus_sha256'].is_a?(String) && m['corpus_sha256'].match?(/\A[0-9a-f]{64}\z/)
      raise Error, 'Snapshot manifest corpus_sha256 is invalid.'
    end
  end

  def verify_corpus(path, manifest)
    require_regular_file(path)
    digest = Digest::SHA256.file(path).hexdigest
    raise Error, 'Corpus SHA-256 mismatch; rebuild the snapshot.' unless digest == manifest['corpus_sha256']
    raise Error, 'Hash prefix does not match the verified corpus.' if @hash_prefix && !digest.start_with?(@hash_prefix)
  end

  def show_snapshot_summary(dir, m)
    puts "Backend: #{@backend} | Model: #{@model}"
    puts "Snapshot: #{dir.inspect}"
    puts "Dates: #{m['start_date']} to #{m['end_date']} | Recording type: #{m['recording_type']}"
    puts "Counts: #{m['counts']['journals']} journals, #{m['counts']['discussions']} discussions | Omissions: #{m['omissions'].size}"
    puts "global_context_included: #{m['global_context_included']} | redactions_applied: #{m['redactions_applied']} | estimated_tokens: #{m['estimated_tokens']}"
  end

  def confirm_snapshot_if_needed(manifest)
    reasons = []
    reasons << 'discussions or global context' if manifest['recording_type'] != 'journals' || manifest['global_context_included']

    if @backend == 'grok'
      tokens = manifest['estimated_tokens']
      if tokens > GROK_HARD_TOKEN_LIMIT
        raise Error, "Snapshot estimated_tokens (#{tokens}) exceeds Grok 4.7's 500,000-token context limit. Narrow the date range and rebuild."
      elsif tokens > GROK_SAFE_TOKEN_CEILING
        warn "Warning: estimated_tokens (#{tokens}) exceeds Grok 4.7's recommended 420,000-token ceiling (500K context limit)."
        reasons << "estimated tokens (#{tokens}) above 420K safe ceiling"
      end
    end

    return if reasons.empty?

    raise Error, "Confirmation required (#{reasons.join('; ')}); run in an interactive terminal." unless $stdin.tty?

    print "Snapshot requires confirmation (#{reasons.join('; ')}). Type yes to proceed: "
    $stdout.flush
    raise Error, 'Snapshot not confirmed.' unless $stdin.gets.to_s.strip == 'yes'
  end

  def resolve_new_path(path)
    File.realpath(path)
  rescue Errno::ENOENT
    raise if File.symlink?(path)

    File.join(resolve_new_path(File.dirname(path)), File.basename(path))
  end

  def prepare_agent_dir(protected_dir)
    dir = resolve_new_path(File.expand_path(@options[:agent_dir]))
    if dir == protected_dir || dir.start_with?(File.join(protected_dir, '')) || protected_dir.start_with?(File.join(dir, ''))
      raise Error, 'Pi agent directory and read-only prompt directory must not overlap.'
    end
    FileUtils.mkdir_p(dir, mode: 0o700)
    raise Error, 'Pi agent directory must be owned by the current user.' unless File.stat(dir).uid == Process.euid

    overrides = File.join(dir, 'models.json')
    raise Error, 'Use a dedicated Pi agent directory without model overrides.' if File.exist?(overrides) || File.symlink?(overrides)

    auth = File.join(dir, 'auth.json')
    if File.exist?(auth) || File.symlink?(auth)
      require_regular_file(auth)
      unless json_object(File.binread(auth), 'Pi auth.json').empty?
        raise Error, 'Use a dedicated Pi agent directory without saved credentials.'
      end
    end
    File.chmod(0o700, dir)
    path = File.join(dir, 'settings.json')
    begin
      File.open(path, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |file| file.write(File.binread(SETTINGS_TEMPLATE)) }
    rescue Errno::EEXIST
      # Verify existing settings without replacing them.
    end
    require_regular_file(path)
    config = json_object(File.binread(path), 'Pi settings.json')
    unless config['compaction'].is_a?(Hash) && config['compaction']['enabled'] == false
      raise Error, 'Pi settings.json must set compaction.enabled to false.'
    end
    unless config.key?('quietStartup')
      config['quietStartup'] = true
      tmp_path = File.join(dir, ".settings.json.#{Process.pid}.tmp")
      begin
        File.open(tmp_path, File::WRONLY | File::CREAT | File::EXCL, 0o600) do |file|
          file.write("#{JSON.pretty_generate(config)}\n")
          file.flush
          file.fsync
        end
        File.rename(tmp_path, path)
      ensure
        File.unlink(tmp_path) if File.exist?(tmp_path)
      end
    end
    File.chmod(0o600, path)
    dir
  end

  def run_backend_preflight
    case @backend
    when 'grok' then grok_preflight
    when 'bedrock' then bedrock_preflight_and_credentials
    else raise Error, "Unsupported backend: #{@backend}"
    end
  end

  def grok_preflight
    api_key = fetch_xai_keychain_secret
    verify_xai_zdr!(api_key)
    puts "xAI (#{XAI_API_HOST}): x-zero-data-retention verified."
    { 'XAI_API_KEY' => api_key }
  end

  def fetch_xai_keychain_secret
    account = ENV['USER'].to_s
    account = Etc.getpwuid(Process.euid).name if account.empty?
    env = runtime_env('security')
    output, _stderr, status = Open3.capture3(
      env, 'security', 'find-generic-password', '-a', account, '-s', XAI_KEYCHAIN_SERVICE, '-w',
      unsetenv_others: true
    )
    key = output.sub(/\r?\n\z/, '')
    if !status.success? || key.empty? || key.match?(/[[:cntrl:]]/)
      raise Error, "Could not read #{XAI_KEYCHAIN_SERVICE} from macOS Keychain for account #{account}. Enroll it with: security add-generic-password -U -a \"$USER\" -s #{XAI_KEYCHAIN_SERVICE} -w"
    end
    key
  rescue Errno::ENOENT
    raise Error, 'macOS security CLI not found on PATH.'
  end

  def verify_xai_zdr!(api_key)
    # Try zero-cost GET /v1/models first; if HTTP 200 without ZDR header, fall through to minimal synthetic POST /v1/responses.
    models_res = xai_request(:get, '/v1/models', api_key)
    if models_res.code == '200' && zdr_header_truthy?(models_res['x-zero-data-retention'])
      return
    end
    raise Error, "xAI ZDR preflight failed (GET /v1/models returned HTTP #{models_res.code})." unless models_res.code == '200'

    payload = JSON.generate(
      model: @model,
      store: false,
      reasoning: { effort: 'low' },
      max_output_tokens: 1,
      input: [{ role: 'user', content: 'OK' }]
    )
    probe_res = xai_request(:post, '/v1/responses', api_key, payload)
    unless probe_res.code == '200'
      raise Error, "xAI ZDR preflight probe failed (POST /v1/responses returned HTTP #{probe_res.code})."
    end
    unless zdr_header_truthy?(probe_res['x-zero-data-retention'])
      raise Error, 'xAI ZDR preflight failed: x-zero-data-retention header was missing or falsy.'
    end
  end

  def xai_request(method, path, api_key, body = nil)
    http = Net::HTTP.new(XAI_API_HOST, 443)
    http.use_ssl = true
    http.verify_mode = OpenSSL::SSL::VERIFY_PEER
    http.min_version = OpenSSL::SSL::TLS1_3_VERSION if http.respond_to?(:min_version=) && defined?(OpenSSL::SSL::TLS1_3_VERSION)
    http.open_timeout = 10
    http.read_timeout = 20

    req = case method
          when :get then Net::HTTP::Get.new(path)
          when :post then Net::HTTP::Post.new(path)
          else raise Error, "Unsupported HTTP method: #{method}"
          end
    req['Authorization'] = "Bearer #{api_key}"
    if body
      req['Content-Type'] = 'application/json'
      req.body = body
    end
    http.request(req)
  rescue StandardError => e
    raise Error, "xAI ZDR preflight request error (#{e.class})."
  end

  def zdr_header_truthy?(value)
    value.is_a?(String) && value.strip.match?(/\A(?:true|1)\z/i)
  end

  def bedrock_preflight_and_credentials
    credential_cache_preflight
    bedrock_preflight
    credentials, expires_at = export_bedrock_credentials
    show_expiration(expires_at)
    credentials.merge('AWS_REGION' => BEDROCK_REGION)
  end

  def runtime_env(*commands)
    exec_dirs = commands.map do |command|
      @tool_dirs.find { |dir| File.executable?(File.join(dir, command)) && File.file?(File.join(dir, command)) }
    end.compact
    {
      'PATH' => (exec_dirs + SYSTEM_PATH).uniq.join(File::PATH_SEPARATOR),
      'HOME' => @home,
      'TERM' => ENV.fetch('TERM', 'dumb')
    }
  end

  def build_sanitized_env(agent_dir, backend_env)
    editor_cmds = %w[EDITOR VISUAL].map { |k| editor_command(ENV[k]) }.compact
    env = runtime_env('nono', 'pi', 'node', *editor_cmds).merge(backend_env).merge(
      'PI_CODING_AGENT_DIR' => agent_dir,
      'PI_TELEMETRY' => '0',
      'PI_OFFLINE' => '1'
    )
    %w[TMPDIR EDITOR VISUAL].each do |key|
      val = ENV[key].to_s
      env[key] = val unless val.empty?
    end
    env
  end

  def editor_command(value)
    str = value.to_s.strip
    return nil if str.empty?

    cmd = Shellwords.split(str).first
    return nil if cmd.nil? || cmd.empty? || cmd.include?('/')

    cmd
  rescue ArgumentError
    nil
  end

  def build_launch_command(agent_dir, system_prompt_path, ext_path, read_grants, bypass_grants)
    cmd = ['nono', 'run', '--profile', @nono_profile]
    bypass_grants.each { |path| cmd.push('--bypass-protection', path) }
    read_grants.each { |path| cmd.push('--read', path) }
    cmd.push('--allow', agent_dir, '--',
             'pi', '--provider', @config[:provider], '--model', @model,
             '--models', "#{@config[:provider]}/#{@model}",
             '--thinking', @options[:thinking],
             '--system-prompt', system_prompt_path,
             '--no-session', '--no-tools', '--no-extensions')
    cmd.push('-e', ext_path) if ext_path
    cmd.push('--no-mcp', '--no-skills', '--no-context-files', '--no-prompt-templates', '--no-approve', '--offline')
    cmd
  end

  def aws_capture(*args)
    env = runtime_env('aws').merge('AWS_PAGER' => '', 'AWS_CLI_AUTO_PROMPT' => 'off', 'AWS_EC2_METADATA_DISABLED' => 'true')
    output, _stderr, status = Open3.capture3(env, 'aws', *args, unsetenv_others: true)
    [output, status.success?]
  rescue Errno::ENOENT
    raise Error, 'AWS CLI not found on PATH.'
  end

  def aws_json(label, *args)
    output, success = aws_capture(*args)
    raise Error, "#{label} failed (AWS CLI output withheld)." unless success

    json_object(output, label)
  end

  def credential_cache_preflight
    version, success = aws_capture('--version')
    match = version.match(/\Aaws-cli\/(2)\.(\d+)\.(\d+)\b/)
    unless success && match && (match.captures.map(&:to_i) <=> MIN_AWS_CLI) >= 0
      raise Error, "AWS CLI v2 #{MIN_AWS_CLI.join('.')} or newer is required for in-memory role credential caching."
    end
    cache, success = aws_capture('configure', 'get', 'credential_cache', '--profile', 'journal-inference')
    unless success && cache.strip == 'memory'
      raise Error, 'Set credential_cache = memory under [profile journal-inference] in ~/.aws/config before launch.'
    end
  end

  def bedrock_preflight
    args = ['--profile', 'journal-developer', '--region', BEDROCK_REGION, '--output', 'json']
    retention = aws_json('Bedrock account retention check', 'bedrock', 'get-account-data-retention', *args)
    raise Error, 'Bedrock account retention mode must be none.' unless retention['mode'] == 'none'

    # AWS CLI v2 prints empty stdout on exit 0 when GetModelInvocationLoggingConfiguration returns {}.
    log_output, success = aws_capture('bedrock', 'get-model-invocation-logging-configuration', *args)
    raise Error, 'Bedrock invocation logging check failed (AWS CLI output withheld).' unless success

    response = log_output.strip.empty? ? {} : json_object(log_output, 'Bedrock invocation logging check')
    config = response['loggingConfig']
    unless (response.keys - ['loggingConfig']).empty? && logging_disabled?(config)
      raise Error, 'Bedrock invocation logging is enabled or its configuration was unexpected.'
    end
    puts "Bedrock (#{BEDROCK_REGION}): retention mode none; invocation logging disabled."
  end

  def logging_disabled?(config)
    config.nil? || (config.is_a?(Hash) && config.all? do |key, value|
      case key
      when 's3Config', 'cloudWatchConfig' then value.nil? || value == {}
      when *DELIVERY_FLAGS then value == false
      else false
      end
    end)
  end

  def export_bedrock_credentials
    response = aws_json('journal-inference credential export', 'configure', 'export-credentials',
                        '--profile', 'journal-inference', '--format', 'process')
    env = CREDENTIAL_KEYS.each_with_object({}) do |(key, variable), credentials|
      value = response[key]
      unless value.is_a?(String) && !value.strip.empty? && !value.match?(/[[:cntrl:]]/)
        raise Error, "journal-inference credential export is missing a valid #{key}."
      end
      credentials[variable] = value
    end
    expiration = parse_timestamp(response['Expiration'])
    raise Error, 'journal-inference credential export is missing a valid ISO-8601 Expiration.' unless expiration
    raise Error, 'journal-inference credentials are expired.' unless expiration > Time.now.utc

    [env, expiration]
  end

  def show_expiration(expiration)
    remaining = expiration - Time.now.utc
    raise Error, 'journal-inference credentials are expired.' unless remaining.positive?

    minutes, seconds = remaining.floor.divmod(60)
    puts "Credentials expire at #{expiration.iso8601} UTC / #{expiration.getlocal.iso8601} local (#{minutes}m #{seconds}s remaining)."
    puts 'On expiry, exit Pi and re-run this launcher for the same snapshot; the conversation will not be resumed.'
    puts 'If developer login has expired, run aws login --profile journal-developer in your normal terminal first.'
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    JournalAnalysisLauncher.new(ARGV).run
  rescue JournalAnalysisLauncher::Error, OptionParser::ParseError, SystemCallError => e
    warn "Launch aborted: #{e.message}"
    exit 1
  rescue Interrupt
    warn 'Launch interrupted.'
    exit 130
  end
end
