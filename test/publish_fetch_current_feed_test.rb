# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require 'stringio'
require_relative '../publish_to_spotify'

# fetch_current_feed decides which feed.xml to build on. R2 access is stubbed by
# redefining the top-level helpers in this dedicated test process, so no real R2
# or external feed repo is touched.

def feed_xml(*guids)
  items = guids.map { |g| "<item><title>#{g}</title><guid isPermaLink=\"false\">#{g}</guid></item>" }.join
  <<~XML
    <?xml version="1.0" encoding="UTF-8"?>
    <rss version="2.0"><channel>
    <title>T</title><description>D</description><link>https://ex.com</link>
    #{items}
    </channel></rss>
  XML
end

$remote_feed = nil
$remote_exists = true
$download_ok = true

def r2_object_exists?(_key, _config)
  $remote_exists
end

def r2_download(_key, local_path, _config)
  return false unless $download_ok

  File.write(local_path, $remote_feed)
  true
end

class FetchCurrentFeedTest < Minitest::Test
  CONFIG = { 'r2' => { 'bucket' => 'b', 'account_id' => 'a', 'public_base_url' => 'https://cdn.example.com' } }.freeze

  def setup
    $remote_feed = feed_xml('ep1.mp3')
    $remote_exists = true
    $download_ok = true
  end

  def test_creates_local_from_r2_when_missing
    Dir.mktmpdir do |dir|
      local = File.join(dir, 'feed.xml')
      quietly { fetch_current_feed(CONFIG, local) }
      assert_equal $remote_feed, File.read(local)
      assert_no_tmp(dir)
    end
  end

  # 受け入れ条件: 2 回目の --no-publish でステージ済み回が消えない
  def test_staged_item_survives_second_no_publish
    Dir.mktmpdir do |dir|
      local = File.join(dir, 'feed.xml')
      File.write(local, feed_xml('ep1.mp3'))

      first = quietly { prepare_feed(CONFIG, local) }
      append_item(first[:doc], title: 'Staged', description: 'd', pub_date: Time.now,
                               guid: 'ep2.mp3', mp3_url: 'https://cdn.example.com/ep2.mp3',
                               mp3_size: 1, duration_sec: 1)
      write_feed(first[:doc], local)

      second = quietly { prepare_feed(CONFIG, local) }
      assert_equal Set['ep1.mp3', 'ep2.mp3'], second[:guids]
      assert_no_tmp(dir)
    end
  end

  def test_keeps_local_edits_when_episodes_match
    Dir.mktmpdir do |dir|
      local = File.join(dir, 'feed.xml')
      edited = feed_xml('ep1.mp3').sub('<title>ep1.mp3</title>', '<title>手直し済み</title>')
      File.write(local, edited)
      quietly { fetch_current_feed(CONFIG, local) }
      assert_equal edited, File.read(local)
    end
  end

  def test_replaces_stale_local_and_keeps_mode_and_symlink
    Dir.mktmpdir do |dir|
      real = File.join(dir, 'real.xml')
      File.write(real, feed_xml('ep1.mp3'))
      File.chmod(0o640, real)
      link = File.join(dir, 'feed.xml')
      File.symlink(real, link)
      $remote_feed = feed_xml('ep1.mp3', 'ep2.mp3')

      quietly { fetch_current_feed(CONFIG, link) }
      assert File.symlink?(link)
      assert_equal $remote_feed, File.read(real)
      assert_equal 0o640, File.stat(real).mode & 0o7777
      assert_no_tmp(dir)
    end
  end

  def test_creates_target_through_dangling_symlink
    Dir.mktmpdir do |dir|
      real = File.join(dir, 'real.xml')
      link = File.join(dir, 'feed.xml')
      File.symlink('real.xml', link)
      $remote_feed = feed_xml('ep1.mp3')

      quietly { fetch_current_feed(CONFIG, link) }
      assert File.symlink?(link)
      assert File.exist?(real)
      assert_equal $remote_feed, File.read(real)
      assert_no_tmp(dir)
    end
  end

  def test_diverged_feeds_abort_without_touching_local
    Dir.mktmpdir do |dir|
      local = File.join(dir, 'feed.xml')
      original = feed_xml('ep1.mp3', 'staged.mp3')
      File.write(local, original)
      $remote_feed = feed_xml('ep1.mp3', 'other.mp3')

      _out, err = capture_io do
        assert_raises(SystemExit) { fetch_current_feed(CONFIG, local) }
      end
      assert_match(/diverged/, err)
      assert_equal original, File.read(local)
      assert_no_tmp(dir)
    end
  end

  def test_download_failure_aborts_without_touching_local
    Dir.mktmpdir do |dir|
      local = File.join(dir, 'feed.xml')
      File.write(local, feed_xml('ep1.mp3', 'staged.mp3'))
      $download_ok = false
      capture_io { assert_raises(SystemExit) { fetch_current_feed(CONFIG, local) } }
      assert_equal feed_xml('ep1.mp3', 'staged.mp3'), File.read(local)
      assert_no_tmp(dir)
    end
  end

  def test_missing_remote_feed_aborts
    Dir.mktmpdir do |dir|
      $remote_exists = false
      capture_io { assert_raises(SystemExit) { fetch_current_feed(CONFIG, File.join(dir, 'feed.xml')) } }
    end
  end

  private

  def quietly(&block)
    result = nil
    capture_io { result = block.call }
    result
  end

  def assert_no_tmp(dir)
    assert_empty Dir.glob(File.join(dir, '*.tmp'))
  end
end
