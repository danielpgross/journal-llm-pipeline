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

# Optional, private "global context" that is prepended to system prompts.
# This file lives OUTSIDE the repo for privacy (so it is never committed).
GLOBAL_CONTEXT_FILE = File.join(WORKSPACE_DIR, 'global_context.txt')

# Tools
FFMPEG       = '/opt/homebrew/bin/ffmpeg'
WHISPER      = '/opt/homebrew/bin/whisper-cli'
WHISPER_MODEL = File.expand_path('~/.local/share/whisper/ggml-large-v3.bin')
# Tinydiarize model (required for `--tinydiarize`)
WHISPER_TDRZ_MODEL = File.expand_path('~/.local/share/whisper/ggml-small.en-tdrz.bin')

# VAD (Voice Activity Detection) helps avoid repetition during long silences.
# `whisper-cli --vad` requires a separate Silero VAD model file.
WHISPER_VAD_ENABLED = true
WHISPER_VAD_MODEL = File.expand_path('~/.local/share/whisper/ggml-silero-v6.2.0.bin')
WHISPER_VAD_THRESHOLD = 0.35
WHISPER_VAD_MIN_SPEECH_DURATION_MS = 100
WHISPER_VAD_MIN_SILENCE_DURATION_MS = 1000
WHISPER_VAD_SPEECH_PAD_MS = 500
WHISPER_VAD_SAMPLES_OVERLAP = 0.20

# Decoder knobs: reduce repetition loops on ambiguous audio.
WHISPER_MAX_CONTEXT = 128
WHISPER_ENTROPY_THOLD = 2.8
WHISPER_NO_SPEECH_THOLD = 0.30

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
  unless File.exist?(model_path)
    log_error("Whisper model not found: #{model_path}")
    return false
  end

  vad_flags = []
  if WHISPER_VAD_ENABLED
    unless File.exist?(WHISPER_VAD_MODEL)
      log_error("VAD enabled but VAD model not found: #{WHISPER_VAD_MODEL}")
      return false
    end

    vad_flags = [
      '--vad',
      '--vad-model', "\"#{WHISPER_VAD_MODEL}\"",
      '--vad-threshold', WHISPER_VAD_THRESHOLD.to_s,
      '--vad-min-speech-duration-ms', WHISPER_VAD_MIN_SPEECH_DURATION_MS.to_s,
      '--vad-min-silence-duration-ms', WHISPER_VAD_MIN_SILENCE_DURATION_MS.to_s,
      '--vad-speech-pad-ms', WHISPER_VAD_SPEECH_PAD_MS.to_s,
      '--vad-samples-overlap', WHISPER_VAD_SAMPLES_OVERLAP.to_s
    ]
  end

  extra_flags = []
  extra_flags << '-ovtt' if options[:vtt]
  extra_flags << '--tinydiarize' if options[:diarize]
# tinydiarize inserts turn markers as "special tokens" (e.g., [_BEG_], [_TT_*]).
  # For LLM summarization, the simplest usable diarization context is to keep these
  # markers in the VTT/text rather than trying to post-process into speaker IDs.
  extra_flags << '-ps' if options[:diarize]

  # `-nt/--no-timestamps` changes the timestamp behavior inside whisper.cpp.
  # When we're generating VTT and/or diarization, keep timestamps enabled.
  timestamp_flag = (options[:vtt] || options[:diarize]) ? '' : '-nt'
  
  whisper_cmd = <<~CMD
    #{WHISPER} \
      -m "#{model_path}" \
      -f "#{wav_file}" \
      -l en \
      --max-context #{WHISPER_MAX_CONTEXT} \
      --entropy-thold #{WHISPER_ENTROPY_THOLD} \
      --no-speech-thold #{WHISPER_NO_SPEECH_THOLD} \
      #{timestamp_flag} \
      #{vad_flags.join(' ')} \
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
# Keep the raw VTT (including tinydiarize special tokens) as LLM context.
    vtt_file = "#{transcript_base}.vtt"
    FileUtils.cp(vtt_file, diarization_file) if File.exist?(vtt_file)
  elsif run_whisper(temp_wav, transcript_base, WHISPER_MODEL, vtt: true)
    log("Transcription complete (diarization unavailable): #{File.basename(input_file)}")
vtt_file = "#{transcript_base}.vtt"
    FileUtils.cp(vtt_file, diarization_file) if File.exist?(vtt_file)
  else
    log_error("Transcription failed: #{File.basename(input_file)}")
    FileUtils.rm_f(temp_wav)
    return false
  end
    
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

def word_count_for(text)
  clean = sanitize_utf8(text)
  # Count "word-like" tokens. Keep it stable across punctuation/dictation artifacts.
  clean.scan(/[[:alpha:]][[:alpha:]'\-]*/).length
end

def summary_budgets_for_word_count(word_count)
  wc = word_count.to_i
  themes_budget = clamp(2, 12, (wc / 350.0).round)
  bullets_budget = clamp(8, 80, (wc / 80.0).round)
  { word_count: wc, themes_budget: themes_budget, bullets_budget: bullets_budget }
end

def metrics_header_for(text_for_count)
  budgets = summary_budgets_for_word_count(word_count_for(text_for_count))
  <<~HDR
    METRICS
    WORD_COUNT: #{budgets[:word_count]}
    THEMES_BUDGET: #{budgets[:themes_budget]}
    TOTAL_BULLETS_BUDGET: #{budgets[:bullets_budget]}
    END_METRICS

  HDR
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

  user_input = metrics_header_for(transcript_content) + transcript_content
  summary = call_llm(system_prompt, user_input)

  if summary.nil? || summary.empty?
    log_error("Failed to generate journal summary for #{File.basename(rec_dir)}")
    return false
  end

  File.write(summary_file, summary)
  log("Journal summary written: #{File.join(File.basename(rec_dir), 'summary.md')}")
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
  
  system_prompt = read_system_prompt_with_global_context(DISCUSSION_SUMMARY_PROMPT_FILE)
  
  # Build input: transcript + optional diarization context
  transcript_content = File.read(transcript_file)
  
  user_input_body = if File.exist?(diarization_file)
    diarization_content = File.read(diarization_file)
    "--- Transcript ---\n#{transcript_content}\n\n--- Diarization/Timestamps ---\n#{diarization_content}"
  else
    transcript_content
  end

  user_input = metrics_header_for(transcript_content) + user_input_body
  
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
# Dirty if: missing OR older than max(transcript.txt, diarization.txt if present)
def discussion_summary_dirty?(discussion_dir)
  summary_path = File.join(discussion_dir, 'summary.md')
  transcript_path = File.join(discussion_dir, 'transcript.txt')
  diarization_path = File.join(discussion_dir, 'diarization.txt')
  
  return false unless File.exist?(transcript_path)
  return true unless File.exist?(summary_path)
  
  input_mtimes = [File.mtime(transcript_path)]
  input_mtimes << File.mtime(diarization_path) if File.exist?(diarization_path)
  
  File.mtime(summary_path) < input_mtimes.max
end

#######################################
# ENSURE TRANSCRIPT (with fallback audio sources)
#######################################

# Ensure transcript exists, using first available audio source
# audio_candidates is an ordered list of paths to try (e.g., [inbox_m4a, archived_opus])
# Returns true if transcript exists (or was successfully created), false on failure
def ensure_transcript(transcript_path, audio_candidates, is_discussion: false)
  # Only ensure existence; do not rebuild based on mtimes.
  return true if File.exist?(transcript_path)
  
  # Find first available audio source
  audio_source = audio_candidates.find { |p| File.exist?(p) }
  
  if audio_source.nil?
    log_error("No audio source available for transcript: #{transcript_path}")
    return false
  end
  
  # Create output directory if needed
  FileUtils.mkdir_p(File.dirname(transcript_path))
  
  # Transcribe
  output_dir = File.dirname(transcript_path)
  if is_discussion
    transcribe_discussion(audio_source, output_dir)
  else
    transcribe_recording(audio_source, output_dir)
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
      !Dir.glob(File.join(dir, 'recordings', '*', 'transcript.txt')).empty?
  end
end

# Discover all discussion directories that have a transcript
def discover_discussions
  Dir.glob(File.join(DISCUSSIONS_ROOT, '*', '*')).select do |dir|
    File.directory?(dir) && File.exist?(File.join(dir, 'transcript.txt'))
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
    
    # Ensure transcripts are up-to-date (rebuild from opus if stale)
    Dir.glob(File.join(date_dir, 'recordings', '*')).each do |rec_dir|
      next unless File.directory?(rec_dir)
      
      transcript_path = File.join(rec_dir, 'transcript.txt')
      audio_opus_path = File.join(rec_dir, 'audio.opus')
      
      ensure_transcript(transcript_path, [audio_opus_path], is_discussion: false)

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
    # Ensure transcript is up-to-date
    transcript_path = File.join(discussion_dir, 'transcript.txt')
    audio_opus_path = File.join(discussion_dir, 'audio.opus')
    
    ensure_transcript(transcript_path, [audio_opus_path], is_discussion: true)
    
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
      FileUtils.rm_f(memo)
      next
    end
    
    # Create output directory
    FileUtils.mkdir_p(output_dir)
    
    # Transcribe from inbox .m4a (best-quality path)
    # Use ensure_transcript with inbox .m4a as primary, archived opus as fallback
    transcript_path = File.join(output_dir, 'transcript.txt')
    audio_opus_path = File.join(output_dir, 'audio.opus')
    is_discussion = (kind == RecordingKind::DISCUSSION)
    
    unless ensure_transcript(transcript_path, [memo, audio_opus_path], is_discussion: is_discussion)
      next
    end
    
    # Archive audio if needed
    unless File.exist?(audio_opus_path)
      next unless archive_audio(memo, audio_opus_path)
    end
    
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
    release_lock if lock_acquired
    log('==========================================')
    log("Pipeline completed (exit code: #{exit_code})")
    log('==========================================')
  end

  exit exit_code
end

# Run main
main if __FILE__ == $PROGRAM_NAME
