#!/usr/bin/env ruby
# frozen_string_literal: true

require 'optparse'
require_relative '../lib/sensitive_word_redactor'

class RedactCLI
  class Error < StandardError; end

  def self.sanitize_utf8(value)
    text = value.to_s.dup
    text.force_encoding(Encoding::UTF_8)
    text = text.scrub('')
    text.delete("\u0000")
  end

  def self.run(argv, stdin: $stdin, stdout: $stdout, stderr: $stderr)
    options = { words_path: nil }

    parser = OptionParser.new do |opts|
      opts.banner = 'Usage: ruby scripts/redact.rb [--words PATH] [FILE]'
      opts.on('-w', '--words PATH', 'Sensitive-word list (default: ~/Library/Application Support/VoiceNotesPipeline/sensitive_words.txt)') do |value|
        options[:words_path] = value
      end
      opts.on('-h', '--help', 'Show this help') do
        stdout.puts opts
        return 0
      end
    end

    args = parser.parse(argv)
    if args.length > 1
      raise OptionParser::InvalidArgument, "unexpected arguments: #{args.drop(1).join(' ')}"
    end

    redactor = SensitiveWordRedactor.from_file(options[:words_path])
    raw_input = read_input(args.first, stdin)
    redacted = redactor.redact_and_verify(sanitize_utf8(raw_input))
    stdout.write(redacted)
    0
  rescue OptionParser::ParseError, SensitiveWordRedactor::Error, Error => e
    stderr.puts "Error: #{e.message}"
    1
  end

  def self.read_input(path, stdin)
    return stdin.read.to_s if path.nil? || path == '-'

    expanded = File.expand_path(path)
    unless File.file?(expanded) && File.readable?(expanded)
      raise Error, "Input file is missing or unreadable: #{path}"
    end

    File.binread(expanded)
  rescue SystemCallError, IOError
    raise Error, "Could not read input file: #{path}"
  end
end

exit RedactCLI.run(ARGV) if __FILE__ == $PROGRAM_NAME
