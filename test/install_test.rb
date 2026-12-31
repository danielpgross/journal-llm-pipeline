# frozen_string_literal: true

require 'fileutils'
require 'minitest/autorun'
require 'open3'
require 'tmpdir'

class InstallTest < Minitest::Test
  def test_installed_launcher_runs_the_checkout_and_returns_rubys_exit_status
    skip 'Requires macOS and Zig' unless RUBY_PLATFORM.include?('darwin') && system('zig', 'version', out: File::NULL)

    Dir.mktmpdir('pipeline-install-') do |home|
      env = { 'HOME' => home }
      support = File.join(home, 'Library/Application Support')
      FileUtils.mkdir_p(support)

      # Stand in for Ruby so the test never runs the pipeline on real recordings.
      ruby = File.join(home, '.rubies/ruby-current/bin/ruby')
      FileUtils.mkdir_p(File.dirname(ruby))
      File.write(ruby, <<~'SH')
        #!/bin/sh
        echo "$1"
        exit 42
      SH
      File.chmod(0o755, ruby)

      installer = File.expand_path('../install.sh', __dir__)
      output, status = Open3.capture2e(env, '/bin/zsh', '-f', installer)
      assert status.success?, output

      launcher = File.join(support, 'VoiceNotesPipeline.app/Contents/MacOS/VoiceNotesPipeline')
      stdout, stderr, status = Open3.capture3(env, [launcher, launcher])
      assert_equal 42, status.exitstatus, stderr
      assert_equal File.realpath('../pipeline.rb', __dir__), File.realpath(stdout.chomp)
    end
  end
end
