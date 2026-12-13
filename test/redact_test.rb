#!/usr/bin/env ruby
# frozen_string_literal: true

require 'date'
require 'fileutils'
require 'json'
require 'minitest/autorun'
require 'open3'
require 'rbconfig'
require 'stringio'
require 'tmpdir'

require_relative '../lib/sensitive_word_redactor'
require_relative '../scripts/generate_rollup'
require_relative '../scripts/launch_analysis'
require_relative '../scripts/redact'

class SensitiveWordRedactorTest < Minitest::Test
  RUBY = RbConfig.ruby
  REDACT_SCRIPT = File.expand_path('../scripts/redact.rb', __dir__)
  SETTINGS_TEMPLATE = File.expand_path('../config/pi/settings.json', __dir__)

  def setup
    @tmp = Dir.mktmpdir('redact-test-')
  end

  def teardown
    FileUtils.rm_rf(@tmp)
  end

  def test_redactor_handles_case_unicode_regex_metachars_and_word_boundaries
    words_file = write_file('words.txt', "  Alice \n\nCafé\nC++\na.b\nBob Smith\n")
    redactor = SensitiveWordRedactor.from_file(words_file)

    input = "ALICE met bob smith at Café to write C++ (a.b != axb). Wonderland and Malice stay."
    output = redactor.redact_and_verify(input)

    assert_equal '[REDACTED] met [REDACTED] at [REDACTED] to write [REDACTED] ([REDACTED] != axb). Wonderland and Malice stay.', output
    assert_equal 5, redactor.count
  end

  def test_redactor_missing_default_returns_empty_but_explicit_missing_fails_closed
    missing = File.join(@tmp, 'does_not_exist.txt')

    optional = SensitiveWordRedactor.from_file(missing, required: false)
    assert_equal 'Hello Alice', optional.redact('Hello Alice')
    assert_equal 0, optional.count

    assert_raises(SensitiveWordRedactor::Error) do
      SensitiveWordRedactor.from_file(missing, required: true)
    end
  end

  def test_cli_file_input_with_words_override_preserves_multiline_and_source
    words_file = write_file('words.txt', "Alice\nCafé\n")
    source_text = "Line 1: Alice visited Café.\nLine 2: Malice is untouched.\n"
    input_file = write_file('note.md', source_text)

    stdout, stderr, status = Open3.capture3(RUBY, REDACT_SCRIPT, '--words', words_file, input_file)

    assert status.success?, "Expected success, stderr: #{stderr}"
    assert_equal '', stderr
    assert_equal "Line 1: [REDACTED] visited [REDACTED].\nLine 2: Malice is untouched.\n", stdout
    assert_equal source_text, File.read(input_file)
  end

  def test_cli_stdin_piping_and_dash_argument
    words_file = write_file('words.txt', "SecretProject\nC++\n")
    input = "Working on SecretProject in C++ today.\nSecond line with secretproject!\n"

    stdout, stderr, status = Open3.capture3(RUBY, REDACT_SCRIPT, '--words', words_file, stdin_data: input)
    assert status.success?, "STDIN piping failed: #{stderr}"
    assert_equal "Working on [REDACTED] in [REDACTED] today.\nSecond line with [REDACTED]!\n", stdout

    stdout_dash, stderr_dash, status_dash = Open3.capture3(RUBY, REDACT_SCRIPT, '--words', words_file, '-', stdin_data: input)
    assert status_dash.success?, "Dash STDIN failed: #{stderr_dash}"
    assert_equal stdout, stdout_dash
  end

  def test_cli_fails_closed_on_missing_words_or_input_file
    missing_words = File.join(@tmp, 'missing_words.txt')
    stdout, stderr, status = Open3.capture3(RUBY, REDACT_SCRIPT, '--words', missing_words, stdin_data: 'hello')
    refute status.success?
    assert_equal '', stdout
    assert_match(/Error:/, stderr)

    words_file = write_file('words.txt', "Alice\n")
    missing_input = File.join(@tmp, 'missing_input.txt')
    stdout2, stderr2, status2 = Open3.capture3(RUBY, REDACT_SCRIPT, '--words', words_file, missing_input)
    refute status2.success?
    assert_equal '', stdout2
    assert_match(/Error:/, stderr2)
  end

  def test_parity_with_rollup_generator
    words_file = write_file('words.txt', "Alice\nCafé\nC++\na.b\nBob Smith\n")
    raw_transcript = "Alice met Bob Smith at Café to discuss C++ and a.b (not axb or Malice)."

    # 1. Run via standalone scripts/redact.rb
    cli_out, cli_err, cli_status = Open3.capture3(
      RUBY, REDACT_SCRIPT, '--words', words_file, stdin_data: raw_transcript
    )
    assert cli_status.success?, "redact.rb failed: #{cli_err}"

    # 2. Run via RollupGenerator on identical synthetic journal transcript
    vn_root = File.join(@tmp, 'VoiceNotes')
    rec_dir = File.join(vn_root, 'journals/2026-03-10/recordings/08h30-PARITY')
    FileUtils.mkdir_p(rec_dir)
    File.write(File.join(rec_dir, 'transcript.txt'), raw_transcript)

    prompt_file = write_file('prompt.txt', 'Analyze the corpus.')
    snapshot_root = File.join(@tmp, 'snapshots')

    generator = RollupGenerator.new(
      voice_notes_root: vn_root,
      prompt_path: prompt_file,
      global_context_path: File.join(@tmp, 'no_global_context.txt'),
      sensitive_words_path: words_file,
      snapshot_root: snapshot_root
    )
    result = generator.generate(
      start_date: Date.new(2026, 3, 10),
      end_date: Date.new(2026, 3, 10),
      include_global_context: false
    )

    corpus = File.read(result.path)
    entry_body = corpus[/<entry id="journal:2026-03-10:08h30-PARITY"[^>]*>\n(.*?)\n<\/entry>/m, 1]
    assert_equal cli_out, entry_body
  end

  def test_quiet_startup_in_template_and_launcher_agent_dir
    template = JSON.parse(File.read(SETTINGS_TEMPLATE))
    assert_equal true, template['quietStartup']
    assert_equal false, template.dig('compaction', 'enabled')

    # Fresh agent dir gets quietStartup: true from template
    fresh_agent = File.join(@tmp, 'fresh-pi')
    snap_dir = File.join(@tmp, 'snap')
    FileUtils.mkdir_p(snap_dir)
    launcher = JournalAnalysisLauncher.new(['--adhoc', '--agent-dir', fresh_agent])
    launcher.send(:prepare_agent_dir, snap_dir)
    fresh_settings = JSON.parse(File.read(File.join(fresh_agent, 'settings.json')))
    assert_equal true, fresh_settings['quietStartup']
    assert_equal false, fresh_settings.dig('compaction', 'enabled')

    # Existing agent dir without quietStartup gets backfilled to true
    legacy_agent = File.join(@tmp, 'legacy-pi')
    FileUtils.mkdir_p(legacy_agent)
    File.write(File.join(legacy_agent, 'settings.json'), JSON.generate({ 'compaction' => { 'enabled' => false } }))
    launcher2 = JournalAnalysisLauncher.new(['--adhoc', '--agent-dir', legacy_agent])
    launcher2.send(:prepare_agent_dir, snap_dir)
    legacy_settings = JSON.parse(File.read(File.join(legacy_agent, 'settings.json')))
    assert_equal true, legacy_settings['quietStartup']

    # Existing agent dir with explicit quietStartup value is preserved
    custom_agent = File.join(@tmp, 'custom-pi')
    FileUtils.mkdir_p(custom_agent)
    File.write(
      File.join(custom_agent, 'settings.json'),
      JSON.generate({ 'compaction' => { 'enabled' => false }, 'quietStartup' => 'header' })
    )
    launcher3 = JournalAnalysisLauncher.new(['--adhoc', '--agent-dir', custom_agent])
    launcher3.send(:prepare_agent_dir, snap_dir)
    custom_settings = JSON.parse(File.read(File.join(custom_agent, 'settings.json')))
    assert_equal 'header', custom_settings['quietStartup']
  end

  def test_launcher_preserves_editor_and_visual_env_and_path
    fake_bin = File.join(@tmp, 'editor-bin')
    FileUtils.mkdir_p(fake_bin)
    fake_editor = File.join(fake_bin, 'myeditor')
    File.write(fake_editor, "#!/bin/sh\nexit 0\n")
    File.chmod(0o755, fake_editor)

    orig = { 'EDITOR' => ENV['EDITOR'], 'VISUAL' => ENV['VISUAL'], 'PATH' => ENV['PATH'] }
    begin
      ENV['EDITOR'] = 'myeditor -nw'
      ENV['VISUAL'] = 'myeditor --wait'
      ENV['PATH'] = "#{fake_bin}:#{orig['PATH']}"

      launcher = JournalAnalysisLauncher.new(['--adhoc', '--agent-dir', File.join(@tmp, 'pi')])
      env = launcher.send(:build_sanitized_env, File.join(@tmp, 'pi'), { 'XAI_API_KEY' => 'k' })

      assert_equal 'myeditor -nw', env['EDITOR']
      assert_equal 'myeditor --wait', env['VISUAL']
      assert_includes env['PATH'].split(File::PATH_SEPARATOR), fake_bin
    ensure
      orig.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
    end
  end

  def test_discussion_standalone_speaker_headers_normalize_to_turns
    vn_root = File.join(@tmp, 'VoiceNotes')
    rec_dir = File.join(vn_root, 'discussions/2026-03-10/14h00-CHAT01')
    FileUtils.mkdir_p(rec_dir)
    File.write(File.join(rec_dir, 'transcript.txt'), <<~TXT)
      Speaker 1
      Okay.

      Speaker 2
      But like I think ultimately like if I'm happy we're talking about it.

      Speaker 1
      Good.
    TXT

    rec_dir2 = File.join(vn_root, 'discussions/2026-03-10/15h00-CHAT02')
    FileUtils.mkdir_p(rec_dir2)
    File.write(File.join(rec_dir2, 'transcript.txt'), <<~TXT)
      Alice
      First line.
      Second line.

      Bob Smith
      Sounds good, Alice.
    TXT

    rec_dir3 = File.join(vn_root, 'discussions/2026-03-10/16h00-CHAT03')
    FileUtils.mkdir_p(rec_dir3)
    File.write(File.join(rec_dir3, 'transcript.txt'), <<~TXT)
      [00:12] Speaker 1
      Hello there.

      Speaker 2 [00:15]
      Hi back.
    TXT

    words_file = write_file('words.txt', "Alice\n")
    prompt_file = write_file('prompt.txt', 'Analyze the corpus.')
    generator = RollupGenerator.new(
      voice_notes_root: vn_root,
      prompt_path: prompt_file,
      global_context_path: File.join(@tmp, 'no_global_context.txt'),
      sensitive_words_path: words_file,
      snapshot_root: File.join(@tmp, 'snapshots')
    )
    result = generator.generate(
      start_date: Date.new(2026, 3, 10),
      end_date: Date.new(2026, 3, 10),
      recording_type: 'discussions',
      include_global_context: false
    )

    corpus = File.read(result.path)
    chat1 = corpus[/<entry id="discussion:2026-03-10:14h00-CHAT01"[^>]*>\n(.*?)\n<\/entry>/m, 1]
    assert_equal(
      "Speaker 1: Okay.\nSpeaker 2: But like I think ultimately like if I'm happy we're talking about it.\nSpeaker 1: Good.",
      chat1
    )

    chat2 = corpus[/<entry id="discussion:2026-03-10:15h00-CHAT02"[^>]*>\n(.*?)\n<\/entry>/m, 1]
    assert_equal(
      "[SPEAKER_A]: First line. Second line.\nBob Smith: Sounds good, [REDACTED].",
      chat2
    )

    chat3 = corpus[/<entry id="discussion:2026-03-10:16h00-CHAT03"[^>]*>\n(.*?)\n<\/entry>/m, 1]
    assert_equal(
      "[00:12] Speaker 1: Hello there.\n[00:15] Speaker 2: Hi back.",
      chat3
    )
  end

  private

  def write_file(name, content)
    path = File.join(@tmp, name)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
    path
  end
end
