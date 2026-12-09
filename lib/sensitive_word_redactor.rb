# frozen_string_literal: true

class SensitiveWordRedactor
  DEFAULT_WORDS_PATH = File.expand_path(
    '~/Library/Application Support/VoiceNotesPipeline/sensitive_words.txt'
  )

  class Error < StandardError; end

  attr_reader :count

  def self.from_file(path = nil, required: !path.nil?)
    target = File.expand_path(path || DEFAULT_WORDS_PATH)
    new(load_words(target, required: required))
  end

  def self.load_words(path, required: false)
    target = File.expand_path(path)
    status = file_status(target)
    return [] if status == :missing && !required
    raise Error, 'Sensitive-word list must be a readable regular file' unless status == :readable

    raw = begin
      File.binread(target)
    rescue SystemCallError, IOError
      raise Error, 'Could not read Sensitive-word list'
    end

    raw.force_encoding(Encoding::UTF_8)
    unless raw.valid_encoding? && !raw.include?("\u0000")
      raise Error, 'Sensitive-word list must be valid UTF-8 text'
    end

    raw.delete_prefix("\uFEFF")
       .split(/\r\n|[\r\n]/)
       .map { |line| trim_space(line) }
       .reject(&:empty?)
  end

  def self.file_status(path)
    File.lstat(path) # Distinguish a missing file from a dangling symlink.
    File.file?(path) && File.readable?(path) ? :readable : :unreadable
  rescue Errno::ENOENT
    :missing
  rescue SystemCallError
    :unreadable
  end

  def self.trim_space(text)
    text.gsub(/\A[[:space:]]+|[[:space:]]+\z/, '')
  end

  def initialize(terms = [])
    @count = 0
    return if terms.empty?

    alternatives = terms.uniq.sort_by { |term| [-term.length, term] }.map { |term| Regexp.escape(term) }
    @pattern = Regexp.new("(?<![[:alnum:]_])(?:#{alternatives.join('|')})(?![[:alnum:]_])", Regexp::IGNORECASE)
  rescue RegexpError
    raise Error, 'Could not compile the sensitive-word filter'
  end

  def redact(text)
    return text unless @pattern

    text.gsub(@pattern) do
      @count += 1
      '[REDACTED]'
    end
  end

  def redact_and_verify(text)
    redacted = redact(text)
    verify!(redacted)
    redacted
  end

  def speaker(label, aliases)
    return label unless @pattern && @pattern.match?("#{label}:")

    @count += 1
    aliases[label.downcase(:fold)] ||= "[SPEAKER_#{speaker_suffix(aliases.length)}]"
  end

  def verify!(text)
    return unless @pattern && @pattern.match?(text)

    raise Error, 'Sensitive-word verification failed; no output was written'
  end

  private

  def speaker_suffix(index)
    suffix = (65 + index % 26).chr
    index < 26 ? suffix : speaker_suffix(index / 26 - 1) + suffix
  end
end
