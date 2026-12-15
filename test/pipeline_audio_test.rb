# frozen_string_literal: true

require 'minitest/autorun'
require 'rbconfig'
require_relative '../pipeline'

class PipelineAudioTest < Minitest::Test
  def setup
    skip 'Requires Homebrew ffmpeg and ffprobe' unless [FFMPEG, FFPROBE].all? { |path| File.executable?(path) }

    @temp = Dir.mktmpdir('pipeline-audio-test-')
    @original_constants = {}
    %i[VOICE_MEMOS_DIR INBOX_DIR TMP_DIR LOGS_DIR JOURNALS_ROOT DISCUSSIONS_ROOT].each do |name|
      path = File.join(@temp, name.to_s)
      FileUtils.mkdir_p(path)
      replace_constant(name, path)
    end
    replace_constant(:PIPELINE_LOG, File.join(LOGS_DIR, 'pipeline.log'))
    replace_constant(:ERRORS_LOG, File.join(LOGS_DIR, 'errors.log'))
    replace_constant(:CLOUD_RECORDINGS_DB, File.join(VOICE_MEMOS_DIR, 'CloudRecordings.db'))
    replace_constant(:JOURNAL_FOLDER_UUIDS, ['journal'])
    replace_constant(:DISCUSSION_FOLDER_UUIDS, ['discussion'])
    replace_constant(:MACWHISPER_CLI, make_fake_macwhisper)

    run_command('sqlite3', CLOUD_RECORDINGS_DB, <<~SQL)
      CREATE TABLE ZFOLDER (Z_PK INTEGER PRIMARY KEY, ZUUID TEXT);
      INSERT INTO ZFOLDER VALUES (1, 'journal'), (2, 'discussion');
      CREATE TABLE ZCLOUDRECORDING (ZPATH TEXT, ZUNIQUEID TEXT, ZFOLDER INTEGER, ZCUSTOMLABEL TEXT, ZEVICTIONDATE);
    SQL
  end

  def teardown
    @original_constants&.each do |name, value|
      Object.send(:remove_const, name)
      Object.const_set(name, value)
    end
    FileUtils.remove_entry(@temp) if @temp
  end

  def test_ingests_mono_stereo_and_spatial_memos_and_produces_mono_archives
    mono = memo_path('MONO.m4a', 1)
    stereo = memo_path('STEREO.m4a', 1)
    spatial = memo_path('SPATIAL.qta', 2)
    encode(mono, 'sine=frequency=440:duration=0.2', '-c:a', 'aac')
    encode(stereo, 'aevalsrc=0.2*sin(2*PI*440*t)|0.2*sin(2*PI*660*t):d=0.2', '-c:a', 'alac')
    make_spatial(spatial, fallback: true)
    originals = [mono, stereo, spatial].to_h { |path| [path, File.binread(path)] }

    capture_subprocess_io do
      assert copy_new_recordings
      assert_equal originals.keys.map { |p| File.basename(p) }.sort, Dir.children(INBOX_DIR).sort
      assert process_recordings
    end

    [[JOURNALS_ROOT, 'recordings/12h04-MONO', '--no-speakers'],
     [JOURNALS_ROOT, 'recordings/12h04-STEREO', '--no-speakers'],
     [DISCUSSIONS_ROOT, '12h04-SPATIAL', '--speakers']].each do |root, subdir, speakers_flag|
      output = File.join(root, '2026-01-25', subdir)
      assert_equal "#{speakers_flag}\n", File.read(File.join(output, 'transcript.txt'))
      stream = probe(File.join(output, 'audio.opus')).fetch(0)
      assert_equal ['opus', 1], stream.values_at('codec_name', 'channels')
    end
    originals.each { |path, bytes| assert_equal bytes, File.binread(path) }
    assert_empty Dir.children(INBOX_DIR)
    assert_empty Dir.children(TMP_DIR)
  end

  def test_downmix_uses_both_channels_at_half_gain
    stereo = File.join(@temp, 'stereo.m4a')
    encode(stereo, 'aevalsrc=0.4*lt(t\,0.1)|0.6*gte(t\,0.1):s=48000:d=0.2', '-c:a', 'alac')

    capture_subprocess_io do
      assert with_mono_audio(stereo) { |mono|
        assert_equal 1, probe(mono).fetch(0).fetch('channels')
        samples = run_command(FFMPEG, '-v', 'error', '-i', mono, '-f', 's16le', '-').unpack('s<*')
        assert_in_delta 0.2, samples.fetch(2400) / 32768.0, 0.0001 # Left channel only
        assert_in_delta 0.3, samples.fetch(7200) / 32768.0, 0.0001 # Right channel only
        true
      }
    end
    assert_empty Dir.children(TMP_DIR)
  end

  def test_spatial_without_fallback_leaves_the_inbox_copy_for_retry
    spatial = memo_path('NOFALLBACK.qta', 1)
    make_spatial(spatial, fallback: false)

    capture_subprocess_io do
      assert copy_new_recordings
      assert process_recordings
    end

    assert_equal [File.basename(spatial)], Dir.children(INBOX_DIR)
    assert_empty Dir.children(TMP_DIR)
    assert_empty Dir.glob(File.join(JOURNALS_ROOT, '**', '{audio.opus,transcript.txt}'))
    assert_match(/no stereo AAC fallback/, File.read(ERRORS_LOG))
  end

  def test_failed_archive_encoding_does_not_publish_a_partial_file
    archive_dir = FileUtils.mkdir(File.join(@temp, 'archive')).first
    archive = File.join(archive_dir, 'audio.opus')

    capture_subprocess_io { refute archive_audio(File.join(@temp, 'missing.wav'), archive) }

    assert_empty Dir.children(archive_dir)
    assert_match(/Audio archival failed/, File.read(ERRORS_LOG))
  end

  def test_rebuild_transcribes_legacy_stereo_archives_in_mono_without_changing_them
    archive = File.join(@temp, 'audio.opus')
    encode(archive, 'aevalsrc=0.2*sin(2*PI*440*t)|0.2*sin(2*PI*660*t):d=0.2', '-c:a', 'libopus')
    original = File.binread(archive)
    transcript = File.join(@temp, 'transcript.txt')

    capture_subprocess_io { assert ensure_transcript(transcript, archive, is_discussion: true) }

    assert_equal "--speakers\n", File.read(transcript)
    assert_equal original, File.binread(archive)
    assert_empty Dir.children(TMP_DIR)
  end

  private

  def replace_constant(name, value)
    @original_constants[name] = Object.send(:remove_const, name)
    Object.const_set(name, value)
  end

  def memo_path(suffix, folder)
    name = "20260125 120414-#{suffix}"
    run_command('sqlite3', CLOUD_RECORDINGS_DB, "INSERT INTO ZCLOUDRECORDING (ZPATH, ZFOLDER) VALUES ('#{name}', #{folder});")
    File.join(VOICE_MEMOS_DIR, name)
  end

  def make_fake_macwhisper
    path = File.join(@temp, 'fake-mw')
    File.write(path, <<~RUBY)
      #!#{RbConfig.ruby}
      require 'json'
      file = ARGV.last
      abort 'Expected mono WAV' unless File.extname(file) == '.wav'
      probe = IO.popen([#{FFPROBE.inspect}, '-v', 'error', '-show_streams', '-of', 'json', file], &:read)
      streams = JSON.parse(probe).fetch('streams')
      abort 'Expected one mono stream' unless streams.size == 1 && streams.first['channels'] == 1
      puts ARGV.fetch(1)
    RUBY
    File.chmod(0o700, path)
    path
  end

  def make_spatial(path, fallback:)
    args = ['-f', 'lavfi', '-i', 'anullsrc=cl=quad:d=0.2']
    if fallback
      args += ['-f', 'lavfi', '-i', 'aevalsrc=0.2*sin(2*PI*440*t)|0.2*sin(2*PI*660*t):d=0.2',
               '-map', '0:a', '-map', '1:a', '-c:a:1', 'aac',
               '-disposition:a:0', 'default', '-disposition:a:1', '0']
    end
    run_command(FFMPEG, '-v', 'error', *args, '-c:a:0', 'alac', '-f', 'mov', path)
    # Simulate an APAC stream without needing an Apple encoder or real recordings.
    # The first track is deliberately undecodable; only the AAC track is usable.
    data = File.binread(path)
    assert data.sub!(/(stsd.{12})alac/m, '\1apac')
    File.binwrite(path, data)
  end

  def encode(path, source, *options)
    run_command(FFMPEG, '-v', 'error', '-f', 'lavfi', '-i', source, *options, path)
  end

  def probe(path)
    JSON.parse(run_command(FFPROBE, '-v', 'error', '-show_streams', '-of', 'json', path)).fetch('streams')
  end

  def run_command(*command)
    stdout, stderr, status = Open3.capture3(*command, binmode: true)
    assert status.success?, "#{command.join(' ')} failed: #{stderr}"
    stdout
  end
end
