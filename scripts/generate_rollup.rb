#!/usr/bin/env ruby
# frozen_string_literal: true

require 'date'
require 'digest'
require 'fileutils'
require 'json'
require 'optparse'
require 'tempfile'
require 'time'
require_relative '../lib/sensitive_word_redactor'

class RollupGenerator
  DEFAULT_VOICE_NOTES_ROOT = File.expand_path(
    '~/Library/Mobile Documents/com~apple~CloudDocs/VoiceNotes'
  )
  DEFAULT_PROMPT_PATH = File.expand_path('../prompts/rollup_analysis_system.txt', __dir__)
  DEFAULT_GLOBAL_CONTEXT_PATH = File.expand_path(
    '~/Library/Application Support/VoiceNotesPipeline/global_context.txt'
  )
  DEFAULT_SENSITIVE_WORDS_PATH = SensitiveWordRedactor::DEFAULT_WORDS_PATH
  DEFAULT_SNAPSHOT_ROOT = File.expand_path(
    '~/Library/Application Support/JournalAnalysis/snapshots'
  )

  RECORDING_TYPES = { 'journals' => 'journal', 'discussions' => 'discussion' }.freeze
  TYPE_OPTIONS = (RECORDING_TYPES.keys + ['both']).freeze
  TOKEN_WARNING_THRESHOLD = 420_000
  FILLER_PATTERN = /\b(?:um+|uh+|erm|er+|hm+)\b/i.freeze
  TIMESTAMP_PATTERN = '\[\d{1,2}:\d{2}(?::\d{2})?(?:[.,]\d+)?\]'
  SPEAKER_LINE = /\A[[:blank:]]*(?:(#{TIMESTAMP_PATTERN})[[:blank:]]*)?([^:.!?]{1,60}):(?:[[:blank:]]+(.*)|[[:blank:]]*)\z/.freeze
  STANDALONE_SPEAKER_LINE = /\A[[:blank:]]*(?:(#{TIMESTAMP_PATTERN})[[:blank:]]+)?(Speaker(?:[[:blank:]]+|_)[[:alnum:]_-]+)(?:[[:blank:]]+(#{TIMESTAMP_PATTERN}))?[[:blank:]]*\z/i.freeze
  STANDALONE_NAMED_SPEAKER_LINE = /\A[[:blank:]]*(?:(#{TIMESTAMP_PATTERN})[[:blank:]]+)?([[:upper:]][[:alnum:]'._-]*(?:[[:blank:]]+[[:upper:]][[:alnum:]'._-]*){0,2})(?:[[:blank:]]+(#{TIMESTAMP_PATTERN}))?[[:blank:]]*\z/.freeze
  XML_ENTITIES = { '&' => '&amp;', '<' => '&lt;', '>' => '&gt;', '"' => '&quot;' }.freeze

  Entry = Struct.new(:date, :recording_id, :path, :type, keyword_init: true) do
    def id
      "#{type}:#{date}:#{recording_id}"
    end

    def time_key
      time = recording_id.split('-', 2).first.to_s
      # The archive uses HHhMM; HHMM and HHMMSS also occur in imported recordings.
      parts = /\A(\d{2})(?:h|:)?(\d{2})(?::?(\d{2}))?\z/.match(time)
      parts ? "#{parts[1]}#{parts[2]}#{parts[3] || '00'}" : time
    end
  end

  Result = Struct.new(
    :path,
    :entry_count,
    :word_count,
    :byte_count,
    :global_context_included,
    :estimated_tokens,
    :omissions,
    keyword_init: true
  )

  class Error < StandardError; end

  Redactor = SensitiveWordRedactor

  def initialize(voice_notes_root:, prompt_path:, global_context_path: DEFAULT_GLOBAL_CONTEXT_PATH,
                 sensitive_words_path: nil, snapshot_root: DEFAULT_SNAPSHOT_ROOT)
    @voice_notes_root = File.expand_path(voice_notes_root)
    @prompt_path = File.expand_path(prompt_path)
    @global_context_path = File.expand_path(global_context_path)
    @sensitive_words_required = !sensitive_words_path.nil?
    @sensitive_words_path = File.expand_path(sensitive_words_path || DEFAULT_SENSITIVE_WORDS_PATH)
    @snapshot_root = File.expand_path(snapshot_root)
  end

  def generate(start_date:, end_date:, output_path: nil, recording_type: 'journals', include_global_context: true)
    validate_date_range!(start_date, end_date)
    raise Error, 'Recording type must be journals, discussions, or both' unless TYPE_OPTIONS.include?(recording_type)
    validate_discovery_directory!(@voice_notes_root, 'VoiceNotes root', required: true)

    redactor = Redactor.new(load_sensitive_words)
    prompt = load_required_prompt
    global_context = include_global_context ? load_optional_global_context : nil
    global_context = redactor.redact(global_context) if global_context
    entries = discover_entries(start_date, end_date, recording_type)
    cleaned_entries, omissions, counts = collect_transcripts(entries, redactor)
    raise Error, "No readable transcripts found from #{start_date} to #{end_date}" if cleaned_entries.empty?

    content = render_corpus(prompt, global_context, cleaned_entries, redactor)
    redactor.verify!(content)
    omissions.each { |omission| redactor.verify!(omission[:id]) }
    # Conservative heuristic (~3 UTF-8 bytes per token vs ~4 typical for English).
    estimated_tokens = (content.bytesize / 3.0).ceil
    if estimated_tokens > TOKEN_WARNING_THRESHOLD
      warn "Warning: conservative token estimate (#{estimated_tokens}) exceeds 420,000 (safe ceiling for Grok 4.7's 500K context window); narrow the date range if targeting Grok. The corpus was not truncated."
    end

    destination = if output_path
                    path = File.expand_path(output_path)
                    validate_output_path!(path, entries)
                    atomic_write(path, content)
                    path
                  else
                    digest = Digest::SHA256.hexdigest(content)
                    manifest = {
                      schema_version: 1,
                      created_at: Time.now.utc.iso8601,
                      start_date: start_date.iso8601,
                      end_date: end_date.iso8601,
                      recording_type: recording_type,
                      counts: counts,
                      omissions: omissions,
                      global_context_included: !global_context.nil?,
                      redactions_applied: redactor.count,
                      estimated_tokens: estimated_tokens,
                      corpus_sha256: digest
                    }
                    write_snapshot(content, manifest, entries)
                  end

    Result.new(
      path: destination,
      entry_count: cleaned_entries.length,
      word_count: content.scan(/\S+/).length,
      byte_count: content.bytesize,
      global_context_included: !global_context.nil?,
      estimated_tokens: estimated_tokens,
      omissions: omissions
    )
  rescue SensitiveWordRedactor::Error => e
    raise Error, e.message
  end

  def self.sanitize_utf8(value)
    text = value.to_s.dup
    text.force_encoding(Encoding::UTF_8)
    text = text.scrub('')
    text.delete("\u0000")
  end

  # Pure text transformation: it never reads or writes files.
  def self.clean_transcript(value)
    text = sanitize_utf8(value)
    text = text.gsub("\r\n", "\n").gsub("\r", "\n")

    # Remove soft delimiter punctuation around fillers and punctuation that
    # belongs to the filler itself (for example, "um," or "hmm...").
    text = text.gsub(
      /(?:[[:space:]]*[,;:\-\u2013\u2014]+[[:space:]]*)?#{FILLER_PATTERN}(?:[[:space:]]*(?:[,;:!?\-\u2013\u2014]+|[.\u2026]+))?/i,
      ' '
    )

    text.gsub(/[[:space:]]+/, ' ').strip
  end

  private

  def validate_date_range!(start_date, end_date)
    unless start_date.is_a?(Date) && end_date.is_a?(Date)
      raise Error, 'Start and end dates must be Date values'
    end
    raise Error, 'Start date must be on or before end date' if start_date > end_date
  end

  def file_status(path)
    File.lstat(path) # Distinguish a missing file from a dangling symlink.
    File.file?(path) && File.readable?(path) ? :readable : :unreadable
  rescue Errno::ENOENT
    :missing
  rescue SystemCallError
    :unreadable
  end

  def read_input(path, description, required: false)
    status = file_status(path)
    return nil if status == :missing && !required
    raise Error, "#{description} must be a readable regular file" unless status == :readable

    File.binread(path)
  rescue SystemCallError, IOError
    raise Error, "Could not read #{description}"
  end

  def input_utf8(text, description)
    text.force_encoding(Encoding::UTF_8)
    unless text.valid_encoding? && !text.include?("\u0000")
      raise Error, "#{description} must be valid UTF-8 text"
    end

    text.delete_prefix("\uFEFF")
  end

  def trim_space(text)
    text.gsub(/\A[[:space:]]+|[[:space:]]+\z/, '')
  end

  def load_required_prompt
    prompt = read_input(@prompt_path, 'Rollup analysis prompt', required: true)
    prompt = self.class.sanitize_utf8(prompt).strip
    raise Error, 'Rollup analysis prompt is empty' if prompt.empty?

    prompt
  end

  def load_optional_global_context
    context = read_input(@global_context_path, 'Global context')
    return nil unless context

    context = trim_space(input_utf8(context, 'Global context'))
    context.empty? ? nil : context
  end

  def load_sensitive_words
    SensitiveWordRedactor.load_words(@sensitive_words_path, required: @sensitive_words_required)
  end

  def discover_entries(start_date, end_date, recording_type)
    selected = recording_type == 'both' ? RECORDING_TYPES.keys : [recording_type]
    entries = []
    selected.each do |kind|
      tree = File.join(@voice_notes_root, kind)
      next unless validate_discovery_directory!(tree, "#{kind} directory")

      (start_date..end_date).each do |date|
        date_string = date.iso8601
        day = File.join(tree, date_string)
        next unless validate_discovery_directory!(day, "#{kind} date directory")

        recordings = kind == 'journals' ? File.join(day, 'recordings') : day
        next unless validate_discovery_directory!(recordings, 'Recordings directory')

        Dir.children(recordings).each do |name|
          next if name.start_with?('.')

          recording = File.join(recordings, name)
          next unless File.directory?(recording)

          entries << Entry.new(
            date: date_string,
            recording_id: self.class.sanitize_utf8(name),
            path: File.join(recording, 'transcript.txt'),
            type: RECORDING_TYPES.fetch(kind)
          )
        end
      end
    end
    entries.sort_by { |entry| [entry.date, entry.time_key, entry.id] }
  rescue SystemCallError
    raise Error, 'Could not discover recording directories'
  end

  def validate_discovery_directory!(path, description, required: false)
    File.lstat(path)
    unless File.directory?(path) && File.readable?(path) && File.executable?(path)
      raise Error, "#{description} is not a readable directory"
    end
    true
  rescue Errno::ENOENT
    raise Error, "#{description} does not exist" if required

    false
  rescue SystemCallError
    raise Error, "Could not access #{description.downcase}"
  end

  def read_transcript(path)
    case file_status(path)
    when :missing then [nil, 'missing_transcript']
    when :unreadable then [nil, 'unreadable_transcript']
    else [File.binread(path), nil]
    end
  rescue SystemCallError, IOError
    [nil, 'unreadable_transcript']
  end

  def collect_transcripts(entries, redactor)
    omissions = []
    counts = { 'journals' => 0, 'discussions' => 0 }
    cleaned_entries = entries.each_with_object([]) do |entry, cleaned|
      transcript, reason = read_transcript(entry.path)
      if reason
        omissions << { id: entry.id, reason: reason }
        next
      end

      counts["#{entry.type}s"] += 1
      text = if entry.type == 'discussion'
               clean_discussion(transcript, redactor)
             else
               self.class.clean_transcript(redactor.redact(self.class.sanitize_utf8(transcript)))
             end
      cleaned << [entry, text]
    end
    [cleaned_entries, omissions, counts]
  end

  def clean_discussion(transcript, redactor)
    text = self.class.sanitize_utf8(transcript).gsub(/\r\n?/, "\n")
    lines = text.lines
    use_named_blocks = named_speaker_blocks?(lines)
    aliases = {} # Speaker labels are local to a recording, not global identities.
    turns = []
    prefix = nil
    body = +''
    flush_turn = lambda do
      cleaned = self.class.clean_transcript(redactor.redact(body))
      parts = [prefix, cleaned].compact.reject(&:empty?)
      turns << parts.join(' ') unless parts.empty?
      body.clear
    end

    lines.each_with_index do |line, idx|
      raw_line = line.chomp
      at_block_start = idx.zero? || lines[idx - 1].strip.empty?
      parsed = parse_speaker_line(raw_line, allow_named_header: use_named_blocks && at_block_start)
      if parsed
        flush_turn.call
        timestamp = parsed[0] && redactor.redact(parsed[0])
        speaker = redactor.speaker(trim_space(parsed[1]), aliases)
        prefix = [timestamp, "#{speaker}:"].compact.join(' ')
        body << parsed[2] << "\n"
      else
        body << line
      end
    end
    flush_turn.call
    turns.join("\n")
  end

  def parse_speaker_line(line, allow_named_header: false)
    if (m = SPEAKER_LINE.match(line)) && m[2].match?(/[[:alpha:]]/)
      return [m[1], m[2], m[3].to_s]
    end

    if (m = STANDALONE_SPEAKER_LINE.match(line))
      return [m[1] || m[3], m[2], '']
    end

    if allow_named_header && (m = match_named_speaker_header(line))
      return [m[1] || m[3], m[2], '']
    end

    nil
  end

  def match_named_speaker_header(line)
    m = STANDALONE_NAMED_SPEAKER_LINE.match(line)
    return nil unless m

    label = trim_space(m[2])
    return nil if label.length > 40 || label.end_with?('.')

    m
  end

  def named_speaker_blocks?(lines)
    blocks = []
    current = []
    lines.each do |line|
      if line.strip.empty?
        blocks << current unless current.empty?
        current = []
      else
        current << line.chomp
      end
    end
    blocks << current unless current.empty?
    return false if blocks.length < 2

    blocks.all? { |block| block.length >= 2 && !match_named_speaker_header(block.first).nil? }
  end

  def xml_escape(text, redactor, attribute: false)
    text = text.gsub(/[\u0001-\u0008\u000B\u000C\u000E-\u001F\uFFFE\uFFFF]/, "\uFFFD")
    # Check decoded text too, so XML entity escaping cannot hide a residual term.
    redactor.verify!(text)
    text.gsub(attribute ? /[&<>"]/ : /[&<>]/, XML_ENTITIES)
  end

  def render_corpus(prompt, global_context, cleaned_entries, redactor)
    sections = ["<instructions>\n#{xml_escape(prompt, redactor)}\n</instructions>"]
    if global_context
      sections << "<personal_context>\n#{xml_escape(global_context, redactor)}\n</personal_context>"
    end

    transcripts = cleaned_entries.map do |entry, transcript|
      id = xml_escape(entry.id, redactor, attribute: true)
      text = xml_escape(transcript, redactor)
      "<entry id=\"#{id}\" date=\"#{entry.date}\" type=\"#{entry.type}\">\n#{text}\n</entry>"
    end
    sections << (['<transcripts>'] + transcripts + ['</transcripts>']).join("\n")
    sections.join("\n\n") + "\n"
  end

  def validate_output_path!(destination, entries)
    raise Error, 'Output path is a directory' if File.directory?(destination)

    destination_key = resolved_path(destination)
    if archive_path?(destination) || archive_path?(destination_key)
      raise Error, 'Output path is inside the protected VoiceNotes archive'
    end

    protected_paths = [@prompt_path, @global_context_path, @sensitive_words_path] + entries.map(&:path)
    collision = protected_paths.any? do |path|
      resolved_path(path) == destination_key || File.identical?(path, destination)
    end
    raise Error, 'Output path resolves to a protected input file' if collision
  end

  def archive_path?(path)
    loop do
      return true if File.identical?(path, @voice_notes_root)

      parent = File.dirname(path)
      return false if parent == path

      path = parent
    end
  end

  def resolved_path(path)
    File.realpath(path)
  rescue Errno::ENOENT
    # Resolve symlinked parent directories even when the file does not yet exist.
    parent = File.dirname(path)
    parent == path ? path : File.join(resolved_path(parent), File.basename(path))
  rescue SystemCallError
    path
  end

  def write_snapshot(content, manifest, entries)
    directory = File.join(@snapshot_root, manifest.fetch(:corpus_sha256)[0, 12])
    corpus_path = File.join(directory, 'corpus_prompt.md')
    manifest_path = File.join(directory, 'manifest.json')
    [corpus_path, manifest_path].each { |path| validate_output_path!(path, entries) }
    if File.symlink?(directory) || File.symlink?(corpus_path) || File.symlink?(manifest_path)
      raise Error, 'Snapshot paths must not be symbolic links'
    end
    if File.exist?(corpus_path) && (!File.file?(corpus_path) || Digest::SHA256.file(corpus_path).hexdigest != manifest[:corpus_sha256])
      raise Error, 'Existing corpus does not match its snapshot hash'
    end

    FileUtils.mkdir_p(directory, mode: 0o700)
    File.chmod(0o700, directory)
    atomic_write(corpus_path, content)
    atomic_write(manifest_path, JSON.generate(manifest) + "\n")
    corpus_path
  rescue SystemCallError, IOError
    raise Error, 'Could not create or access snapshot'
  end

  def atomic_write(destination, content)
    directory = File.dirname(destination)
    FileUtils.mkdir_p(directory)
    Tempfile.create([".#{File.basename(destination)}-", '.tmp'], directory) do |tempfile|
      tempfile.binmode
      tempfile.chmod(0o600)
      tempfile.write(content)
      tempfile.flush
      tempfile.fsync
      tempfile.close
      File.rename(tempfile.path, destination)
    end
  rescue SystemCallError, IOError
    raise Error, 'Could not write rollup output'
  end
end

if __FILE__ == $PROGRAM_NAME
  options = {
    voice_notes_root: RollupGenerator::DEFAULT_VOICE_NOTES_ROOT,
    global_context_path: RollupGenerator::DEFAULT_GLOBAL_CONTEXT_PATH,
    snapshot_root: RollupGenerator::DEFAULT_SNAPSHOT_ROOT,
    recording_type: 'journals',
    include_global_context: true
  }

  parser = OptionParser.new do |opts|
    opts.banner = 'Usage: ruby scripts/generate_rollup.rb --start-date YYYY-MM-DD --end-date YYYY-MM-DD [options]'

    opts.on('--start-date DATE', 'Inclusive start date (YYYY-MM-DD)') do |value|
      options[:start_date] = value
    end
    opts.on('--end-date DATE', 'Inclusive end date (YYYY-MM-DD)') do |value|
      options[:end_date] = value
    end
    opts.on('--type TYPE', 'journals (default), discussions, or both') do |value|
      unless RollupGenerator::TYPE_OPTIONS.include?(value)
        raise OptionParser::InvalidArgument, '--type must be journals, discussions, or both'
      end

      options[:recording_type] = value
    end
    opts.on('--voice-notes-root PATH', 'VoiceNotes archive root') do |value|
      options[:voice_notes_root] = value
    end
    opts.on('--global-context PATH', 'Global context input file') do |value|
      options[:global_context_path] = value
    end
    opts.on('--no-global-context', 'Omit global context') do
      options[:include_global_context] = false
    end
    opts.on('--sensitive-words PATH', 'Sensitive-word list (one literal term per line)') do |value|
      options[:sensitive_words_path] = value
    end
    opts.on('--output PATH', 'Write a single corpus file instead of a snapshot') do |value|
      options[:output] = value
    end
    opts.on('--snapshot-root PATH', 'Parent directory for corpus snapshots') do |value|
      options[:snapshot_root] = value
    end
    opts.on('-h', '--help', 'Show this help') do
      puts opts
      exit 0
    end
  end

  parse_date = lambda do |label, value|
    raise OptionParser::MissingArgument, "--#{label}" if value.nil?
    unless /\A\d{4}-\d{2}-\d{2}\z/.match?(value)
      raise OptionParser::InvalidArgument, "--#{label} must use YYYY-MM-DD"
    end

    begin
      Date.iso8601(value)
    rescue Date::Error, ArgumentError
      raise OptionParser::InvalidArgument, "--#{label} is not a real calendar date"
    end
  end

  begin
    parser.parse!
    unless ARGV.empty?
      raise OptionParser::InvalidArgument, "unexpected arguments: #{ARGV.join(' ')}"
    end

    start_date = parse_date.call('start-date', options[:start_date])
    end_date = parse_date.call('end-date', options[:end_date])
    if start_date > end_date
      raise OptionParser::InvalidArgument, '--start-date must be on or before --end-date'
    end

    generator = RollupGenerator.new(
      voice_notes_root: options[:voice_notes_root],
      prompt_path: RollupGenerator::DEFAULT_PROMPT_PATH,
      global_context_path: options[:global_context_path],
      sensitive_words_path: options[:sensitive_words_path],
      snapshot_root: options[:snapshot_root]
    )
    result = generator.generate(
      start_date: start_date,
      end_date: end_date,
      output_path: options[:output],
      recording_type: options[:recording_type],
      include_global_context: options[:include_global_context]
    )

    puts "Output: #{result.path}"
    puts "Entries: #{result.entry_count}"
    puts "Omitted transcripts: #{result.omissions.length}" unless result.omissions.empty?
    puts "Words: #{result.word_count}"
    puts "Bytes: #{result.byte_count}"
    puts "Estimated tokens: #{result.estimated_tokens}"
    puts "Global context included: #{result.global_context_included ? 'yes' : 'no'}"
  rescue OptionParser::ParseError, RollupGenerator::Error => e
    warn "Error: #{e.message}"
    warn parser
    exit 1
  end
end
