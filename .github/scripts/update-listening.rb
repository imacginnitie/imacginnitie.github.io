#!/usr/bin/env ruby

# Last.fm started requiring a paid Pro account for API keys on 1 Dec 2026, so
# the "listening to" line now reads from ListenBrainz, whose public API needs
# no key. It shows the most-played album of the last 7 days.
#
# We deliberately avoid ListenBrainz's precomputed stats endpoints: their stats
# pipeline has been unreliable (see blog.metabrainz.org, Aug 2026), while raw
# listens are stored reliably. Instead we page back through the last 7 days of
# listens and count plays per album ourselves.
#
# Behaviour:
#   - account not found  -> exit 0, data file untouched (not set up yet)
#   - API/network error   -> exit 1, data file untouched (run shows as failed)
#   - bot-check page       -> retry for ~5 min, then exit 0 with a warning,
#                             data file untouched (see Challenged below)
#   - no listens this week -> fall back to the most recent listens, so the
#                             site keeps showing something sensible

require 'net/http'
require 'json'
require 'yaml'
require 'fileutils'
require 'uri'

USER = ENV['LISTENBRAINZ_USER'].to_s.strip
DATA_DIR = '_data'
DATA_FILE = File.join(DATA_DIR, 'listening.yml')
API = 'https://api.listenbrainz.org/1'
WINDOW_DAYS = 7
TOP_LIMIT = 3
PAGE_SIZE = 1000 # API maximum
MAX_PAGES = 10 # 10k listens/week is far more than enough
FALLBACK_LISTENS = 50
# ListenBrainz requires an app name, version and contact in the User-Agent.
HEADERS = { 'User-Agent' => 'isabel-fyi-listening-updater/1.0 ( https://isabel.fyi )' }
# Optional user token (repo secret LISTENBRAINZ_TOKEN). Reading listens needs
# no auth, but since Dec 2026 anonymous API calls sometimes get a "Verifying
# your browser" challenge page instead of JSON; authenticated calls may not.
TOKEN = ENV['LISTENBRAINZ_TOKEN'].to_s.strip
HEADERS['Authorization'] = "Token #{TOKEN}" unless TOKEN.empty?
HEADERS.freeze

# Seconds to wait before each retry when ListenBrainz answers with its
# "Verifying your browser" page instead of JSON. Since Dec 2026 it does this
# to some API requests, in bursts that can outlast short retries, regardless of
# User-Agent or token. ~5 minutes in all.
CHALLENGE_WAITS = [15, 30, 60, 90, 120].freeze

class NotFound < StandardError; end
class Challenged < StandardError; end

def get_json(path, params = {})
  uri = URI("#{API}#{path}")
  uri.query = URI.encode_www_form(params) unless params.empty?
  attempts = 0
  challenges = 0
  begin
    attempts += 1
    res = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 15, read_timeout: 30) do |http|
      http.request(Net::HTTP::Get.new(uri, HEADERS))
    end
    raise NotFound if res.code == '404'
    # 429 = rate limited: wait as long as ListenBrainz says (X-RateLimit-Reset-In).
    if res.code == '429'
      wait = res['X-RateLimit-Reset-In'].to_i + 1
      warn "  rate limited, waiting #{wait}s"
      sleep(wait)
      raise 'HTTP 429'
    end
    # 5xx = ListenBrainz having a bad day: back off and retry a few times.
    raise "HTTP #{res.code}" if res.code.start_with?('5')
    raise "HTTP #{res.code}: #{res.body.to_s[0, 200]}" unless res.code == '200'
    # The bot check comes back as HTTP 200 with an HTML page.
    raise Challenged, 'got the browser-verification page instead of JSON' unless res['Content-Type'].to_s.include?('json')

    JSON.parse(res.body)
  rescue NotFound
    raise
  rescue Challenged => e
    raise if challenges >= CHALLENGE_WAITS.size

    wait = CHALLENGE_WAITS[challenges]
    challenges += 1
    warn "  #{e.message} for #{uri.path}; waiting #{wait}s"
    sleep(wait)
    retry
  rescue StandardError => e
    raise if attempts >= 4

    warn "  retrying #{uri.path} after #{e.message}"
    sleep(2**attempts)
    retry
  end
end

# Primary artist of a listen. Prefer MusicBrainz's matched credit, then the
# per-artist list some importers (e.g. Spotify) attach, then the raw string.
def primary_artist(listen)
  meta = listen['track_metadata'] || {}
  mapped = meta.dig('mbid_mapping', 'artists')
  name = mapped.first['artist_credit_name'] if mapped.is_a?(Array) && mapped.any?
  name ||= Array(meta.dig('additional_info', 'artist_names')).first
  name ||= meta['artist_name']
  name.to_s.strip
end

# Album artist: Spotify imports carry it explicitly; otherwise fall back to the
# track's primary artist.
def album_artist(listen)
  meta = listen['track_metadata'] || {}
  name = meta.dig('additional_info', 'release_artist_name').to_s.strip
  name.empty? ? primary_artist(listen) : name
end

def album_name(listen)
  (listen['track_metadata'] || {})['release_name'].to_s.strip
end

def fetch_listens(since_ts)
  listens = []
  max_ts = nil
  MAX_PAGES.times do
    params = { count: PAGE_SIZE }
    params[:max_ts] = max_ts if max_ts
    batch = get_json("/user/#{URI.encode_www_form_component(USER)}/listens", params)
            .dig('payload', 'listens') || []
    break if batch.empty?

    listens.concat(batch)
    sleep(1) # ListenBrainz asks clients to stay under one request per second
    oldest = batch.map { |l| l['listened_at'].to_i }.min
    break if oldest < since_ts || batch.size < PAGE_SIZE

    max_ts = oldest
  end
  listens
end

if USER.empty?
  warn 'LISTENBRAINZ_USER is not set. Exiting.'
  exit 0
end

now = Time.now.utc
since_ts = (now - (WINDOW_DAYS * 24 * 60 * 60)).to_i

begin
  all = fetch_listens(since_ts)
rescue NotFound
  puts "ListenBrainz user '#{USER}' not found. Exiting without changes."
  exit 0
rescue Challenged
  # Not our bug and nothing we can fix; keep the old data and stay green.
  puts '::warning::ListenBrainz kept serving its browser-verification page. Keeping existing data; will try again next run.'
  exit 0
rescue StandardError => e
  warn "ListenBrainz request failed: #{e.message}. Keeping existing data."
  exit 1
end

all.sort_by! { |l| -l['listened_at'].to_i }
week = all.select { |l| l['listened_at'].to_i >= since_ts }
window = 'week'
if week.empty?
  week = all.first(FALLBACK_LISTENS)
  window = 'recent'
end

if week.empty?
  puts 'No listens found. Exiting without changes.'
  exit 0
end

# Count plays per album (matched case-insensitively on name + album artist);
# ties go to whichever album was played most recently. `week` is newest-first,
# so the first spelling we see for an album is its most recent one.
albums = {}
week.each_with_index do |l, i|
  name = album_name(l)
  artist = album_artist(l)
  next if name.empty?

  key = "#{name.downcase}\u0000#{artist.downcase}"
  albums[key] ||= { 'album' => name, 'artist' => artist, 'plays' => 0, 'last_seen' => i }
  albums[key]['plays'] += 1
end
top = albums.values
            .sort_by { |a| [-a['plays'], a['last_seen']] }
            .first(TOP_LIMIT)
            .map { |a| a.reject { |k, _| k == 'last_seen' } }

if top.empty?
  puts 'Listens had no album names. Exiting without changes.'
  exit 0
end

out = {
  'source' => 'listenbrainz',
  'profile' => "https://listenbrainz.org/user/#{USER}/",
  'updated' => now.strftime('%Y-%m-%d'),
  'window' => window,
  'album' => top.first['album'],
  'artist' => top.first['artist'],
  'top_albums' => top
}

FileUtils.mkdir_p(DATA_DIR)
File.write(DATA_FILE, out.to_yaml)

summary = top.map { |a| "#{a['album']} — #{a['artist']} (#{a['plays']})" }.join('; ')
puts "Top albums (#{window}, #{week.size} listens): #{summary}"
exit 0
