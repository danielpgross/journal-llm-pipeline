#!/usr/bin/env ruby
# frozen_string_literal: true

require 'date'
require 'fileutils'
require 'optparse'
require 'tempfile'

class RollupGenerator
  DEFAULT_VOICE_NOTES_ROOT = File.expand_path(
    '~/Library/Mobile Documents/com~apple~CloudDocs/VoiceNotes'
  )
  DEFAULT_PROMPT_PATH = File.expand_path('../prompts/rollup_analysis_system.txt', __dir__)
  DEFAULT_GLOBAL_CONTEXT_PATH = File.expand_path(
    '~/Library/Application Support/VoiceNotesPipeline/global_context.txt'
  )

  FILLER_PATTERN = /\b(?:um+|uh+|erm|er+|hm+)\b/i.freeze

  Entry = Struct.new(:date, :recording_id, :path, keyword_init: true)
  Result = Struct.new(
    :path,
    :entry_count,
    :word_count,
    :byte_count,
    :global_context_included,
    keyword_init: true
  )

  class Error < StandardError; end

  def initialize(voice_notes_root:, prompt_path:, global_context_path:)
    @voice_notes_root = File.expand_path(voice_notes_root)
    @prompt_path = File.expand_path(prompt_path)
    @global_context_path = File.expand_path(global_context_path)
  end

  def generate(start_date:, end_date:, output_path:)
    validate_date_range!(start_date, end_date)
    validate_voice_notes_root!

    prompt = load_required_prompt
    global_context = load_optional_global_context
    entries = discover_entries(start_date, end_date)
    raise Error, "No journal transcripts found from #{start_date} to #{end_date}" if entries.empty?

    destination = File.expand_path(output_path)
    validate_output_path!(destination, entries)

    cleaned_entries = entries.map do |entry|
      [entry, self.class.clean_transcript(read_transcript(entry.path))]
    end

    rollup = render_rollup(start_date, end_date, cleaned_entries)
    sections = []
    sections << global_context if global_context
    sections << prompt
    sections << rollup
    content = sections.join("\n\n") + "\n"

    atomic_write(destination, content)

    Result.new(
      path: destination,
      entry_count: entries.length,
      word_count: content.scan(/\S+/).length,
      byte_count: content.bytesize,
      global_context_included: !global_context.nil?
    )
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

  def validate_voice_notes_root!
    unless File.directory?(@voice_notes_root)
      raise Error, "VoiceNotes root is not a directory: #{@voice_notes_root}"
    end
    return if File.readable?(@voice_notes_root)

    raise Error, "VoiceNotes root is not readable: #{@voice_notes_root}"
  end

  def load_required_prompt
    unless File.file?(@prompt_path) && File.readable?(@prompt_path)
      raise Error, "Rollup analysis prompt is missing or unreadable: #{@prompt_path}"
    end

    prompt = self.class.sanitize_utf8(read_file(@prompt_path, 'rollup analysis prompt')).strip
    raise Error, "Rollup analysis prompt is empty: #{@prompt_path}" if prompt.empty?

    prompt
  end

  def load_optional_global_context
    return nil unless File.exist?(@global_context_path) || File.symlink?(@global_context_path)

    unless File.file?(@global_context_path) && File.readable?(@global_context_path)
      raise Error, "Global context is not a readable regular file: #{@global_context_path}"
    end

    context = self.class.sanitize_utf8(read_file(@global_context_path, 'global context')).strip
    context.empty? ? nil : context
  end

  def discover_entries(start_date, end_date)
    entries = []
    journals_root = File.join(@voice_notes_root, 'journals')
    if File.exist?(journals_root) || File.symlink?(journals_root)
      validate_discovery_directory!(journals_root, 'journals directory')
    end

    (start_date..end_date).each do |date|
      date_string = date.strftime('%Y-%m-%d')
      date_directory = File.join(journals_root, date_string)
      next unless File.exist?(date_directory)

      validate_discovery_directory!(date_directory, "journal date directory #{date_string}")
      recordings_directory = File.join(date_directory, 'recordings')
      next unless File.exist?(recordings_directory)

      validate_discovery_directory!(recordings_directory, "recordings directory for #{date_string}")

      begin
        transcript_paths = Dir.glob('*/transcript.txt', base: recordings_directory)
      rescue SystemCallError => e
        raise Error, "Could not discover transcripts for #{date_string}: #{e.message}"
      end

      transcript_paths.each do |relative_path|
        path = File.join(recordings_directory, relative_path)
        next unless File.file?(path)

        unless File.readable?(path)
          raise Error, "Discovered transcript is not readable: #{path}"
        end

        entries << Entry.new(
          date: date_string,
          recording_id: self.class.sanitize_utf8(File.basename(File.dirname(path))),
          path: path
        )
      end
    end

    entries.sort_by { |entry| [entry.date, entry.recording_id] }
  end

  def validate_discovery_directory!(path, description)
    unless File.directory?(path) && File.readable?(path)
      raise Error, "#{description.capitalize} is not a readable directory: #{path}"
    end
  end

  def read_transcript(path)
    read_file(path, 'transcript')
  end

  def read_file(path, description)
    File.binread(path)
  rescue SystemCallError, IOError => e
    raise Error, "Could not read #{description} #{path}: #{e.message}"
  end

  def validate_output_path!(destination, entries)
    if File.directory?(destination)
      raise Error, "Output path is a directory: #{destination}"
    end

    protected_paths = [@prompt_path, @global_context_path] + entries.map(&:path)
    destination_key = resolved_path(destination)
    collision = protected_paths.find { |path| resolved_path(path) == destination_key }
    return unless collision

    raise Error, "Output path resolves to a protected input file: #{collision}"
  end

  def resolved_path(path)
    expanded = File.expand_path(path)
    return File.realpath(expanded) if File.exist?(expanded)

    suffix = []
    cursor = expanded
    until File.exist?(cursor)
      parent = File.dirname(cursor)
      break if parent == cursor

      suffix.unshift(File.basename(cursor))
      cursor = parent
    end

    base = File.exist?(cursor) ? File.realpath(cursor) : cursor
    File.join(base, *suffix)
  rescue SystemCallError
    expanded
  end

  def render_rollup(start_date, end_date, cleaned_entries)
    sections = [
      "# Journal Transcript Rollup: #{start_date} to #{end_date}",
      "- Entries: #{cleaned_entries.length}"
    ]

    cleaned_entries.each do |entry, transcript|
      header = "## #{entry.date} — #{entry.recording_id}"
      sections << (transcript.empty? ? header : "#{header}\n\n#{transcript}")
    end

    sections.join("\n\n")
  end

  def atomic_write(destination, content)
    directory = File.dirname(destination)

    begin
      FileUtils.mkdir_p(directory)
    rescue SystemCallError => e
      raise Error, "Could not create output directory #{directory}: #{e.message}"
    end

    temp_path = nil
    begin
      Tempfile.create([".#{File.basename(destination)}-", '.tmp'], directory) do |tempfile|
        temp_path = tempfile.path
        tempfile.binmode
        tempfile.write(content)
        tempfile.flush
        tempfile.fsync
        tempfile.close
        File.rename(temp_path, destination)
        temp_path = nil
      end
    rescue SystemCallError, IOError => e
      raise Error, "Could not write rollup to #{destination}: #{e.message}"
    ensure
      begin
        File.unlink(temp_path) if temp_path && File.exist?(temp_path)
      rescue SystemCallError
        # Preserve the original error; Tempfile will also attempt cleanup.
      end
    end
  end
end

if __FILE__ == $PROGRAM_NAME
  options = {
    voice_notes_root: RollupGenerator::DEFAULT_VOICE_NOTES_ROOT
  }

  parser = OptionParser.new do |opts|
    opts.banner = 'Usage: ruby scripts/generate_rollup.rb --start-date YYYY-MM-DD --end-date YYYY-MM-DD [options]'

    opts.on('--start-date DATE', 'Inclusive start date (YYYY-MM-DD)') do |value|
      options[:start_date] = value
    end
    opts.on('--end-date DATE', 'Inclusive end date (YYYY-MM-DD)') do |value|
      options[:end_date] = value
    end
    opts.on('--voice-notes-root PATH', 'VoiceNotes output root') do |value|
      options[:voice_notes_root] = value
    end
    opts.on('--output PATH', 'Rollup Markdown output path') do |value|
      options[:output] = value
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

    output_path = if options[:output]
                    File.expand_path(options[:output])
                  else
                    File.expand_path("journal-rollup-#{start_date}_to_#{end_date}.md", Dir.pwd)
                  end

    generator = RollupGenerator.new(
      voice_notes_root: File.expand_path(options[:voice_notes_root]),
      prompt_path: RollupGenerator::DEFAULT_PROMPT_PATH,
      global_context_path: RollupGenerator::DEFAULT_GLOBAL_CONTEXT_PATH
    )
    result = generator.generate(
      start_date: start_date,
      end_date: end_date,
      output_path: output_path
    )

    puts "Output: #{result.path}"
    puts "Entries: #{result.entry_count}"
    puts "Words: #{result.word_count}"
    puts "Bytes: #{result.byte_count}"
    puts "Global context included: #{result.global_context_included ? 'yes' : 'no'}"
  rescue OptionParser::ParseError, RollupGenerator::Error => e
    warn "Error: #{e.message}"
    warn parser
    exit 1
  end
end
