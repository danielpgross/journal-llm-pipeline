# frozen_string_literal: true

# Voice Notes Pipeline - Automated transcription, summarization & theme extraction
# Ruby owns all logic, including protected-path I/O (when launched from the signed app).

require 'json'
require 'net/http'
require 'uri'
require 'fileutils'
require 'optparse'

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

# Local unprivileged workspace (logs/state/tmp/inbox)
WORKSPACE_DIR = File.expand_path('~/Library/Application Support/VoiceNotesPipeline')
INBOX_DIR     = File.join(WORKSPACE_DIR, 'inbox')
TMP_DIR       = File.join(WORKSPACE_DIR, 'tmp')
STATE_DIR     = File.join(WORKSPACE_DIR, 'state')
LOGS_DIR      = File.join(WORKSPACE_DIR, 'logs')
LOCKFILE      = File.join(STATE_DIR, 'lockfile')
PIPELINE_LOG  = File.join(LOGS_DIR, 'pipeline.log')
ERRORS_LOG    = File.join(LOGS_DIR, 'errors.log')
INDEX_FILE    = File.join(ICLOUD_OUTPUT_DIR, 'index.md')

# Script directory (for prompts)
SCRIPT_DIR = File.dirname(File.realpath(__FILE__))
SUMMARY_PROMPT_FILE = File.join(SCRIPT_DIR, 'prompts', 'summary_system.txt')
THEMES_PROMPT_FILE  = File.join(SCRIPT_DIR, 'prompts', 'themes_system.txt')

# Tools
FFMPEG       = '/opt/homebrew/bin/ffmpeg'
WHISPER      = '/opt/homebrew/bin/whisper-cli'
WHISPER_MODEL = File.expand_path('~/.local/share/whisper/ggml-small.en.bin')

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

# Check if recording is already processed
def processed?(date_dir, uuid, time_str)
  recording_dir = recording_dir_for(date_dir, uuid, time_str)
  File.exist?(File.join(recording_dir, 'transcript.txt')) &&
    File.exist?(File.join(recording_dir, 'audio.opus'))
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

def transcribe_recording(input_file, output_dir)
  temp_wav = File.join(TMP_DIR, "__input_#{Process.pid}.wav")
  transcript_base = File.join(output_dir, 'transcript')
  
  log("Transcribing: #{File.basename(input_file)}")
  
  # Convert m4a to 16kHz mono wav
  ffmpeg_cmd = <<~CMD
    #{FFMPEG} -y -i "#{input_file}" -ar 16000 -ac 1 -c:a pcm_s16le "#{temp_wav}"
  CMD
  
  unless system(ffmpeg_cmd, out: File::NULL, err: [ERRORS_LOG, 'a'])
    log_error("Failed to convert audio: #{File.basename(input_file)}")
    return false
  end
  
  # Transcribe with whisper
  whisper_cmd = <<~CMD
    #{WHISPER} \
      -m "#{WHISPER_MODEL}" \
      -f "#{temp_wav}" \
      -l en \
      -nt \
      -otxt \
      -of "#{transcript_base}"
  CMD
  
  unless system(whisper_cmd, out: File::NULL, err: [ERRORS_LOG, 'a'])
    log_error("Transcription failed: #{File.basename(input_file)}")
    FileUtils.rm_f(temp_wav)
    return false
  end
  
  FileUtils.rm_f(temp_wav)
  log("Transcription complete: #{File.basename(input_file)}")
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

def generate_daily_summary(date_dir)
  date_str = File.basename(date_dir)
  summary_file = File.join(date_dir, 'summary.md')
  
  log("Generating summary for: #{date_str}")
  
  system_prompt = File.read(SUMMARY_PROMPT_FILE)
  
  # Concatenate all transcripts
  transcripts = Dir.glob(File.join(date_dir, 'recordings', '*', 'transcript.txt'))
  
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
  
  FileUtils.touch(INDEX_FILE)

  entries = {}     # { "YYYY-MM-DD" => "themes..." }
  other_lines = [] # Preserve any non-entry lines (e.g., a header)

  File.open(INDEX_FILE, 'r:bom|utf-8').each_line do |line|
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

  File.write(INDEX_FILE, parts.join("\n\n") + "\n", mode: 'w:UTF-8')
  
  log("Index updated for #{date_str}")
end

def regenerate_summary_and_index_for_date(date_str)
  date_dir = File.join(ICLOUD_OUTPUT_DIR, date_str)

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

    date_dir = File.join(ICLOUD_OUTPUT_DIR, date_str)

    # Skip if already fully processed in iCloud output
    next if processed?(date_dir, uuid, time_str)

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
  touched_dates = []
  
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
    
    date_dir = File.join(ICLOUD_OUTPUT_DIR, date_str)
    recording_dir = recording_dir_for(date_dir, uuid, time_str)
    
    # Check if already fully processed
    if processed?(date_dir, uuid, time_str)
      log("Already processed: #{File.basename(memo)}")
      next
    end
    
    # Create recording directory
    FileUtils.mkdir_p(recording_dir)
    
    # Transcribe if needed
    unless has_transcript?(date_dir, uuid, time_str)
      next unless transcribe_recording(memo, recording_dir)
    end
    
    # Archive audio if needed
    unless has_audio?(date_dir, uuid, time_str)
      next unless archive_audio(memo, File.join(recording_dir, 'audio.opus'))
    end
    
    # Track this date as touched
    touched_dates << date_str unless touched_dates.include?(date_str)
    
    # Delete inbox copy after successful processing
    FileUtils.rm_f(memo)
    log("Processed and removed from inbox: #{File.basename(memo)}")
  end
  
  # Generate summaries and themes for touched dates
  touched_dates.each do |date_str|
    date_dir = File.join(ICLOUD_OUTPUT_DIR, date_str)
    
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
