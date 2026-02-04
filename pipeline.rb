# frozen_string_literal: true

# Voice Notes Pipeline - Automated transcription, summarization & theme extraction
# Ruby owns all logic, including protected-path I/O (when launched from the signed app).

require 'json'
require 'net/http'
require 'uri'
require 'fileutils'
require 'optparse'
require 'open3'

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

# Tools
FFMPEG       = '/opt/homebrew/bin/ffmpeg'
WHISPER      = '/opt/homebrew/bin/whisper-cli'
WHISPER_MODEL = File.expand_path('~/.local/share/whisper/ggml-small.en.bin')
# Tinydiarize model (required for `--tinydiarize`)
WHISPER_TDRZ_MODEL = File.expand_path('~/.local/share/whisper/ggml-small.en-tdrz.bin')

# LM Studio API (OpenAI-compatible)
LLM_API_URL = 'http://localhost:1234/v1/chat/completions'
LLM_MODEL   = 'qwen3-30b-a3b'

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

def normalize_date_arg(date_arg)
  return Time.now.strftime('%Y-%m-%d') if date_arg == 'today'
  return date_arg if date_arg.match?(/\A\d{4}-\d{2}-\d{2}\z/)

  raise OptionParser::InvalidArgument, "Invalid date: #{date_arg.inspect} (expected YYYY-MM-DD or 'today')"
end

def parse_cli_options(argv)
  options = {
    regenerate_date: nil,
    regenerate_only: false
  }

  parser = OptionParser.new do |opts|
    opts.banner = 'Usage: ruby pipeline.rb [options]'

    opts.on(
      '--regenerate-summary DATE',
      "Force regenerate summary + themes + index for DATE (YYYY-MM-DD or 'today')"
    ) do |date_arg|
      options[:regenerate_date] = normalize_date_arg(date_arg)
    end

    opts.on(
      '--regenerate-only',
      'Only run regeneration (skip copying/processing new recordings)'
    ) do
      options[:regenerate_only] = true
    end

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

  if basename =~ /\A\d{8}\s+(\d{6})-[A-Za-z0-9]+\z/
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
  
  if basename =~ /-([A-Z0-9]+)$/
    $1
  else
    log_error("Cannot parse UUID from filename: #{filename}")
    nil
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
    WHERE (r.ZPATH LIKE '%#{sqlite_escape(basename)}%' OR r.ZUNIQUEID = '#{sqlite_escape(uuid)}')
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
    log("Classified as journal (folder: #{folder_uuid}, label: #{folder_info[:folder_label].inspect}): #{File.basename(filename)}")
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
# TRANSCRIPTION
#######################################

# Convert audio file to 16kHz mono WAV for whisper
def convert_to_wav(input_file, output_wav)
  ffmpeg_cmd = <<~CMD
    #{FFMPEG} -y -i "#{input_file}" -ar 16000 -ac 1 -c:a pcm_s16le "#{output_wav}"
  CMD
  
  unless system(ffmpeg_cmd, out: File::NULL, err: [ERRORS_LOG, 'a'])
    log_error("Failed to convert audio: #{File.basename(input_file)}")
    return false
  end
  true
end

# Run whisper transcription with configurable options
# Options:
#   :vtt - also output VTT format (default: false)
#   :diarize - attempt tinydiarize (default: false; requires a tdrz model)
# Returns true on success, false on failure
def run_whisper(wav_file, transcript_base, model_path, options = {})
  extra_flags = []
  extra_flags << '-ovtt' if options[:vtt]
  extra_flags << '--tinydiarize' if options[:diarize]
  
  whisper_cmd = <<~CMD
    #{WHISPER} \
      -m "#{model_path}" \
      -f "#{wav_file}" \
      -l en \
      -nt \
      -otxt \
      #{extra_flags.join(' ')} \
      -of "#{transcript_base}"
  CMD
  
  system(whisper_cmd, out: File::NULL, err: [ERRORS_LOG, 'a'])
end

def transcribe_recording(input_file, output_dir)
  temp_wav = File.join(TMP_DIR, "__input_#{Process.pid}.wav")
  transcript_base = File.join(output_dir, 'transcript')
  
  log("Transcribing: #{File.basename(input_file)}")
  
  return false unless convert_to_wav(input_file, temp_wav)
  
  unless run_whisper(temp_wav, transcript_base, WHISPER_MODEL)
    log_error("Transcription failed: #{File.basename(input_file)}")
    FileUtils.rm_f(temp_wav)
    return false
  end
  
  FileUtils.rm_f(temp_wav)
  log("Transcription complete: #{File.basename(input_file)}")
  true
end

# Transcribe a discussion recording with diarization (speaker identification)
# Outputs: transcript.txt (plain text) and diarization.txt (timestamped speaker segments)
def transcribe_discussion(input_file, output_dir)
  temp_wav = File.join(TMP_DIR, "__input_#{Process.pid}.wav")
  transcript_base = File.join(output_dir, 'transcript')
  diarization_file = File.join(output_dir, 'diarization.txt')
  
  log("Transcribing discussion: #{File.basename(input_file)}")
  
  return false unless convert_to_wav(input_file, temp_wav)
  
  # Try with diarization first, fall back to regular transcription
  if File.exist?(WHISPER_TDRZ_MODEL) && run_whisper(temp_wav, transcript_base, WHISPER_TDRZ_MODEL, vtt: true, diarize: true)
    log("Diarization transcription complete: #{File.basename(input_file)}")
  elsif run_whisper(temp_wav, transcript_base, WHISPER_MODEL, vtt: true)
    log("Transcription complete (diarization unavailable): #{File.basename(input_file)}")
  else
    log_error("Transcription failed: #{File.basename(input_file)}")
    FileUtils.rm_f(temp_wav)
    return false
  end
  
  # Copy VTT as diarization artifact (has timestamps, and speaker IDs if diarization worked)
  vtt_file = "#{transcript_base}.vtt"
  FileUtils.cp(vtt_file, diarization_file) if File.exist?(vtt_file)
  
  FileUtils.rm_f(temp_wav)
  true
end

#######################################
# AUDIO ARCHIVAL
#######################################

def archive_audio(input_file, output_file)
  log("Archiving audio: #{File.basename(input_file)}")
  
  ffmpeg_cmd = <<~CMD
    #{FFMPEG} -y -i "#{input_file}" -c:a libopus -b:a 24k "#{output_file}"
  CMD
  
  unless system(ffmpeg_cmd, out: File::NULL, err: [ERRORS_LOG, 'a'])
    log_error("Audio archival failed: #{File.basename(input_file)}")
    return false
  end
  
  log("Audio archived: #{File.basename(output_file)}")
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

def call_llm(system_prompt, user_content)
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
  http.read_timeout = 300  # 5 minutes for long responses
  
  request = Net::HTTP::Post.new(uri.path)
  request['Content-Type'] = 'application/json'
  request.body = payload.to_json
  
  begin
    log("LLM request start (#{uri.host}:#{uri.port}#{uri.path}, model=#{LLM_MODEL})")
    response = http.request(request)
    unless response.is_a?(Net::HTTPSuccess)
      body_preview = (response.body || '').to_s[0, 500]
      log_error("LLM API non-200: #{response.code} #{response.message}; body(0..500)=#{body_preview.inspect}")
      return nil
    end

    body = response.body.to_s
    data = JSON.parse(body)
    data.dig('choices', 0, 'message', 'content')
  rescue StandardError => e
    log_error("LLM API call failed: #{e.class}: #{e.message}")
    nil
  end
end

#######################################
# SUMMARIZATION
#######################################

# Gather all journal transcripts for a date
def gather_journal_transcripts(date_str)
  date_dir = journal_date_dir(date_str)
  return [] unless Dir.exist?(date_dir)
  
  Dir.glob(File.join(date_dir, 'recordings', '*', 'transcript.txt'))
end

def generate_daily_summary(date_dir)
  date_str = File.basename(date_dir)
  summary_file = File.join(date_dir, 'summary.md')
  
  log("Generating summary for: #{date_str}")
  
  system_prompt = File.read(SUMMARY_PROMPT_FILE)
  
  # Gather transcripts from both new and legacy journal paths
  transcripts = gather_journal_transcripts(date_str)
  
  if transcripts.empty?
    log("No transcripts found for #{date_str}, skipping summary")
    return true
  end
  
  combined_input = transcripts.each_with_index.map do |transcript, idx|
    content = File.read(transcript)
    "--- Recording #{idx + 1} ---\n#{content}"
  end.join("\n\n")
  
  summary = call_llm(system_prompt, combined_input)
  
  if summary.nil? || summary.empty?
    log_error("Failed to generate summary for #{date_str}")
    return false
  end
  
  File.write(summary_file, summary)
  log("Summary written: summary.md")
  true
end

# Generate a summary for a single discussion recording
# Discussion summaries are per-recording (not daily rollups)
def generate_discussion_summary(discussion_dir)
  summary_file = File.join(discussion_dir, 'summary.md')
  transcript_file = File.join(discussion_dir, 'transcript.txt')
  diarization_file = File.join(discussion_dir, 'diarization.txt')
  
  unless File.exist?(transcript_file)
    log("No transcript found in #{discussion_dir}, skipping summary")
    return false
  end
  
  log("Generating discussion summary for: #{File.basename(discussion_dir)}")
  
  system_prompt = File.read(DISCUSSION_SUMMARY_PROMPT_FILE)
  
  # Build input: transcript + optional diarization context
  transcript_content = File.read(transcript_file)
  
  user_input = if File.exist?(diarization_file)
    diarization_content = File.read(diarization_file)
    "--- Transcript ---\n#{transcript_content}\n\n--- Diarization/Timestamps ---\n#{diarization_content}"
  else
    transcript_content
  end
  
  summary = call_llm(system_prompt, user_input)
  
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
  summary_file = File.join(date_dir, 'summary.md')
  
  unless File.exist?(summary_file)
    log("No summary found for #{date_str}, skipping theme extraction")
    return nil
  end
  
  log("Extracting themes for: #{date_str}")
  
  system_prompt = File.read(THEMES_PROMPT_FILE)
  summary_content = File.read(summary_file)
  
  themes = call_llm(system_prompt, summary_content)
  
  if themes.nil? || themes.empty?
    log_error("Failed to extract themes for #{date_str}")
    return nil
  end
  
  # Clean up themes (single line, trimmed)
  themes.gsub(/\n/, ' ').strip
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

def parse_index_line(raw_line)
  s = sanitize_utf8(raw_line).strip
  return nil if s.empty?

  # Accept either:
  # - "**YYYY-MM-DD**: themes"
  # - "YYYY-MM-DD: themes"
  if s.start_with?('**') && s.length >= 14 && s[12, 2] == '**'
    date_str = s[2, 10].to_s
    rest = s[14..].to_s.lstrip
  else
    date_str = s[0, 10].to_s
    rest = s[10..].to_s
  end

  return nil unless valid_date_key?(date_str)

  rest = rest.lstrip
  return nil unless rest.start_with?(':')

  themes = rest[1..].to_s.strip
  [date_str, themes]
end

def render_index_markdown(entries)
  entries.keys.sort.map do |date_str|
    themes = sanitize_utf8(entries[date_str]).strip
    "**#{date_str}**: #{themes}"
  end.join("\n\n") + "\n"
end

def update_index(date_str, themes)
  log("Updating index for: #{date_str}")
  
  FileUtils.touch(JOURNALS_INDEX_FILE)

  entries = {}     # { "YYYY-MM-DD" => "themes..." }
  other_lines = [] # Preserve any non-entry lines (e.g., a header)

  File.open(JOURNALS_INDEX_FILE, 'r:bom|utf-8').each_line do |line|
    clean = sanitize_utf8(line)
    parsed = parse_index_line(clean)
    if parsed
      d, t = parsed
      entries[d] = t
    else
      other_lines << clean.rstrip
    end
  end

  entries[date_str] = sanitize_utf8(themes).strip

  parts = []
  preserved = other_lines.reject { |l| l.strip.empty? }.join("\n")
  parts << preserved unless preserved.empty?
  parts << render_index_markdown(entries).strip

  File.write(JOURNALS_INDEX_FILE, parts.join("\n\n") + "\n", mode: 'w:UTF-8')
  
  log("Index updated for #{date_str}")
end

def regenerate_summary_and_index_for_date(date_str)
  date_dir = journal_date_dir(date_str)
  
  unless Dir.exist?(date_dir)
    log_error("Date directory not found: #{date_dir}")
    return false
  end
  
  ok = generate_daily_summary(date_dir)
  return false unless ok

  themes = extract_daily_themes(date_dir)
  if themes && !themes.empty?
    update_index(date_str, themes)
  else
    log("No themes extracted for #{date_str}, index not updated")
  end

  true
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
  Dir.glob(File.join(VOICE_MEMOS_DIR, '*.m4a')).each do |memo|
    next unless File.file?(memo)

    basename = File.basename(memo)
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
  touched_journal_dates = []  # Only journals get daily rollups
  processed_discussions = []  # Track discussions for per-item summaries
  
  # Check if inbox exists
  unless Dir.exist?(INBOX_DIR)
    log_error("Inbox directory not found: #{INBOX_DIR}")
    return false
  end
  
  # Process each memo in inbox
  memos = Dir.glob(File.join(INBOX_DIR, '*.m4a'))
  
  if memos.empty?
    log("No .m4a files found in inbox: #{INBOX_DIR}")
    return true
  end
  
  memos.each do |memo|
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
      next
    end
    
    # Create output directory
    FileUtils.mkdir_p(output_dir)
    
    # Transcribe (with diarization for discussions)
    unless File.exist?(File.join(output_dir, 'transcript.txt'))
      if kind == RecordingKind::DISCUSSION
        next unless transcribe_discussion(memo, output_dir)
      else
        next unless transcribe_recording(memo, output_dir)
      end
    end
    
    # Archive audio if needed
    unless File.exist?(File.join(output_dir, 'audio.opus'))
      next unless archive_audio(memo, File.join(output_dir, 'audio.opus'))
    end
    
    # Track based on kind
    case kind
    when RecordingKind::JOURNAL
      touched_journal_dates << date_str unless touched_journal_dates.include?(date_str)
    when RecordingKind::DISCUSSION
      processed_discussions << output_dir
    end
    
    # Delete inbox copy after successful processing
    FileUtils.rm_f(memo)
    log("Processed and removed from inbox: #{File.basename(memo)}")
  end
  
  # Generate per-discussion summaries
  processed_discussions.each do |discussion_dir|
    generate_discussion_summary(discussion_dir)
  end
  
  # Generate daily summaries, themes, and update index for journals only
  touched_journal_dates.each do |date_str|
    date_dir = journal_date_dir(date_str)
    
    # Generate summary
    next unless generate_daily_summary(date_dir)
    
    # Extract themes
    themes = extract_daily_themes(date_dir)
    
    # Update index
    update_index(date_str, themes) if themes && !themes.empty?
  end
  
  true
end

def main
  options = parse_cli_options(ARGV)

  init_directories
  
  log('==========================================')
  log('Pipeline started')
  log('==========================================')

  setup_signal_handlers
  lock_acquired = false
  acquire_lock
  lock_acquired = true

  exit_code = 1
  begin
    ok =
      if options[:regenerate_date] && options[:regenerate_only]
        regenerate_summary_and_index_for_date(options[:regenerate_date])
      else
        run_ok = copy_new_recordings
        run_ok &&= process_recordings
        run_ok &&= regenerate_summary_and_index_for_date(options[:regenerate_date]) if options[:regenerate_date]
        run_ok
      end

    exit_code = ok ? 0 : 1
  rescue StandardError => e
    log_error("Unhandled exception: #{e.class}: #{e.message}")
    e.backtrace&.first(50)&.each { |line| log_error("  #{line}") }
    exit_code = 1
  ensure
    release_lock if lock_acquired
    log('==========================================')
    log("Pipeline completed (exit code: #{exit_code})")
    log('==========================================')
  end

  exit exit_code
end

# Run main
main if __FILE__ == $PROGRAM_NAME
