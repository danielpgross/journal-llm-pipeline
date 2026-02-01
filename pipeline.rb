# frozen_string_literal: true

# Voice Notes Pipeline - Automated transcription, summarization & theme extraction
# Ruby owns all logic, including protected-path I/O (when launched from the signed app).

require 'json'
require 'net/http'
require 'uri'
require 'fileutils'
require 'optparse'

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

# Check if recording is already processed
def processed?(date_dir, uuid)
  recording_dir = File.join(date_dir, 'recordings', uuid)
  File.exist?(File.join(recording_dir, 'transcript.txt')) &&
    File.exist?(File.join(recording_dir, 'audio.opus'))
end

def has_transcript?(date_dir, uuid)
  File.exist?(File.join(date_dir, 'recordings', uuid, 'transcript.txt'))
end

def has_audio?(date_dir, uuid)
  File.exist?(File.join(date_dir, 'recordings', uuid, 'audio.opus'))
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
    #{FFMPEG} -y -i "#{input_file}" -ar 16000 -ac 1 -c:a pcm_s16le "#{temp_wav}" 2>>"#{ERRORS_LOG}"
  CMD
  
  unless system(ffmpeg_cmd, out: File::NULL)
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
      -of "#{transcript_base}" 2>>"#{ERRORS_LOG}"
  CMD
  
  unless system(whisper_cmd, out: File::NULL)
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
    #{FFMPEG} -y -i "#{input_file}" -c:a libopus -b:a 24k "#{output_file}" 2>>"#{ERRORS_LOG}"
  CMD
  
  unless system(ffmpeg_cmd, out: File::NULL)
    log_error("Audio archival failed: #{File.basename(input_file)}")
    return false
  end
  
  log("Audio archived: #{File.basename(output_file)}")
  true
end

#######################################
# LLM INTERACTION
#######################################

def call_llm(system_prompt, user_content)
  # Strip control bytes that can break JSON
  clean_system = system_prompt.gsub(/\x00/, '')
  clean_user   = user_content.gsub(/\x00/, '')
  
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
  http.read_timeout = 300  # 5 minutes for long responses
  
  request = Net::HTTP::Post.new(uri.path)
  request['Content-Type'] = 'application/json'
  request.body = payload.to_json
  
  begin
    response = http.request(request)
    data = JSON.parse(response.body)
    data.dig('choices', 0, 'message', 'content')
  rescue StandardError => e
    log_error("LLM API call failed: #{e.message}")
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
  
  # Clean up themes (ensure single line, lowercase, trimmed)
  themes.gsub(/\n/, ' ').downcase.strip
end

#######################################
# INDEX MANAGEMENT
#######################################

def update_index(date_str, themes)
  log("Updating index for: #{date_str}")
  
  FileUtils.touch(INDEX_FILE)
  
  # Read existing entries, filter out this date
  existing = File.readlines(INDEX_FILE)
                 .reject { |line| line.start_with?("#{date_str}:") }
  
  # Add new entry
  existing << "#{date_str}: #{themes}\n"
  
  # Sort by date and write back
  sorted = existing.sort
  File.write(INDEX_FILE, sorted.join)
  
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
    uuid = extract_uuid_from_filename(basename)

    # If we can't parse identifiers, skip copying (still log in helpers)
    next if date_str.nil? || uuid.nil?

    date_dir = File.join(ICLOUD_OUTPUT_DIR, date_str)

    # Skip if already fully processed in iCloud output
    next if processed?(date_dir, uuid)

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
    uuid = extract_uuid_from_filename(memo)
    
    next if date_str.nil? || uuid.nil?
    
    date_dir = File.join(ICLOUD_OUTPUT_DIR, date_str)
    recording_dir = File.join(date_dir, 'recordings', uuid)
    
    # Check if already fully processed
    if processed?(date_dir, uuid)
      log("Already processed: #{File.basename(memo)}")
      next
    end
    
    # Create recording directory
    FileUtils.mkdir_p(recording_dir)
    
    # Transcribe if needed
    unless has_transcript?(date_dir, uuid)
      next unless transcribe_recording(memo, recording_dir)
    end
    
    # Archive audio if needed
    unless has_audio?(date_dir, uuid)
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
  acquire_lock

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
  
  release_lock
  
  log('==========================================')
  log("Pipeline completed (exit code: #{exit_code})")
  log('==========================================')
  
  exit exit_code
end

# Run main
main if __FILE__ == $PROGRAM_NAME
