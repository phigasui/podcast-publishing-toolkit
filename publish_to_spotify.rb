# frozen_string_literal: true

require 'date'
require 'erb'
require 'fileutils'
require 'json'
require 'open3'
require 'rexml/document'
require 'set'
require 'time'
require 'uri'
require 'yaml'
require_relative 'lib/podcast_toolkit/agy'
require_relative 'lib/podcast_toolkit/nlm'

# Cloudflare R2 にマスタリング済み MP3 と RSS フィード (feed.xml) をアップロードし、
# Spotify for Creators など RSS ベースの Podcast プラットフォームに配信するためのスクリプト。
#
# 設定:
#   - podcast.yml … チャンネル設定 (R2, 公開 URL, 既存 RSS URL, スケジュール)
#   - .env        … R2 認証情報 (R2_ACCESS_KEY_ID / R2_SECRET_ACCESS_KEY)
#
# 依存: aws CLI, curl, ffprobe（nlm CLI は <name>.meta.json が無い MP3 があるときだけ）
#
# モード:
#   --bootstrap : 既存 RSS を取得してそのまま feed.xml として R2 へアップロード
#                 (Spotify 側で RSS フィード URL を新 URL に差し替える初期セットアップ)
#   <MP3_DIR>   : マスタリング済み MP3 とメタデータからエピソードを追加。メタデータは
#                 generate_episode_metadata.rb が作る <name>.meta.json を優先し、
#                 無ければ NotebookLM の「Podcast 公開用メタデータ」ノートを読む

PODCAST_NOTE_TITLE = PodcastToolkit::Nlm::PODCAST_NOTE_TITLE
DEFAULT_CONFIG_PATH = 'podcast.yml'
DEFAULT_ENV_PATH = '.env'
DEFAULT_LOCAL_FEED_PATH = 'feed.xml'
FEED_KEY_NAME = 'feed.xml'

R2_ENDPOINT_TEMPLATE = 'https://%s.r2.cloudflarestorage.com'
ITUNES_NS = 'http://www.itunes.com/dtds/podcast-1.0.dtd'

SLEEP_BETWEEN = 1

# ---------- env / config ----------

def load_env_file(path)
  return unless File.file?(path)

  File.foreach(path) do |line|
    line = line.strip
    next if line.empty? || line.start_with?('#')

    key, value = line.split('=', 2)
    next unless key && value

    ENV[key] ||= value.gsub(/\A["']|["']\z/, '')
  end
end

def load_config(path)
  unless File.file?(path)
    warn "Error: Config file not found: #{path}"
    warn 'Copy podcast.yml.example to podcast.yml and fill in values.'
    exit 1
  end

  config = YAML.safe_load_file(path) || {}
  validate_config(config, path)
  config
end

def validate_config(config, path)
  required = [
    %w[r2 account_id],
    %w[r2 bucket],
    %w[r2 public_base_url],
    ['existing_rss_url']
  ]
  missing = required.reject { |keys| config.dig(*keys).is_a?(String) && !config.dig(*keys).empty? }
  return if missing.empty?

  warn "Error: Missing keys in #{path}:"
  missing.each { |keys| warn "  - #{keys.join('.')}" }
  exit 1
end

def require_env!(*names)
  missing = names.reject { |n| ENV[n] && !ENV[n].empty? }
  return if missing.empty?

  warn "Error: Missing environment variables: #{missing.join(', ')}"
  warn 'Set them in .env (see .env.example) or in the shell environment.'
  exit 1
end

# ---------- R2 (aws CLI) ----------

def aws_env
  {
    'AWS_ACCESS_KEY_ID' => ENV['R2_ACCESS_KEY_ID'].to_s,
    'AWS_SECRET_ACCESS_KEY' => ENV['R2_SECRET_ACCESS_KEY'].to_s,
    'AWS_DEFAULT_REGION' => 'auto'
  }
end

def r2_endpoint(account_id)
  format(R2_ENDPOINT_TEMPLATE, account_id)
end

def r2_key(config, name)
  prefix = config.dig('r2', 'key_prefix').to_s
  prefix.empty? ? name : "#{prefix.sub(%r{/+\z}, '')}/#{name}"
end

def r2_public_url(config, name)
  base = config.dig('r2', 'public_base_url').sub(%r{/+\z}, '')
  prefix = config.dig('r2', 'key_prefix').to_s.sub(%r{/+\z}, '')
  encoded = ERB::Util.url_encode(name)
  prefix.empty? ? "#{base}/#{encoded}" : "#{base}/#{prefix}/#{encoded}"
end

def r2_upload(local_path, key, config, content_type:)
  bucket = config.dig('r2', 'bucket')
  account_id = config.dig('r2', 'account_id')
  cmd = [
    'aws', 's3', 'cp', local_path, "s3://#{bucket}/#{key}",
    '--endpoint-url', r2_endpoint(account_id),
    '--content-type', content_type
  ]
  _stdout, stderr, status = Open3.capture3(aws_env, *cmd)
  unless status.success?
    warn "  ERROR: aws s3 cp failed for #{key}: #{stderr.strip}"
    return false
  end
  true
end

def r2_object_exists?(key, config)
  bucket = config.dig('r2', 'bucket')
  account_id = config.dig('r2', 'account_id')
  cmd = [
    'aws', 's3api', 'head-object',
    '--bucket', bucket, '--key', key,
    '--endpoint-url', r2_endpoint(account_id)
  ]
  _stdout, _stderr, status = Open3.capture3(aws_env, *cmd)
  status.success?
end

def r2_download(key, local_path, config)
  bucket = config.dig('r2', 'bucket')
  account_id = config.dig('r2', 'account_id')
  cmd = [
    'aws', 's3', 'cp', "s3://#{bucket}/#{key}", local_path,
    '--endpoint-url', r2_endpoint(account_id)
  ]
  _stdout, stderr, status = Open3.capture3(aws_env, *cmd)
  unless status.success?
    warn "  ERROR: aws s3 cp failed for #{key}: #{stderr.strip}"
    return false
  end
  true
end

# ---------- HTTP download ----------

def download_url(url, local_path)
  cmd = ['curl', '-fsSL', url, '-o', local_path]
  _stdout, stderr, status = Open3.capture3(*cmd)
  return true if status.success?

  warn "  ERROR: curl failed for #{url}: #{stderr.strip}"
  false
end

# ---------- ffprobe ----------

def mp3_duration_seconds(path)
  cmd = ['ffprobe', '-v', 'error', '-show_entries', 'format=duration',
         '-of', 'default=noprint_wrappers=1:nokey=1', path]
  stdout, _stderr, status = Open3.capture3(*cmd)
  return nil unless status.success?

  stdout.strip.to_f
end

def format_duration(seconds)
  total = seconds.to_i
  h = total / 3600
  m = (total % 3600) / 60
  s = total % 60
  format('%02d:%02d:%02d', h, m, s)
end

# ---------- NotebookLM ----------

def fetch_filename_to_notebook_id_map
  puts 'Fetching NotebookLM notebooks...'
  stdout, _stderr, status = Open3.capture3('nlm', 'notebook', 'list', '--json')
  return {} unless status.success?

  notebooks = JSON.parse(stdout)
  result = {}
  notebooks.each do |nb|
    next if nb['source_count'].to_i.zero?

    PodcastToolkit::Nlm.audio_source_filenames(nb['id'])&.each do |decoded|
      result[decoded] ||= nb['id']
    end
  end
  puts "  Found #{result.size} audio sources mapped to notebooks"
  result
rescue JSON::ParserError
  {}
end

def fetch_metadata_note_text(notebook_id)
  stdout, _stderr, status = Open3.capture3('nlm', 'note', 'list', notebook_id, '--json')
  return nil unless status.success?

  parsed = JSON.parse(stdout)
  notes = parsed.is_a?(Hash) ? (parsed['notes'] || []) : parsed
  note = notes.find { |n| n.is_a?(Hash) && n['title'] == PODCAST_NOTE_TITLE }
  return nil unless note

  raw = note['content'].to_s
  return raw unless raw.lstrip.start_with?('{')

  answer = nil

  begin
    inner = JSON.parse(raw)
    answer = inner.dig('value', 'answer') || inner['answer']
  rescue JSON::ParserError
    # fall through to regex fallback
  end

  unless answer.is_a?(String)
    # nlm が "sources_used": \[\] や \[1\] のような不正エスケープを返すケースのフォールバック。
    # 取得した生文字列を JSON.parse せず、normalize_literal_escapes に任せる
    # (\[ などは JSON 文字列として無効なエスケープなので JSON.parse は使えない)。
    match = raw.match(/"answer"\s*:\s*"((?:[^"\\]|\\.)*)"/m)
    return nil unless match

    answer = match[1]
  end

  # nlm の一部レスポンスでは改行などが二重エスケープされ \n がリテラル文字として
  # 残るため、改行・タブ・クォートを実体に戻す。
  PodcastToolkit::Nlm.normalize_literal_escapes(answer)
rescue JSON::ParserError
  nil
end

def strip_citations(text)
  text.gsub(/\s*\[\d+(?:\s*[-,\s]\s*\d+)*\]/, '')
end

def parse_metadata(answer)
  return nil unless answer

  cleaned = strip_citations(answer).strip
  match = cleaned.match(/\Aタイトル[:：]\s*(?<title>.+?)\s*\n\s*\n+説明[:：]\s*(?<desc>.+)\z/m)
  return nil unless match

  { title: match[:title].strip, description: match[:desc].strip }
end

# ---------- RSS / feed.xml ----------

def load_feed(path)
  doc = REXML::Document.new(File.read(path))
  channel = doc.root&.elements&.[]('channel')
  raise "No <channel> element in #{path}" unless channel

  doc
end

def existing_guids(doc)
  guids = Set.new
  doc.root.elements.each('channel/item/guid') do |g|
    text = g.text.to_s.strip
    guids.add(text) unless text.empty?
  end
  guids
end

def ensure_itunes_namespace(doc)
  rss = doc.root
  rss.add_namespace('itunes', ITUNES_NS) unless rss.namespaces['itunes']
end

def append_item(doc, title:, description:, pub_date:, guid:, mp3_url:, mp3_size:, duration_sec:)
  channel = doc.root.elements['channel']
  item = REXML::Element.new('item')

  title_el = item.add_element('title')
  title_el.add(REXML::CData.new(title))

  desc_el = item.add_element('description')
  desc_el.add(REXML::CData.new(description))

  item.add_element('pubDate').text = pub_date.rfc2822

  guid_el = item.add_element('guid', 'isPermaLink' => 'false')
  guid_el.text = guid

  item.add_element('enclosure',
                   'url' => mp3_url,
                   'length' => mp3_size.to_s,
                   'type' => 'audio/mpeg')

  item.add_element('itunes:duration').text = format_duration(duration_sec)
  summary_el = item.add_element('itunes:summary')
  summary_el.add(REXML::CData.new(description))
  item.add_element('itunes:explicit').text = 'false'

  first_item = channel.elements['item']
  if first_item
    channel.insert_before(first_item, item)
  else
    channel.add_element(item)
  end
end

MAX_SYMLINK_HOPS = 40

# File.realpath はリンク切れで ENOENT になるため、未作成のリンク先も readlink で辿る。
def resolve_feed_target(path)
  current = path
  MAX_SYMLINK_HOPS.times do
    return File.realpath(current) if File.exist?(current)
    return current unless File.symlink?(current)

    base = File.realpath(File.dirname(current))
    link = File.readlink(current)
    joined = File.absolute_path?(link) ? link : File.join(base, link)
    parent = File.dirname(joined)
    current = if !link.end_with?('/') && File.directory?(parent) && !%w[. ..].include?(File.basename(joined))
                File.join(File.realpath(parent), File.basename(joined))
              else
                joined
              end
  end
  raise Errno::ELOOP, path
end

# 書き込み途中の例外・中断で feed.xml が途中で切れたまま残らないよう、
# 同じディレクトリの一時ファイルに書いてから rename で置き換える。
# feed_path がシンボリックリンク（リンク切れを含む）ならリンク先を置き換え、既存ファイルのパーミッションは引き継ぐ。
def write_feed(doc, path)
  target = resolve_feed_target(path)
  tmp = "#{target}.tmp"
  formatter = REXML::Formatters::Default.new
  begin
    File.open(tmp, 'w') do |f|
      f.write(%(<?xml version="1.0" encoding="UTF-8"?>\n))
      formatter.write(doc.root, f)
      f.write("\n")
    end
    File.chmod(File.stat(target).mode & 0o7777, tmp) if File.exist?(target)
    File.rename(tmp, target)
  ensure
    File.delete(tmp) if File.exist?(tmp)
  end
end

# ---------- modes ----------

# Resolve the local feed.xml path. Honors --feed; otherwise checks podcast.yml's
# feed_path; otherwise defaults to a path next to this script rather than
# CWD-relative, so running from another directory doesn't silently read/write a different feed.xml.
def local_feed_path(options, config = nil, base_dir: __dir__)
  if options[:feed_path] && !options[:feed_path].to_s.empty?
    File.expand_path(options[:feed_path])
  elsif config && config['feed_path'] && !config['feed_path'].to_s.empty?
    raw_path = config['feed_path'].to_s
    expanded = File.expand_path(raw_path, base_dir)
    if !File.exist?(expanded) && raw_path.start_with?('..')
      one_up = File.expand_path(File.join('..', raw_path), base_dir)
      return one_up if File.exist?(one_up)
    end
    expanded
  else
    File.join(base_dir, DEFAULT_LOCAL_FEED_PATH)
  end
end

def run_bootstrap(config, options)
  url = config['existing_rss_url']
  local = local_feed_path(options, config)
  puts "Downloading existing RSS from #{url} ..."
  unless download_url(url, local)
    warn 'Bootstrap failed: could not download existing RSS.'
    exit 1
  end

  feed_key = r2_key(config, FEED_KEY_NAME)
  puts "Uploading feed.xml to s3://#{config.dig('r2', 'bucket')}/#{feed_key} ..."
  unless r2_upload(local, feed_key, config, content_type: 'application/rss+xml; charset=utf-8')
    warn 'Bootstrap failed: could not upload feed.xml to R2.'
    exit 1
  end

  feed_url = r2_public_url(config, FEED_KEY_NAME)
  puts
  puts '=== Bootstrap done ==='
  puts "Feed URL (Spotify for Creators の RSS 差し替え URL): #{feed_url}"
  puts "Local copy: #{File.expand_path(local)}"
end

def run_publish_feed(config, options)
  local = local_feed_path(options, config)
  unless File.file?(local)
    warn "Error: #{local} not found."
    warn 'Run a publish step (with --no-publish to stage) before --publish-feed.'
    exit 1
  end

  feed_key = r2_key(config, FEED_KEY_NAME)
  puts "Uploading #{local} to s3://#{config.dig('r2', 'bucket')}/#{feed_key} ..."
  unless r2_upload(local, feed_key, config, content_type: 'application/rss+xml; charset=utf-8')
    warn 'Failed to upload feed.xml.'
    exit 1
  end

  puts "Feed URL: #{r2_public_url(config, FEED_KEY_NAME)}"
end

# R2 上の feed.xml と手元の feed.xml（local）から、今回のベースにするフィードを決める。
# R2 は公開 URL（CDN キャッシュが挟まりうる）ではなく aws s3 cp で直接取得する。
# 手元が R2 の全エピソードを含むならローカルを優先する（--no-publish でステージした回や
# 手直しを消さないため）。手元が R2 の部分集合なら R2 で置き換え、双方に相手に無い回が
# あるときは上書きせずに止める。
def fetch_current_feed(config, local)
  feed_key = r2_key(config, FEED_KEY_NAME)
  unless r2_object_exists?(feed_key, config)
    warn 'Error: feed.xml does not exist on R2 yet.'
    warn 'Run with --bootstrap first to seed it from the existing RSS.'
    exit 1
  end

  target = resolve_feed_target(local)
  remote_tmp = "#{target}.remote.tmp"
  begin
    puts "Downloading current feed.xml from s3://#{config.dig('r2', 'bucket')}/#{feed_key} ..."
    unless r2_download(feed_key, remote_tmp, config)
      warn 'Failed to fetch current feed.xml.'
      exit 1
    end

    unless File.exist?(local)
      File.rename(remote_tmp, target)
      return
    end

    choose_feed_base!(local, target, remote_tmp)
  ensure
    File.delete(remote_tmp) if File.exist?(remote_tmp)
  end
end

def choose_feed_base!(local, target, remote_tmp)
  local_guids = existing_guids(load_feed(local))
  remote_guids = existing_guids(load_feed(remote_tmp))
  local_only = local_guids - remote_guids
  remote_only = remote_guids - local_guids

  if remote_only.empty?
    if local_only.empty?
      puts "Using local #{File.expand_path(local)} (same episodes as R2)."
    else
      puts "Using local #{File.expand_path(local)}: keeping #{local_only.size} staged item(s) not yet on R2."
    end
  elsif local_only.empty?
    puts "Local #{File.expand_path(local)} is behind R2 (#{remote_only.size} item(s) missing); replacing it with R2's feed.xml."
    File.chmod(File.stat(target).mode & 0o7777, remote_tmp)
    File.rename(remote_tmp, target)
  else
    warn "Error: local #{File.expand_path(local)} and R2 feed.xml have diverged."
    warn "  Only on R2:   #{remote_only.to_a.sort.first(5).join(', ')}#{remote_only.size > 5 ? ', ...' : ''}"
    warn "  Only locally: #{local_only.to_a.sort.first(5).join(', ')}#{local_only.size > 5 ? ', ...' : ''}"
    warn 'Reconcile them by hand (or publish/remove the local copy) and rerun.'
    exit 1
  end
end

def latest_pub_date(doc)
  latest = nil
  unparsed = 0
  doc.root.elements.each('channel/item/pubDate') do |el|
    t = begin
      Time.rfc2822(el.text.to_s.strip)
    rescue ArgumentError
      unparsed += 1
      nil
    end
    latest = t if t && (latest.nil? || t > latest)
  end
  warn "Warning: 解析できない pubDate が #{unparsed} 件あります" if unparsed.positive?
  latest
end

# 新規エピソードの pubDate が既存 feed の最新 pubDate より後になるよう start_date を繰り上げる。
# start_date が古い・毎回同じだと、重複や並びの逆転が起きるため。
def clamp_start_date(start_date_str, interval_days, latest)
  start = Time.parse(start_date_str)
  return start_date_str if latest.nil? || start > latest

  (latest + (interval_days * 86_400)).iso8601
end

def compute_pub_date(start_date_str, interval_days, index)
  start_date = Time.parse(start_date_str)
  start_date + (interval_days * index * 86_400)
end

WEEKDAYS = %w[sun mon tue wed thu fri sat].freeze
DEFAULT_PUBLISH_RULE = { offset_days: 7, weekday: 2, hour: 7, min: 0 }.freeze
PUBLISH_UTC_OFFSET = '+09:00'
# 例: "カタルシス - 2025 06 07 21:30 JST～Recording.mp3"
RECORDING_TIME_PATTERN = /(?<!\d)(\d{4}) (\d{2}) (\d{2}) (\d{2}):(\d{2}) JST/

# 音声ファイル名の収録日時 (JST) を返す。取れなければ nil。
def recording_time_from_filename(filename)
  m = RECORDING_TIME_PATTERN.match(filename.to_s)
  return nil unless m

  y, mo, d = m[1].to_i, m[2].to_i, m[3].to_i
  return nil unless Date.valid_date?(y, mo, d)

  Time.new(y, mo, d, m[4].to_i, m[5].to_i, 0, PUBLISH_UTC_OFFSET)
rescue ArgumentError
  nil
end

# 収録日 + offset_days の、その日より後の最初の weekday (0=日..6=土) の hour:min (+0900)。
# 既定は「収録日 + 7 日の次の火曜 07:00」。+7 日がちょうど火曜なら翌週の火曜になる。
def rule_pub_date(recorded_at, rule = DEFAULT_PUBLISH_RULE)
  base = recorded_at.getlocal(PUBLISH_UTC_OFFSET).to_date + rule[:offset_days]
  date = base + 1
  date += 1 until date.wday == rule[:weekday]
  Time.new(date.year, date.month, date.day, rule[:hour], rule[:min], 0, PUBLISH_UTC_OFFSET)
end

# 設定・CLI の公開ルール (weekday は "tue" など、time は "07:00") を内部表現にする。
def build_publish_rule(config, options)
  cfg = config.dig('schedule', 'publish_rule') || {}
  weekday = options[:weekday] || cfg['weekday']
  time = options[:publish_time] || cfg['time']
  rule = DEFAULT_PUBLISH_RULE.dup
  rule[:offset_days] = Integer(options[:offset_days] || cfg['offset_days'] || rule[:offset_days])
  raise ArgumentError, "offset_days は 0 以上にしてください: #{rule[:offset_days]}" if rule[:offset_days].negative?
  if weekday
    idx = WEEKDAYS.index(weekday.to_s.downcase[0, 3])
    raise ArgumentError, "weekday が不正です: #{weekday}" unless idx

    rule[:weekday] = idx
  end
  if time
    m = /\A(\d{1,2}):(\d{2})\z/.match(time.to_s)
    unless m && m[1].to_i <= 23 && m[2].to_i <= 59
      raise ArgumentError, "time は HH:MM (00:00-23:59、YAML ではクオート) で指定してください: #{time}"
    end

    rule[:hour] = m[1].to_i
    rule[:min] = m[2].to_i
  end
  rule
end

# 1 話の pubDate を決める。[Time, 由来] を返し、決められなければ [nil, nil]。
#   :rule     … 収録日 (ファイル名) からのルール
#   :explicit … CLI の --start-date による従来方式 (明示指定なので収録日より優先)
#   :legacy   … 収録日が取れないときの start_date + interval_days × index へのフォールバック
def decide_pub_date(filename, schedule, index)
  if schedule[:explicit_start]
    return [compute_pub_date(schedule[:start_date], schedule[:interval_days], index), :explicit]
  end

  recorded = recording_time_from_filename(filename)
  return [rule_pub_date(recorded, schedule[:rule]), :rule] if recorded
  return [nil, nil] unless schedule[:start_date]

  [compute_pub_date(schedule[:start_date], schedule[:interval_days], index), :legacy]
end

def upload_episode(mp3_path, mp3_key, config)
  r2_upload(mp3_path, mp3_key, config, content_type: 'audio/mpeg')
end

def resolve_schedule!(config, options)
  start_date = options[:start_date] || config.dig('schedule', 'start_date')
  interval_days = options[:interval_days] || config.dig('schedule', 'interval_days') || 7
  begin
    rule = build_publish_rule(config, options)
  rescue ArgumentError => e
    warn "Error: #{e.message}"
    exit 1
  end
  { start_date: start_date, interval_days: interval_days, rule: rule,
    explicit_start: !options[:start_date].nil? }
end

# metadata 生成 (generate_episode_metadata.rb) と同じ規則で列挙する。
# 大小区別のあるファイルシステムでも EP01.MP3 を公開対象から落とさない。
def find_mp3_files!(mp3_dir)
  mp3_files = PodcastToolkit::Agy.mp3_files(mp3_dir)
  if mp3_files.empty?
    warn "No MP3 files found in #{mp3_dir}"
    exit 1
  end
  mp3_files
end

# Resolve the base feed.xml (local-first, see fetch_current_feed) into local_feed and
# parse it, returning the REXML document alongside the set of guids already present.
def prepare_feed(config, local_feed)
  fetch_current_feed(config, local_feed)
  doc = load_feed(local_feed)
  ensure_itunes_namespace(doc)
  { doc: doc, guids: existing_guids(doc) }
end

# Assemble the fully-resolved fields for one episode. Pure aside from File.size,
# so it is exercised directly by unit tests.
def build_episode(mp3, filename, metadata, duration_sec, schedule, index, config)
  pub_date, pub_date_source = decide_pub_date(filename, schedule, index)
  {
    title: metadata[:title],
    description: metadata[:description],
    guid: filename,
    pub_date: pub_date,
    pub_date_source: pub_date_source,
    mp3_key: r2_key(config, filename),
    mp3_url: r2_public_url(config, filename),
    mp3_size: File.size(mp3),
    duration_sec: duration_sec
  }
end

# ルールの日付は黙って動かさない。既存回・今回の先行回と同時刻以前なら警告だけ出す。
def warn_pub_date_conflicts(episode, feed)
  latest = feed[:latest_pub_date]
  pub = episode[:pub_date]
  if latest && pub <= latest
    warn "  WARN: pubDate #{pub.rfc2822} は既存 feed の最新 (#{latest.rfc2822}) 以前です。日付は変えません"
  end
  feed[:latest_pub_date] = pub if latest.nil? || pub > latest
  warn "  WARN: pubDate は start_date からの従来方式 (#{episode[:pub_date_source]}) で決めました" if episode[:pub_date_source] == :legacy
end

def print_dry_run(episode)
  puts '  [dry-run] would upload MP3 and add item:'
  puts "    title:    #{episode[:title]}"
  puts "    pubDate:  #{episode[:pub_date].rfc2822}"
  puts "    duration: #{format_duration(episode[:duration_sec])} (#{episode[:duration_sec].to_i}s)"
  puts "    url:      #{episode[:mp3_url]}"
end

# Metadata for one MP3: <name>.meta.json (generate_episode_metadata.rb) first,
# then the NotebookLM note. Warns and returns nil when neither is usable.
def resolve_metadata(mp3, filename, filename_to_notebook)
  if File.exist?(PodcastToolkit::Agy.metadata_path(mp3))
    metadata = PodcastToolkit::Agy.load_metadata(mp3)
    warn "  WARN: Could not read #{File.basename(PodcastToolkit::Agy.metadata_path(mp3))}; skipping" unless metadata
    return metadata
  end

  notebook_id = filename_to_notebook[filename]
  unless notebook_id
    warn '  WARN: No metadata JSON or notebook found for this MP3; skipping'
    return nil
  end

  metadata = parse_metadata(fetch_metadata_note_text(notebook_id))
  warn "  WARN: Could not parse '#{PODCAST_NOTE_TITLE}' note; skipping" unless metadata
  metadata
end

# Process a single MP3. Returns [status, sleep_after] where status is one of
# :added / :skipped / :failed and sleep_after is true only after a real upload
# (so the caller paces R2 requests). Prints per-episode progress but not the
# trailing blank line (the caller owns that).
def publish_one_episode(mp3, filename, feed, filename_to_notebook, schedule, index, config, options)
  if feed[:guids].include?(filename)
    puts '  Skipped (already in feed)'
    return [:skipped, false]
  end

  metadata = resolve_metadata(mp3, filename, filename_to_notebook)
  return [:failed, false] unless metadata

  duration_sec = mp3_duration_seconds(mp3)
  unless duration_sec
    warn '  WARN: ffprobe failed; skipping'
    return [:failed, false]
  end

  episode = build_episode(mp3, filename, metadata, duration_sec, schedule, index, config)
  unless episode[:pub_date]
    warn '  WARN: ファイル名から収録日を取れず start_date もないため pubDate を決められません。skipping'
    return [:failed, false]
  end
  if options[:dry_run]
    warn_pub_date_conflicts(episode, feed)
    print_dry_run(episode)
    return [:added, false]
  end

  puts "  Uploading MP3 to #{episode[:mp3_key]} ..."
  return [:failed, false] unless upload_episode(mp3, episode[:mp3_key], config)

  warn_pub_date_conflicts(episode, feed)

  append_item(
    feed[:doc],
    title: episode[:title],
    description: episode[:description],
    pub_date: episode[:pub_date],
    guid: episode[:guid],
    mp3_url: episode[:mp3_url],
    mp3_size: episode[:mp3_size],
    duration_sec: episode[:duration_sec]
  )
  feed[:guids].add(filename)
  puts "  Added: '#{episode[:title]}' (pubDate: #{episode[:pub_date].rfc2822})"
  [:added, true]
end

def publish_episodes(mp3_files, feed, filename_to_notebook, schedule, config, options)
  counts = { added: 0, skipped: 0, failed: 0 }
  next_index = 0

  mp3_files.each_with_index do |mp3, i|
    filename = File.basename(mp3)
    puts "[#{i + 1}/#{mp3_files.size}] #{filename.sub(/\.mp3\z/i, '')}"

    status, sleep_after = publish_one_episode(
      mp3, filename, feed, filename_to_notebook, schedule, next_index, config, options
    )
    counts[status] += 1
    next_index += 1 if status == :added

    puts
    sleep SLEEP_BETWEEN if sleep_after
  end

  counts
end

def finalize_feed!(feed, counts, local_feed, config, options)
  if counts[:added].positive? && !options[:dry_run]
    write_feed(feed[:doc], local_feed)
    if options[:no_publish]
      puts "Staged #{counts[:added]} item(s) in #{File.expand_path(local_feed)} (feed.xml NOT uploaded)."
      puts 'Review/edit titles and descriptions, then publish with:'
      puts "  ruby #{$PROGRAM_NAME} --publish-feed"
    else
      feed_key = r2_key(config, FEED_KEY_NAME)
      puts "Uploading updated feed.xml to #{feed_key} ..."
      unless r2_upload(local_feed, feed_key, config, content_type: 'application/rss+xml; charset=utf-8')
        warn 'Failed to upload feed.xml. Local copy retained.'
        exit 1
      end
      puts "Feed URL: #{r2_public_url(config, FEED_KEY_NAME)}"
    end
  elsif options[:dry_run]
    puts '(dry-run: feed.xml not modified)'
  end
end

def run_publish(mp3_dir, config, options)
  schedule = resolve_schedule!(config, options)
  mp3_files = find_mp3_files!(mp3_dir)

  local_feed = local_feed_path(options, config)
  feed = prepare_feed(config, local_feed)
  feed[:latest_pub_date] = latest_pub_date(feed[:doc])
  # 混在時の繰り上げは従来方式の MP3 にだけ効く（ルールの日付は動かさない）
  if schedule[:start_date] && (schedule[:explicit_start] || !mp3_files.all? { |m| recording_time_from_filename(File.basename(m)) })
    adjusted = clamp_start_date(schedule[:start_date], schedule[:interval_days], feed[:latest_pub_date])
    if adjusted != schedule[:start_date]
      warn "Warning: start_date #{schedule[:start_date]} は既存 feed の最新 pubDate 以前のため #{adjusted} に繰り上げます。"
      schedule = schedule.merge(start_date: adjusted)
    end
  end
  # nlm は遅く認証も要るので、JSON が揃っていれば呼ばない
  needs_notebooks = mp3_files.any? { |mp3| !File.exist?(PodcastToolkit::Agy.metadata_path(mp3)) }
  filename_to_notebook = needs_notebooks ? fetch_filename_to_notebook_id_map : {}
  puts

  counts = publish_episodes(mp3_files, feed, filename_to_notebook, schedule, config, options)

  finalize_feed!(feed, counts, local_feed, config, options)

  puts
  puts "=== Done - #{Time.now} ==="
  puts "Added: #{counts[:added]}, Skipped: #{counts[:skipped]}, Failed: #{counts[:failed]}, Total: #{mp3_files.size}"
end

# ---------- CLI ----------

def parse_cli_args
  args = ARGV.dup
  opts = { bootstrap: false, dry_run: false, no_publish: false, publish_feed: false }

  while (arg = args.shift)
    case arg
    when '--bootstrap'
      opts[:bootstrap] = true
    when '--publish-feed'
      opts[:publish_feed] = true
    when '--no-publish'
      opts[:no_publish] = true
    when '--dry-run'
      opts[:dry_run] = true
    when '--start-date'
      opts[:start_date] = args.shift
    when '--interval-days'
      opts[:interval_days] = args.shift.to_i
    when '--offset-days'
      opts[:offset_days] = args.shift
    when '--weekday'
      opts[:weekday] = args.shift
    when '--publish-time'
      opts[:publish_time] = args.shift
    when '--config'
      opts[:config_path] = args.shift
    when '--env'
      opts[:env_path] = args.shift
    when '--feed'
      opts[:feed_path] = args.shift
    when '-h', '--help'
      print_usage
      exit 0
    else
      opts[:mp3_dir] ||= arg
    end
  end

  opts
end

def print_usage
  puts <<~USAGE
    Usage:
      ruby #{$PROGRAM_NAME} --bootstrap [--config podcast.yml] [--env .env]
      ruby #{$PROGRAM_NAME} <MP3_DIR> [--start-date <ISO8601>] [--interval-days <N>] [--dry-run] [--no-publish]
      ruby #{$PROGRAM_NAME} --publish-feed

    Bootstrap mode:
      既存 RSS を取得してそのまま feed.xml として R2 にアップロードします。

    Publish mode:
      MP3_DIR 配下のマスタリング済み MP3 ごとに、<name>.meta.json
      （無ければ NotebookLM の「#{PODCAST_NOTE_TITLE}」ノート）からタイトル・説明を読み、
      MP3 を R2 にアップロードして feed.xml に <item> を追加します。

      pubDate は既定で各話の収録日（ファイル名 "YYYY MM DD HH:MM JST"）から
      「収録日 + 7 日の次の火曜 07:00 +0900」に決めます（既存回との前後は警告のみ）。
      --offset-days   収録日からの日数。既定 7（podcast.yml schedule.publish_rule.offset_days）。
      --weekday       公開曜日 (sun..sat)。既定 tue（schedule.publish_rule.weekday）。
      --publish-time  公開時刻 HH:MM (JST)。既定 07:00（schedule.publish_rule.time）。
      --start-date    従来方式を明示指定: 最初の公開日時 (ISO8601) から --interval-days ずつ。
                      収録日ルールより優先。podcast.yml の start_date は、ファイル名から
                      収録日が取れない MP3 のフォールバックにだけ使います。
      --interval-days 従来方式の間隔日数。省略時は podcast.yml の値か 7。
      --dry-run       アップロードや feed.xml 更新を行わず内容を表示するのみ。
      --no-publish    MP3 アップロードとローカル feed.xml への追記まで行い、
                      feed.xml の R2 アップロードはスキップします (公開前レビュー用)。
                      レビュー・修正後に --publish-feed で公開してください。
      --feed <path>   ローカル feed.xml のパス。省略時は podcast.yml の feed_path、
                      それも無ければスクリプトと同じディレクトリの feed.xml を使用します。

    Publish-feed mode:
      ローカルの feed.xml をそのまま R2 にアップロードして公開します。
      --no-publish でステージしたフィードのタイトル・説明を手で修正したあと、
      この モードで公開する 2 段階フローを想定しています。
  USAGE
end

def main
  opts = parse_cli_args

  load_env_file(opts[:env_path] || DEFAULT_ENV_PATH)
  require_env!('R2_ACCESS_KEY_ID', 'R2_SECRET_ACCESS_KEY')
  config = load_config(opts[:config_path] || DEFAULT_CONFIG_PATH)

  if opts[:bootstrap]
    run_bootstrap(config, opts)
    return
  end

  if opts[:publish_feed]
    run_publish_feed(config, opts)
    return
  end

  unless opts[:mp3_dir]
    print_usage
    exit 1
  end

  unless File.directory?(opts[:mp3_dir])
    warn "Error: Directory not found: #{opts[:mp3_dir]}"
    exit 1
  end

  run_publish(opts[:mp3_dir], config, opts)
end

main if __FILE__ == $PROGRAM_NAME
