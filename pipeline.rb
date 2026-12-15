# frozen_string_literal: true

# Voice Notes Pipeline - Automated transcription, summarization & theme extraction
# Ruby owns all logic, including protected-path I/O (when launched from the signed app).

require 'json'
require 'net/http'
require 'uri'
require 'fileutils'
require 'optparse'
require 'open3'
require 'securerandom'
require 'digest'
require 'tempfile'
require 'tmpdir'

# LaunchAgents often run with LANG/LC_* unset, which can make Ruby default to
# US-ASCII and then explode on UTF-8 content (e.g., index.md with smart quotes).
Encoding.default_external = Encoding::UTF_8
Encoding.default_internal = Encoding::UTF_8
STDOUT.set_encoding(Encoding::UTF_8)
STDERR.set_encoding(Encoding::UTF_8)

#######################################
# CONFIGURATION
#######################################

# Protected locations (require TCC permissions)
VOICE_MEMOS_DIR = File.expand_path('~/Library/Group Containers/group.com.apple.VoiceMemos.shared/Recordings')
ICLOUD_OUTPUT_DIR = File.expand_path('~/Library/Mobile Documents/com~apple~CloudDocs/VoiceNotes')

# New output subroots (journals vs discussions)
JOURNALS_ROOT = File.join(ICLOUD_OUTPUT_DIR, 'journals')
DISCUSSIONS_ROOT = File.join(ICLOUD_OUTPUT_DIR, 'discussions')
JOURNALS_INDEX_FILE = File.join(JOURNALS_ROOT, 'index.md')

# Folder UUID routing (Voice Memos folder UUIDs from CloudRecordings.db)
# Only recordings explicitly in one of these folders are processed.
#
# Configure as comma-separated UUID lists via LaunchAgent EnvironmentVariables.
JOURNAL_FOLDER_UUIDS = ENV.fetch('JOURNAL_FOLDER_UUIDS', '').split(',').map(&:strip).reject(&:empty?)
DISCUSSION_FOLDER_UUIDS = ENV.fetch('DISCUSSION_FOLDER_UUIDS', '').split(',').map(&:strip).reject(&:empty?)

# CloudRecordings database path (for folder UUID lookup)
CLOUD_RECORDINGS_DB = File.expand_path('~/Library/Group Containers/group.com.apple.VoiceMemos.shared/Recordings/CloudRecordings.db')

# Recording kinds
module RecordingKind
  JOURNAL = :journal
  DISCUSSION = :discussion
end

# Voice Memos may store Spatial Audio recordings as QuickTime Audio (.qta).
RECORDING_GLOB = '*.{m4a,qta}'

# Local unprivileged workspace (logs/state/tmp/inbox)
WORKSPACE_DIR = File.expand_path('~/Library/Application Support/VoiceNotesPipeline')
INBOX_DIR     = File.join(WORKSPACE_DIR, 'inbox')
TMP_DIR       = File.join(WORKSPACE_DIR, 'tmp')
STATE_DIR     = File.join(WORKSPACE_DIR, 'state')
LOGS_DIR      = File.join(WORKSPACE_DIR, 'logs')
LOCKFILE      = File.join(STATE_DIR, 'lockfile')
PIPELINE_LOG  = File.join(LOGS_DIR, 'pipeline.log')
ERRORS_LOG    = File.join(LOGS_DIR, 'errors.log')

# Script directory (for prompts)
SCRIPT_DIR = File.dirname(File.realpath(__FILE__))
SUMMARY_PROMPT_FILE = File.join(SCRIPT_DIR, 'prompts', 'summary_system.txt')
THEMES_PROMPT_FILE  = File.join(SCRIPT_DIR, 'prompts', 'themes_system.txt')
DISCUSSION_SUMMARY_PROMPT_FILE = File.join(SCRIPT_DIR, 'prompts', 'discussion_summary_system.txt')

# Optional, private "global context" that is prepended to system prompts.
# This file lives OUTSIDE the repo for privacy (so it is never committed).
GLOBAL_CONTEXT_FILE = File.join(WORKSPACE_DIR, 'global_context.txt')

# Tools
FFMPEG      = '/opt/homebrew/bin/ffmpeg'
FFPROBE     = '/opt/homebrew/bin/ffprobe'
CAFFEINATE  = '/usr/bin/caffeinate'

# MacWhisper CLI transcription
MACWHISPER_CLI = ENV.fetch('MACWHISPER_CLI', '/usr/local/bin/mw')
# Per-kind model overrides take precedence over the shared override.
# Set an override explicitly to an empty string to use MacWhisper's active model.
MACWHISPER_MODEL = ENV['MACWHISPER_MODEL']
MACWHISPER_JOURNAL_MODEL = ENV.fetch('MACWHISPER_JOURNAL_MODEL', MACWHISPER_MODEL || 'cohere-local:cohere-transcribe-2.0-Q8_0').strip
MACWHISPER_DISCUSSION_MODEL = ENV.fetch('MACWHISPER_DISCUSSION_MODEL', MACWHISPER_MODEL || 'parakeet-pro:nvidia_parakeet-v3').strip

# llama.cpp server (OpenAI-compatible API). It is started lazily on the first
# LLM request, reused for the rest of that pipeline run, and stopped on exit.
LLAMA_SERVER_BIN = ENV.fetch('LLAMA_SERVER_BIN', '/opt/homebrew/bin/llama-server').strip
LLAMA_SERVER_HF_MODEL = ENV.fetch('LLAMA_SERVER_HF_MODEL', 'unsloth/gemma-4-31B-it-GGUF:UD-Q5_K_XL').strip
LLAMA_SERVER_MODEL_PATH = ENV.fetch('LLAMA_SERVER_MODEL_PATH', '').strip.then { |path| path.empty? ? nil : File.expand_path(path) }
LLAMA_SERVER_HOST = '127.0.0.1'
LLAMA_SERVER_PORT = Integer(ENV.fetch('LLAMA_SERVER_PORT', '9931'), 10)
LLAMA_SERVER_START_TIMEOUT = Integer(ENV.fetch('LLAMA_SERVER_START_TIMEOUT', '1800'), 10)
LLAMA_SERVER_CTX_SIZE = Integer(ENV.fetch('LLAMA_SERVER_CTX_SIZE', '24576'), 10)
LLAMA_SERVER_BATCH_SIZE = Integer(ENV.fetch('LLAMA_SERVER_BATCH_SIZE', '256'), 10)
LLAMA_SERVER_UBATCH_SIZE = Integer(ENV.fetch('LLAMA_SERVER_UBATCH_SIZE', '128'), 10)
# Avoid retaining old transcripts' KV snapshots in host RAM (upstream limit: 8 GiB).
# This is separate from prefix reuse in the active slot, which stays enabled.
LLAMA_SERVER_CACHE_RAM = Integer(ENV.fetch('LLAMA_SERVER_CACHE_RAM', '0'), 10)
LLAMA_SERVER_REASONING = ENV.fetch('LLAMA_SERVER_REASONING', 'auto').strip
LLAMA_SERVER_STDOUT_LOG = File.join(LOGS_DIR, 'llama-server.stdout.log')
LLAMA_SERVER_STDERR_LOG = File.join(LOGS_DIR, 'llama-server.stderr.log')
LLM_MODEL = ENV.fetch('LLM_MODEL', 'gemma-4-31b-it').strip
LLM_API_URL = "http://#{LLAMA_SERVER_HOST}:#{LLAMA_SERVER_PORT}/v1/chat/completions"
LLAMA_SERVER_HEALTH_URL = "http://#{LLAMA_SERVER_HOST}:#{LLAMA_SERVER_PORT}/health"

#######################################
# LOGGING
#######################################

def log(msg)
  FileUtils.mkdir_p(LOGS_DIR)
  timestamp = Time.now.strftime('%Y-%m-%d %H:%M:%S')
  formatted = "[#{timestamp}] #{msg}"
  warn formatted
  File.open(PIPELINE_LOG, 'a') { |f| f.puts(formatted) }
end

def log_error(msg)
  FileUtils.mkdir_p(LOGS_DIR)
  timestamp = Time.now.strftime('%Y-%m-%d %H:%M:%S')
  formatted = "[#{timestamp}] ERROR: #{msg}"
  warn formatted
  File.open(PIPELINE_LOG, 'a') { |f| f.puts(formatted) }
  File.open(ERRORS_LOG, 'a') { |f| f.puts(formatted) }
end

#######################################
# INITIALIZATION
#######################################

def init_directories
  [WORKSPACE_DIR, INBOX_DIR, TMP_DIR, STATE_DIR, LOGS_DIR].each do |dir|
    FileUtils.mkdir_p(dir)
  end
  FileUtils.mkdir_p(ICLOUD_OUTPUT_DIR)
  FileUtils.mkdir_p(JOURNALS_ROOT)
  FileUtils.mkdir_p(DISCUSSIONS_ROOT)
end

#######################################
# CLI OPTIONS
#######################################

def parse_cli_options(argv)
  options = {}

  parser = OptionParser.new do |opts|
    opts.banner = 'Usage: ruby pipeline.rb [options]'

    opts.on('-h', '--help', 'Show help') do
      puts opts
      exit 0
    end
  end

  begin
    parser.parse!(argv)
  rescue OptionParser::ParseError => e
    warn e.message
    warn parser
    exit 1
  end

  options
end

#######################################
# LOCKING
#######################################

def acquire_lock
  if File.exist?(LOCKFILE)
    pid = File.read(LOCKFILE).strip.to_i
    begin
      Process.kill(0, pid)
      log_error("Pipeline already running (PID: #{pid})")
      exit 1
    rescue Errno::ESRCH
      log('Stale lockfile found, removing')
      File.delete(LOCKFILE)
    end
  end
  File.write(LOCKFILE, Process.pid.to_s)
  log("Lock acquired (PID: #{Process.pid})")
end

def release_lock
  FileUtils.rm_f(LOCKFILE)
  log('Lock released')
end

def setup_signal_handlers
  %w[INT TERM].each do |sig|
    Signal.trap(sig) do
      release_lock
      log('Pipeline interrupted, cleaned up')
      exit 1
    end
  end
end

#######################################
# POWER MANAGEMENT
#######################################

def prevent_system_sleep
  unless File.executable?(CAFFEINATE)
    log("caffeinate not found at #{CAFFEINATE}; continuing without sleep prevention")
    return nil
  end

  pid = Process.spawn(CAFFEINATE, '-ims', '-w', Process.pid.to_s, out: File::NULL, err: File::NULL)
  Process.detach(pid)
  log("caffeinate started (PID: #{pid})")
  nil
rescue StandardError => e
  log_error("Failed to start caffeinate: #{e.class}: #{e.message}")
  nil
end

#######################################
# UTILITY FUNCTIONS
#######################################

# Extract date from Voice Memo filename
# Format: "20260125 120414-4525A250.m4a" → "2026-01-25"
def extract_date_from_filename(filename)
  basename = File.basename(filename, '.*')
  date_part = basename[0, 8]

  if date_part =~ /^\d{8}$/
    "#{date_part[0, 4]}-#{date_part[4, 2]}-#{date_part[6, 2]}"
  else
    log_error("Cannot parse date from filename: #{filename}")
    nil
  end
end

# Extract time from Voice Memo filename
# Format: "20260203 122433-260D80A4.m4a" → "122433" (HHMMSS, 24h)
def extract_time_from_filename(filename)
  basename = File.basename(filename, '.*')

  # Some Voice Memos filenames have no trailing -UUID (e.g., "YYYYMMDD HHMMSS.m4a").
  # Accept both:
  #   "20260203 122433-260D80A4.m4a"
  #   "20260217 201302.m4a"
  if basename =~ /\A\d{8}\s+(\d{6})(?:-[A-Za-z0-9]+)?\z/
    $1
  else
    log_error("Cannot parse time from filename: #{filename}")
    nil
  end
end

# Extract UUID from Voice Memo filename
# Format: "20260125 120414-4525A250.m4a" → "4525A250"
def extract_uuid_from_filename(filename)
  basename = File.basename(filename, '.*')

  if basename =~ /-([A-Za-z0-9]+)$/
    $1
  else
    # UUID suffix is optional in some exports/renames. Derive a stable fallback so
    # downstream paths remain deterministic across reruns.
    Digest::SHA1.hexdigest(basename)[0, 8].upcase
  end
end

def format_time_for_dir(time_str)
  # time_str is "HHMMSS" (24h). Turn it into something readable and sortable.
  # Example: "122433" -> "12h24"
  return nil unless time_str.is_a?(String) && time_str.match?(/\A\d{6}\z/)

  hh = time_str[0, 2]
  mm = time_str[2, 2]
  "#{hh}h#{mm}"
end

def recording_dir_for(date_dir, uuid, time_str)
  time_prefix = format_time_for_dir(time_str) || time_str
  File.join(date_dir, 'recordings', "#{time_prefix}-#{uuid}")
end

#######################################
# PATH HELPERS (JOURNALS vs DISCUSSIONS)
#######################################

# Get the date directory for a journal recording
def journal_date_dir(date_str)
  File.join(JOURNALS_ROOT, date_str)
end

# Get the recording directory for a journal
def journal_recording_dir(date_str, uuid, time_str)
  recording_dir_for(journal_date_dir(date_str), uuid, time_str)
end

# Get the directory for a discussion recording
# Discussions use a flat structure: discussions/YYYY-MM-DD/<time>-<uuid>/
def discussion_dir_for(date_str, uuid, time_str)
  time_prefix = format_time_for_dir(time_str) || time_str
  File.join(DISCUSSIONS_ROOT, date_str, "#{time_prefix}-#{uuid}")
end

# Get the output directory for a recording based on its kind
def output_dir_for_recording(kind, date_str, uuid, time_str)
  case kind
  when RecordingKind::JOURNAL
    journal_recording_dir(date_str, uuid, time_str)
  when RecordingKind::DISCUSSION
    discussion_dir_for(date_str, uuid, time_str)
  else
    raise ArgumentError, "Unknown recording kind: #{kind.inspect}"
  end
end

#######################################
# RECORDING KIND CLASSIFICATION
#######################################

# Escape a string for safe single-quoted SQLite interpolation
def sqlite_escape(s)
  s.to_s.gsub("'", "''")
end

# Look up folder UUID for a recording from CloudRecordings.db
# Returns { folder_uuid: String, folder_label: String|nil } or nil on failure
def lookup_recording_folder(filename)
  return nil unless File.exist?(CLOUD_RECORDINGS_DB)
  return nil unless File.readable?(CLOUD_RECORDINGS_DB)

  basename = File.basename(filename, '.*')
  uuid = extract_uuid_from_filename(filename)
  return nil if uuid.nil?

  # Single query that matches either by path substring (best) or by ZUNIQUEID (fallback)
  query = <<~SQL
    SELECT
      f.ZUUID AS folder_uuid,
      r.ZCUSTOMLABEL AS recording_label
    FROM ZCLOUDRECORDING r
    LEFT JOIN ZFOLDER f ON f.Z_PK = r.ZFOLDER
    WHERE
      (r.ZPATH LIKE '%#{sqlite_escape(basename)}%' OR r.ZUNIQUEID = '#{sqlite_escape(uuid)}')
      AND r.ZEVICTIONDATE IS NULL
    ORDER BY (r.ZPATH LIKE '%#{sqlite_escape(basename)}%') DESC
    LIMIT 1;
  SQL

  begin
    # Use system sqlite3, output as CSV for easy parsing. Capture stderr to avoid launchd log spam.
    cmd = ['sqlite3', '-csv', '-readonly', CLOUD_RECORDINGS_DB, query]
    stdout, stderr, status = Open3.capture3(*cmd)
    return nil unless status.success?

    line = stdout.strip
    return nil if line.empty?

    parts = line.split(',').map { |p| p.gsub(/\A"|"\z/, '') }
    folder_uuid = parts[0].to_s
    recording_label = parts[1]

    return nil if folder_uuid.empty?

    { folder_uuid: folder_uuid, folder_label: recording_label }
  rescue StandardError => e
    log_error("CloudRecordings lookup failed: #{e.class}: #{e.message}")
    nil
  end
end

# Classify a recording based on folder UUID.
# Returns :journal, :discussion, or nil (meaning: ignore / not explicitly routed).
def classify_recording(filename)
  # Memoize per-process-run to avoid duplicate DB lookups + logs across
  # copy_new_recordings + process_recordings.
  @recording_kind_cache ||= {}
  cache_key = File.basename(filename.to_s)
  return @recording_kind_cache[cache_key] if @recording_kind_cache.key?(cache_key)

  folder_info = lookup_recording_folder(filename)
  if folder_info.nil?
    @recording_kind_cache[cache_key] = nil
    return nil
  end

  folder_uuid = folder_info[:folder_uuid]

  if DISCUSSION_FOLDER_UUIDS.include?(folder_uuid)
    log("Classified as discussion (folder: #{folder_uuid}, label: #{folder_info[:folder_label].inspect}): #{File.basename(filename)}")
    @recording_kind_cache[cache_key] = RecordingKind::DISCUSSION
    return RecordingKind::DISCUSSION
  end

  if JOURNAL_FOLDER_UUIDS.include?(folder_uuid)
    @recording_kind_cache[cache_key] = RecordingKind::JOURNAL
    return RecordingKind::JOURNAL
  end

  @recording_kind_cache[cache_key] = nil
  nil
end

# Check if recording is already processed (basic check for a specific directory)
def processed?(date_dir, uuid, time_str)
  recording_dir = recording_dir_for(date_dir, uuid, time_str)
  File.exist?(File.join(recording_dir, 'transcript.txt')) &&
    File.exist?(File.join(recording_dir, 'audio.opus'))
end

# Check if recording is already processed in a specific output directory (no date_dir nesting)
def processed_in_dir?(output_dir)
  File.exist?(File.join(output_dir, 'transcript.txt')) &&
    File.exist?(File.join(output_dir, 'audio.opus'))
end

# Check if recording has been processed
def recording_already_processed?(kind, date_str, uuid, time_str)
  output_dir = output_dir_for_recording(kind, date_str, uuid, time_str)
  processed_in_dir?(output_dir)
end

def has_transcript?(date_dir, uuid, time_str)
  recording_dir = recording_dir_for(date_dir, uuid, time_str)
  File.exist?(File.join(recording_dir, 'transcript.txt'))
end

def has_audio?(date_dir, uuid, time_str)
  recording_dir = recording_dir_for(date_dir, uuid, time_str)
  File.exist?(File.join(recording_dir, 'audio.opus'))
end

#######################################
# TRANSCRIPTION (MacWhisper CLI)
#######################################

# Transcribe an audio file via the MacWhisper CLI (`mw transcribe`).
# The CLI auto-launches MacWhisper if needed and prints the transcript to stdout.
# Returns true on success, false on failure.
def transcribe_via_macwhisper(input_file, output_dir, is_discussion: false)
  unless File.executable?(MACWHISPER_CLI)
    log_error("MacWhisper CLI is not executable: #{MACWHISPER_CLI} — set MACWHISPER_CLI or install mw")
    return false
  end

  kind_label = is_discussion ? 'discussion' : 'journal'
  model = is_discussion ? MACWHISPER_DISCUSSION_MODEL : MACWHISPER_JOURNAL_MODEL
  cmd = [MACWHISPER_CLI, 'transcribe', is_discussion ? '--speakers' : '--no-speakers']
  cmd += ['--model', model] unless model.empty?
  cmd << input_file

  model_label = model.empty? ? 'active MacWhisper model' : model
  log("Transcribing #{kind_label} via MacWhisper CLI (#{model_label}): #{File.basename(input_file)}")

  stdout, stderr, status = Open3.capture3(*cmd)

  unless status.success?
    log_error("MacWhisper CLI failed for #{File.basename(input_file)} (exit=#{status&.exitstatus.inspect}): #{stderr.to_s.strip[0, 1000]}")
    return false
  end

  content = stdout.to_s.sub(/\A\xEF\xBB\xBF/, '')
  content = content.encode(Encoding::UTF_8, invalid: :replace, undef: :replace, replace: '')
  content = content.gsub("\r\n", "\n").gsub("\r", "\n").strip

  if content.empty?
    log_error("MacWhisper CLI returned an empty transcript for #{File.basename(input_file)}: #{stderr.to_s.strip[0, 1000]}")
    return false
  end

  dest = File.join(output_dir, 'transcript.txt')
  File.write(dest, content + "\n")

  log("Transcription complete: #{File.basename(input_file)} (#{File.size(dest)} bytes)")
  true
end

#######################################
# AUDIO PREPARATION AND ARCHIVAL
#######################################

def select_audio_stream(input_file)
  basename = File.basename(input_file)
  stdout, stderr, status = Open3.capture3(
    FFPROBE, '-v', 'error', '-select_streams', 'a',
    '-show_entries', 'stream=index,codec_name,codec_tag_string,channels:stream_disposition=default',
    '-of', 'json', input_file
  )
  unless status.success?
    log_error("Audio probe failed for #{basename}: #{stderr.strip}")
    return nil
  end

  streams = JSON.parse(stdout).fetch('streams', [])
  if streams.any? { |stream| stream['codec_tag_string'] == 'apac' || stream['codec_name'] == 'apple_apac' }
    # APAC and AAC are alternate versions of the same recording. Downmix the
    # stereo AAC fallback rather than decoding APAC or combining both tracks.
    streams = streams.select { |stream| stream['codec_name'] == 'aac' && stream['channels'] == 2 }
    if streams.empty?
      log_error("Spatial Audio recording has no stereo AAC fallback: #{basename}")
      return nil
    end
  end

  stream = streams.find { |s| s.dig('disposition', 'default') == 1 } || streams.first
  log_error("No audio stream found: #{basename}") if stream.nil?
  stream
rescue Errno::ENOENT, JSON::ParserError => e
  log_error("Audio probe failed for #{basename}: #{e.message}")
  nil
end

def run_ffmpeg(*args)
  system(FFMPEG, '-nostdin', '-hide_banner', '-loglevel', 'error', '-y', '-xerror',
         '-abort_on', 'empty_output', *args, out: File::NULL, err: [ERRORS_LOG, 'a'])
end

# Share one mono PCM copy between MacWhisper and the Opus encoder. Never modify
# the original, and remove the temporary WAV even if a later step fails.
def with_mono_audio(input_file)
  stream = select_audio_stream(input_file)
  return false unless stream

  log("Preparing mono audio: #{File.basename(input_file)} (stream #{stream.fetch('index')})")
  Dir.mktmpdir('mono-', TMP_DIR) do |dir|
    mono_file = File.join(dir, "#{File.basename(input_file, '.*')}.wav")
    args = ['-i', input_file, '-map', "0:#{stream.fetch('index')}"]
    # Average left and right at equal gain to avoid clipping correlated stereo.
    args += ['-af', 'pan=mono|c0=0.5*c0+0.5*c1'] if stream['channels'] == 2
    unless run_ffmpeg(*args, '-ac', '1', '-c:a', 'pcm_s16le', mono_file)
      log_error("Mono audio preparation failed: #{File.basename(input_file)}")
      next false
    end

    yield mono_file
  end
end

def archive_audio(input_file, output_file)
  log("Archiving audio: #{File.basename(input_file)}")

  # Publish the archive only after encoding succeeds; existence marks it complete.
  # Avoid a dot-prefixed staging name: Finder can keep the renamed archive hidden.
  Tempfile.create(['audio-in-progress-', '.opus'], File.dirname(output_file)) do |temp|
    temp.close
    unless run_ffmpeg('-i', input_file, '-map', '0:a:0', '-ac', '1', '-c:a', 'libopus', '-b:a', '24k', temp.path)
      log_error("Audio archival failed: #{File.basename(input_file)}")
      return false
    end
    File.rename(temp.path, output_file)
  end

  log("Audio archived: #{output_file}")
  true
end

#######################################
# LLM INTERACTION
#######################################

def sanitize_utf8(str)
  # Make a best-effort UTF-8 string safe for any downstream String ops.
  s = str.to_s.dup
  s.force_encoding(Encoding::UTF_8)
  s = s.scrub('')
  s.delete("\u0000")
end

def global_context_preamble
  return @global_context_preamble if defined?(@global_context_preamble)

  @global_context_preamble = nil
  return nil unless File.exist?(GLOBAL_CONTEXT_FILE)

  content = sanitize_utf8(File.read(GLOBAL_CONTEXT_FILE)).strip
  return nil if content.empty?

  log("Global context enabled: file=#{GLOBAL_CONTEXT_FILE}, bytes=#{content.bytesize}")

  # Use the file contents verbatim (the file can include its own header/instructions).
  @global_context_preamble = content
end

def read_system_prompt_with_global_context(prompt_file)
  base = sanitize_utf8(File.read(prompt_file)).strip
  gc = global_context_preamble
  return base if gc.nil? || gc.empty?
  "#{gc}\n\n#{base}"
end

def clamp(min_value, max_value, value)
  [[value, min_value].max, max_value].min
end

def llama_server_health_status
  uri = URI(LLAMA_SERVER_HEALTH_URL)
  http = Net::HTTP.new(uri.host, uri.port)
  http.open_timeout = 1
  http.read_timeout = 2
  response = http.request(Net::HTTP::Get.new(uri.request_uri))
  response.code.to_i
rescue StandardError
  nil
end

def llama_server_command
  [
    LLAMA_SERVER_BIN,
    *(LLAMA_SERVER_MODEL_PATH ? ['-m', LLAMA_SERVER_MODEL_PATH] : ['-hf', LLAMA_SERVER_HF_MODEL]),
    '--alias', LLM_MODEL,
    '--host', LLAMA_SERVER_HOST,
    '--port', LLAMA_SERVER_PORT.to_s,
    '--no-mmproj',
    '-c', LLAMA_SERVER_CTX_SIZE.to_s,
    '-ngl', '99',
    '--parallel', '1',
    '--flash-attn', 'on',
    '--cache-type-k', 'q8_0',
    '--cache-type-v', 'q8_0',
    '--cache-ram', LLAMA_SERVER_CACHE_RAM.to_s,
    '--cache-prompt',
    '--reasoning', LLAMA_SERVER_REASONING,
    '-b', LLAMA_SERVER_BATCH_SIZE.to_s,
    '-ub', LLAMA_SERVER_UBATCH_SIZE.to_s
  ]
end

def start_llama_server
  if @llama_server_pid
    return true if llama_server_health_status == 200

    log_error('Managed llama-server stopped responding during this pipeline run')
    stop_llama_server
    @llama_server_start_failed = true
    return false
  end

  return false if @llama_server_start_failed

  unless File.executable?(LLAMA_SERVER_BIN)
    log_error("llama-server executable not found: #{LLAMA_SERVER_BIN}")
    @llama_server_start_failed = true
    return false
  end

  if LLAMA_SERVER_MODEL_PATH && !(File.file?(LLAMA_SERVER_MODEL_PATH) && File.readable?(LLAMA_SERVER_MODEL_PATH))
    log_error("Local LLM model is not a readable file: #{LLAMA_SERVER_MODEL_PATH}")
    @llama_server_start_failed = true
    return false
  end

  existing_status = llama_server_health_status
  unless existing_status.nil?
    log_error("Port #{LLAMA_SERVER_PORT} already has an HTTP server (health status #{existing_status}); refusing to start llama-server")
    @llama_server_start_failed = true
    return false
  end

  FileUtils.mkdir_p(LOGS_DIR)
  log("Starting llama-server (model=#{LLAMA_SERVER_MODEL_PATH || LLAMA_SERVER_HF_MODEL}, port=#{LLAMA_SERVER_PORT}, " \
      "ctx=#{LLAMA_SERVER_CTX_SIZE}, batch=#{LLAMA_SERVER_BATCH_SIZE}, ubatch=#{LLAMA_SERVER_UBATCH_SIZE}, " \
      "cache_ram=#{LLAMA_SERVER_CACHE_RAM} MiB, reasoning=#{LLAMA_SERVER_REASONING})")
  @llama_server_pid = Process.spawn(
    *llama_server_command,
    out: [LLAMA_SERVER_STDOUT_LOG, 'a'],
    err: [LLAMA_SERVER_STDERR_LOG, 'a']
  )

  started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  deadline = started_at + LLAMA_SERVER_START_TIMEOUT

  loop do
    exited = Process.waitpid2(@llama_server_pid, Process::WNOHANG)
    unless exited.nil?
      status = exited.last
      @llama_server_pid = nil
      @llama_server_start_failed = true
      log_error("llama-server exited before becoming ready: #{status.inspect}; see #{LLAMA_SERVER_STDERR_LOG}")
      return false
    end

    if llama_server_health_status == 200
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at
      log("llama-server ready (PID: #{@llama_server_pid}, load time: #{elapsed.round(1)}s)")
      return true
    end

    if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
      log_error("llama-server did not become ready within #{LLAMA_SERVER_START_TIMEOUT}s")
      stop_llama_server
      @llama_server_start_failed = true
      return false
    end

    sleep 1
  end
rescue StandardError => e
  log_error("Failed to start llama-server: #{e.class}: #{e.message}")
  stop_llama_server
  @llama_server_start_failed = true
  false
end

def stop_llama_server
  pid = @llama_server_pid
  return if pid.nil?

  # Clear first so cleanup is idempotent if an exception or signal re-enters it.
  @llama_server_pid = nil
  log("Stopping llama-server (PID: #{pid})")

  begin
    Process.kill('TERM', pid)
  rescue Errno::ESRCH
    # It exited before TERM; waitpid below will reap it if necessary.
  end

  deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 15
  loop do
    exited = Process.waitpid2(pid, Process::WNOHANG)
    unless exited.nil?
      log('llama-server stopped')
      return
    end
    break if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
    sleep 0.1
  end

  log_error("llama-server did not stop after TERM; killing PID #{pid}")
  begin
    Process.kill('KILL', pid)
  rescue Errno::ESRCH
    # Already exited.
  end
  Process.waitpid(pid)
  log('llama-server stopped')
rescue Errno::ECHILD
  log('llama-server stopped')
rescue StandardError => e
  log_error("Failed to stop llama-server PID #{pid}: #{e.class}: #{e.message}")
end

def call_llm(system_prompt, user_content)
  return nil unless start_llama_server

  clean_system = sanitize_utf8(system_prompt)
  clean_user   = sanitize_utf8(user_content)

  payload = {
    model: LLM_MODEL,
    messages: [
      { role: 'system', content: clean_system },
      { role: 'user', content: clean_user }
    ],
    temperature: 0.7
  }

  uri = URI(LLM_API_URL)
  http = Net::HTTP.new(uri.host, uri.port)
  # Timeouts: without open_timeout, Net::HTTP can hang on connect.
  http.open_timeout = 10
  http.write_timeout = 30 if http.respond_to?(:write_timeout=)
  http.read_timeout = 1200  # 20 minutes for long responses

  request = Net::HTTP::Post.new(uri.path)
  request['Content-Type'] = 'application/json'
  request.body = payload.to_json

  begin
    log("LLM request start (#{uri.host}:#{uri.port}#{uri.path}, model=#{LLM_MODEL})")
    started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    response = http.request(request)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at
    unless response.is_a?(Net::HTTPSuccess)
      body_preview = (response.body || '').to_s[0, 500]
      log_error("LLM API non-200: #{response.code} #{response.message}; body(0..500)=#{body_preview.inspect}")
      return nil
    end

    body = response.body.to_s
    data = JSON.parse(body)
    # Log only performance counters, never transcript/summary/reasoning content.
    timings = (data['timings'] || {}).slice(
      'cache_n', 'prompt_n', 'prompt_ms', 'prompt_per_second',
      'predicted_n', 'predicted_ms', 'predicted_per_second'
    )
    log("LLM request complete (#{elapsed.round(1)}s, timings=#{timings.to_json})")
    data.dig('choices', 0, 'message', 'content')
  rescue StandardError => e
    log_error("LLM API call failed: #{e.class}: #{e.message}")
    nil
  end
end

#######################################
# SUMMARIZATION
#######################################

# Generate a summary for a single journal recording (per transcript)
def generate_journal_recording_summary(rec_dir)
  summary_file = File.join(rec_dir, 'summary.md')
  transcript_file = File.join(rec_dir, 'transcript.txt')

  unless File.exist?(transcript_file)
    log("No transcript found in #{rec_dir}, skipping summary")
    return false
  end

  log("Generating journal summary for: #{File.basename(rec_dir)}")

  system_prompt = read_system_prompt_with_global_context(SUMMARY_PROMPT_FILE)
  transcript_content = File.read(transcript_file)

  summary = call_llm(system_prompt, transcript_content)

  if summary.nil? || summary.empty?
    log_error("Failed to generate journal summary for #{File.basename(rec_dir)}")
    return false
  end

  File.write(summary_file, summary)
  log("Journal summary written: #{File.join(File.basename(rec_dir), 'summary.md')}")
  true
end

# Generate a summary for a single discussion recording
# Discussion summaries are per-recording (not daily rollups).
# MacWhisper embeds speaker grouping directly in transcript.txt.
def generate_discussion_summary(discussion_dir)
  summary_file = File.join(discussion_dir, 'summary.md')
  transcript_file = File.join(discussion_dir, 'transcript.txt')

  unless File.exist?(transcript_file)
    log("No transcript found in #{discussion_dir}, skipping summary")
    return false
  end

  log("Generating discussion summary for: #{File.basename(discussion_dir)}")

  system_prompt = read_system_prompt_with_global_context(DISCUSSION_SUMMARY_PROMPT_FILE)
  transcript_content = File.read(transcript_file)

  summary = call_llm(system_prompt, transcript_content)

  if summary.nil? || summary.empty?
    log_error("Failed to generate discussion summary for #{File.basename(discussion_dir)}")
    return false
  end

  File.write(summary_file, summary)
  log("Discussion summary written: #{File.join(File.basename(discussion_dir), 'summary.md')}")
  true
end

#######################################
# THEME EXTRACTION
#######################################

def extract_daily_themes(date_dir)
  date_str = File.basename(date_dir)

  summary_files = Dir.glob(File.join(date_dir, 'recordings', '*', 'summary.md')).sort
  if summary_files.empty?
    log("No recording summaries found for #{date_str}, skipping theme extraction")
    return nil
  end

  log("Extracting themes for: #{date_str}")

  system_prompt = read_system_prompt_with_global_context(THEMES_PROMPT_FILE)
  combined_summaries = summary_files.each_with_index.map do |path, idx|
    content = File.read(path)
    "--- Recording #{idx + 1} ---\n#{content}"
  end.join("\n\n")

  themes = call_llm(system_prompt, combined_summaries)

  if themes.nil? || themes.empty?
    log_error("Failed to extract themes for #{date_str}")
    return nil
  end

  # Clean up themes (single line, trimmed)
  themes.gsub(/\n/, ' ').strip
end

#######################################
# THEMES FILE MANAGEMENT
#######################################

# Write extracted themes to themes.txt for a journal day
# Returns true if themes were written, false if no summary exists or extraction failed
def write_daily_themes_file(date_dir)
  themes_file = File.join(date_dir, 'themes.txt')
  themes = extract_daily_themes(date_dir)

  if themes.nil? || themes.empty?
    return false
  end

  File.write(themes_file, themes.strip + "\n")
  log("Themes written: #{File.join(File.basename(date_dir), 'themes.txt')}")
  true
end

# Rebuild journals/index.md from all themes.txt files (no LLM call)
def rebuild_journals_index_from_themes!
  log('Rebuilding journals index from themes.txt files...')

  entries = {}  # { "YYYY-MM-DD" => "themes..." }

  Dir.glob(File.join(JOURNALS_ROOT, '*', 'themes.txt')).each do |themes_file|
    date_str = File.basename(File.dirname(themes_file))
    next unless valid_date_key?(date_str)

    themes = File.read(themes_file).strip
    next if themes.empty?

    entries[date_str] = themes
  end

  if entries.empty?
    log('No themes.txt files found, index not updated')
    return false
  end

  content = render_index_markdown(entries)
  File.write(JOURNALS_INDEX_FILE, content, mode: 'w:UTF-8')

  log("Journals index rebuilt with #{entries.size} entries")
  true
end

#######################################
# DIRTY CHECKS (for derived artifacts)
#######################################

# Check if a journal recording summary needs rebuild
# Dirty if: transcript exists AND (summary missing OR older than transcript)
def journal_recording_summary_dirty?(rec_dir)
  transcript_path = File.join(rec_dir, 'transcript.txt')
  summary_path = File.join(rec_dir, 'summary.md')

  return false unless File.exist?(transcript_path)
  return true unless File.exist?(summary_path)

  File.mtime(summary_path) < File.mtime(transcript_path)
end

# Check if themes.txt needs rebuild
# Dirty if: missing OR older than newest recording summary in that day
def themes_dirty?(date_dir)
  themes_path = File.join(date_dir, 'themes.txt')

  summary_files = Dir.glob(File.join(date_dir, 'recordings', '*', 'summary.md'))
  return false if summary_files.empty?

  return true unless File.exist?(themes_path)

  newest_summary_mtime = summary_files.map { |p| File.mtime(p) }.max
  File.mtime(themes_path) < newest_summary_mtime
end

# Check if journals index needs rebuild
# Dirty if: missing OR older than newest themes.txt
def journals_index_dirty?
  return true unless File.exist?(JOURNALS_INDEX_FILE)

  themes_files = Dir.glob(File.join(JOURNALS_ROOT, '*', 'themes.txt'))
  return false if themes_files.empty?

  newest_themes_mtime = themes_files.map { |t| File.mtime(t) }.max
  File.mtime(JOURNALS_INDEX_FILE) < newest_themes_mtime
end

# Check if discussion summary needs rebuild
# Dirty if: missing OR older than transcript.txt
def discussion_summary_dirty?(discussion_dir)
  summary_path = File.join(discussion_dir, 'summary.md')
  transcript_path = File.join(discussion_dir, 'transcript.txt')

  return false unless File.exist?(transcript_path)
  return true unless File.exist?(summary_path)

  File.mtime(summary_path) < File.mtime(transcript_path)
end

#######################################
# REBUILD TRANSCRIPT FROM ARCHIVED AUDIO
#######################################

def ensure_transcript(transcript_path, audio_source, is_discussion: false)
  return true if File.exist?(transcript_path)

  unless File.exist?(audio_source)
    log_error("No audio source available for transcript: #{transcript_path}")
    return false
  end

  with_mono_audio(audio_source) do |mono_file|
    transcribe_via_macwhisper(mono_file, File.dirname(transcript_path), is_discussion: is_discussion)
  end
end

#######################################
# BUILD ALL DERIVED ARTIFACTS
#######################################

# Discover all journal day directories that have at least one recording
def discover_journal_days
  Dir.glob(File.join(JOURNALS_ROOT, '*')).select do |dir|
    File.directory?(dir) &&
      valid_date_key?(File.basename(dir)) &&
      (
        !Dir.glob(File.join(dir, 'recordings', '*', 'transcript.txt')).empty? ||
        !Dir.glob(File.join(dir, 'recordings', '*', 'audio.opus')).empty?
      )
  end
end

# Discover all discussion directories that have enough material to rebuild derived artifacts.
# Use transcript.txt when present; otherwise allow regeneration from audio.opus.
def discover_discussions
  Dir.glob(File.join(DISCUSSIONS_ROOT, '*', '*')).select do |dir|
    next false unless File.directory?(dir)

    File.exist?(File.join(dir, 'transcript.txt')) ||
      File.exist?(File.join(dir, 'audio.opus'))
  end
end

# Main build pass: ensure all derived artifacts are up-to-date
# This is the single mechanism for regeneration (no ad-hoc repair passes)
def build_all_derived_artifacts
  log('Building derived artifacts...')

  index_dirty = false

  # Process journal days
  discover_journal_days.each do |date_dir|
    date_str = File.basename(date_dir)

    # Rebuild missing transcripts from archived audio
    Dir.glob(File.join(date_dir, 'recordings', '*')).each do |rec_dir|
      next unless File.directory?(rec_dir)

      transcript_path = File.join(rec_dir, 'transcript.txt')
      audio_opus_path = File.join(rec_dir, 'audio.opus')

      ensure_transcript(transcript_path, audio_opus_path)

      # Per-recording journal summary
      if journal_recording_summary_dirty?(rec_dir)
        log("Journal summary dirty for #{date_str}/#{File.basename(rec_dir)}, rebuilding...")
        generate_journal_recording_summary(rec_dir)
      end
    end

    # Check and rebuild themes if dirty
    if themes_dirty?(date_dir)
      log("Themes dirty for #{date_str}, rebuilding...")
      if write_daily_themes_file(date_dir)
        index_dirty = true
      end
    end
  end

  # Rebuild index if any themes changed or if index is stale
  if index_dirty || journals_index_dirty?
    rebuild_journals_index_from_themes!
  end

  # Process discussions
  discover_discussions.each do |discussion_dir|
    # Rebuild a missing transcript from archived audio
    transcript_path = File.join(discussion_dir, 'transcript.txt')
    audio_opus_path = File.join(discussion_dir, 'audio.opus')

    ensure_transcript(transcript_path, audio_opus_path, is_discussion: true)

    # Check and rebuild summary if dirty
    if discussion_summary_dirty?(discussion_dir)
      log("Discussion summary dirty for #{File.basename(discussion_dir)}, rebuilding...")
      generate_discussion_summary(discussion_dir)
    end
  end

  log('Derived artifacts build complete')
  true
end

#######################################
# INDEX MANAGEMENT
#######################################

def valid_date_key?(s)
  return false unless s.is_a?(String) && s.length == 10
  return false unless s.getbyte(4) == '-'.ord && s.getbyte(7) == '-'.ord

  digits = (0..9).map { |d| (d + '0'.ord).chr }
  [0, 1, 2, 3, 5, 6, 8, 9].all? { |i| digits.include?(s[i]) }
end

def render_index_markdown(entries)
  entries.keys.sort.map do |date_str|
    themes = sanitize_utf8(entries[date_str]).strip
    "**#{date_str}**: #{themes}"
  end.join("\n\n") + "\n"
end

#######################################
# MAIN PIPELINE
#######################################

def copy_new_recordings
  log('Copying new recordings from Voice Memos to inbox...')

  unless Dir.exist?(VOICE_MEMOS_DIR)
    log_error("Voice Memos directory not found: #{VOICE_MEMOS_DIR}")
    return false
  end

  unless File.readable?(VOICE_MEMOS_DIR)
    log_error('No permission to read Voice Memos directory')
    log_error('Grant Full Disk Access to VoiceNotesPipeline.app')
    return false
  end

  count = 0
  Dir.glob(RECORDING_GLOB, base: VOICE_MEMOS_DIR).sort.each do |basename|
    memo = File.join(VOICE_MEMOS_DIR, basename)
    next unless File.file?(memo)

    dest = File.join(INBOX_DIR, basename)

    date_str = extract_date_from_filename(basename)
    time_str = extract_time_from_filename(basename)
    uuid = extract_uuid_from_filename(basename)

    # If we can't parse identifiers, skip copying (still log in helpers)
    next if date_str.nil? || time_str.nil? || uuid.nil?

    # Classify recording to determine where to check for "already processed"
    kind = classify_recording(memo)
    if kind.nil?
      log("Ignoring (not in journal/discussion folders): #{basename}")
      next
    end

    # Skip if already fully processed
    next if recording_already_processed?(kind, date_str, uuid, time_str)

    # Skip if already staged
    next if File.exist?(dest)

    FileUtils.cp(memo, dest)
    count += 1
    log("Copied: #{basename}")
  end

  log("Copied #{count} new recording(s) to inbox")
  true
end

def process_recordings
  # Check if inbox exists
  unless Dir.exist?(INBOX_DIR)
    log_error("Inbox directory not found: #{INBOX_DIR}")
    return false
  end

  # Process each memo in inbox
  memos = Dir.glob(RECORDING_GLOB, base: INBOX_DIR).sort

  if memos.empty?
    log("No .m4a or .qta files found in inbox: #{INBOX_DIR}")
    return true
  end

  memos.each do |basename|
    memo = File.join(INBOX_DIR, basename)
    next unless File.file?(memo)

    date_str = extract_date_from_filename(memo)
    time_str = extract_time_from_filename(memo)
    uuid = extract_uuid_from_filename(memo)

    next if date_str.nil? || time_str.nil? || uuid.nil?

    # Classify recording to determine output path and processing behavior
    kind = classify_recording(memo)
    if kind.nil?
      log("Ignoring inbox recording (not in journal/discussion folders): #{File.basename(memo)}")
      FileUtils.rm_f(memo)
      next
    end

    # Get the appropriate output directory
    output_dir = output_dir_for_recording(kind, date_str, uuid, time_str)

    # Check if already fully processed
    if recording_already_processed?(kind, date_str, uuid, time_str)
      log("Already processed: #{File.basename(memo)}")
      FileUtils.rm_f(memo)
      next
    end

    # Create output directory
    FileUtils.mkdir_p(output_dir)

    transcript_path = File.join(output_dir, 'transcript.txt')
    audio_opus_path = File.join(output_dir, 'audio.opus')
    is_discussion = (kind == RecordingKind::DISCUSSION)

    ready = with_mono_audio(memo) do |mono_file|
      unless File.exist?(transcript_path)
        next false unless transcribe_via_macwhisper(mono_file, output_dir, is_discussion: is_discussion)
      end
      File.exist?(audio_opus_path) || archive_audio(mono_file, audio_opus_path)
    end
    next unless ready

    # Delete inbox copy after successful processing
    FileUtils.rm_f(memo)
    log("Processed and removed from inbox: #{File.basename(memo)}")
  end

  # Note: Summaries, themes, and index are handled by build_all_derived_artifacts
  true
end

def main
  parse_cli_options(ARGV)

  init_directories

  log('==========================================')
  log('Pipeline started')
  log('==========================================')

  setup_signal_handlers
  lock_acquired = false
  acquire_lock
  lock_acquired = true
  prevent_system_sleep

  exit_code = 1
  begin
    # Ingest new recordings from Voice Memos
    ok = copy_new_recordings
    ok &&= process_recordings

    # Build/rebuild all derived artifacts (summaries, themes, index)
    # This handles both newly processed recordings and any stale/missing artifacts
    ok &&= build_all_derived_artifacts

    exit_code = ok ? 0 : 1
  rescue StandardError => e
    log_error("Unhandled exception: #{e.class}: #{e.message}")
    e.backtrace&.first(50)&.each { |line| log_error("  #{line}") }
    exit_code = 1
  ensure
    stop_llama_server
    release_lock if lock_acquired
    log('==========================================')
    log("Pipeline completed (exit code: #{exit_code})")
    log('==========================================')
  end

  exit exit_code
end

# Run main
main if __FILE__ == $PROGRAM_NAME
