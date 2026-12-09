#!/usr/bin/env ruby
require 'json'
require 'open-uri'
require 'uri'
require 'nokogiri'
require 'yaml'

CHANNEL = 'minutkaprosvescheniya'
REPO = ENV['GITHUB_REPOSITORY']
ATTEMPTS = 3

def with_retries(url)
  attempt = 1
  begin
    yield
  rescue => e
    raise if attempt >= ATTEMPTS
    puts "WARN: #{url} failed (#{e.message}), retrying (#{attempt}/#{ATTEMPTS})"
    sleep 5 * attempt
    attempt += 1
    retry
  end
end

def get_changed_files()
  event = JSON.parse(File.read(ENV['GITHUB_EVENT_PATH']))
  commit_shas = event['commits'].map { |c| c['id'] }
  abort "No commits found in push event!" if commit_shas.empty?
  headers = ENV['GITHUB_TOKEN'] ? {"Authorization" => "Bearer #{ENV['GITHUB_TOKEN']}"} : {}
  files = []
  commit_shas.each do |sha|
    url = "https://api.github.com/repos/#{REPO}/commits/#{sha}"
    commit_data = with_retries(url) { URI.open(url, headers) { |r| JSON.parse(r.read) } }
    files.concat(commit_data['files'].map { |f| f['filename'] })
  end

  files.uniq.select { |f| f =~ /.*_posts\/.*\.md\z/i }
end

def parse_post(file)
  content = File.read(file)
  parts = content.split(/^---$\n/, 3)
  data = YAML.safe_load(parts[1])
  data["_path"] = file
  data["_length"] = parts[2].length
  data
end

def fetch_posts(tg_id)
  url = "https://t.me/s/#{CHANNEL}/#{tg_id}"
  with_retries(url) do
    posts = parse_posts(URI.open(url) { |r| r.read })
    raise "no messages on the page" if posts.empty?
    posts
  end
end

def parse_posts(html)
  doc = Nokogiri::HTML(html)

  doc.css('div.tgme_widget_message').map do |message_div|
    id = message_div['data-post'].split("/")[-1].to_i

    text_container = message_div.at_css('div.tgme_widget_message_bubble > div.tgme_widget_message_text')
    next nil if text_container.nil?

    text_container.search('br').each { |br| br.replace("\n") } # :harold:
    text = text_container.text.strip

    lines = text.split("\n").reject(&:empty?)
    next nil if lines.empty?
    tags = lines[0].split(",").map { |t| t.strip.delete_prefix("#")} || []
    title = lines[1] || ""

    [id, {"tags" => tags, "title" => title}]
  end.reject(&:nil?).to_h
end

def fetch_all_tg_posts(ids)
  ids_to_fetch = ids.sort.reverse
  results = {}
  until ids_to_fetch.empty?
    next_id = ids_to_fetch.pop
    posts = fetch_posts(next_id)
    ids_to_fetch -= posts.keys
    results.merge!(posts)
  end

  results
end

def normalize_tags(tags)
  tags.map { |t| t.gsub("#", "sharp") }
end

def check_post(post, tg_posts)
  tg_id = post["tg_id"].to_i
  path = post["_path"]
  tg_post = tg_posts[tg_id]
  post_tags = normalize_tags(post["tags"])

  if post["category"] == "blog"
    # Articles: TG post should not exist yet, id must be max+1
    if tg_post.nil? && tg_id == tg_posts.keys.max + 1
      nil
    elsif tg_post.nil?
      "TG post with id #{tg_id}, referenced in #{path}, hasn't been found. Expected id: #{tg_posts.keys.max + 1}."
    else
      "TG post with id #{tg_id}, referenced in #{path}, already exists but post has category:blog (expected missing TG post with id #{tg_posts.keys.max + 1})."
    end
  else
    # Mini posts: TG post must exist with matching title and tags
    return nil if !tg_post.nil? && post["title"] == tg_post["title"] && post_tags == tg_post["tags"]
    correct_post_id, correct_post = tg_posts.find { |k, v| v["title"] == post["title"] && v["tags"] == post_tags }
    case
    when (!tg_post.nil? && !correct_post_id.nil?)
      "TG post with id #{tg_id}, referenced in #{path}, is incorrect: it should be #{correct_post_id}, titled #{correct_post["title"]}."
    when (correct_post_id.nil? && !tg_post.nil?)
      if post["title"] != tg_post["title"]
        "TG post with id #{tg_id}, referenced in #{path}, has different title (#{tg_post["title"]})."
      else
        "TG post with id #{tg_id}, referenced in #{path}, has different tags (#{tg_post["tags"]})."
      end
    else
      "TG post with id #{tg_id}, referenced in #{path}, hasn't been found. Max post id: #{tg_posts.keys.max + 1}, post length: #{post["_length"]}."
    end
  end
end

def main()
  if ENV["GITHUB_EVENT_NAME"] == "workflow_dispatch"
    puts "Workflow was manually started on master"
    exit 0
  end
  posts = get_changed_files().map { |f| parse_post(f) }
  if posts.empty?
    puts "No changed posts in pushed commits."
    exit 0
  end

  tg_posts = fetch_all_tg_posts(posts.map{ |p| p["tg_id"].to_i })
  puts "fetched #{tg_posts.keys}"
  abort "No TG posts fetched, can't check ids!" if tg_posts.empty?

  errors = posts.map {|p| check_post(p, tg_posts) }.select { |e| e != nil }
  if errors.empty?
    puts "No errors for tg_id in posts from pushed commits, checked #{posts.size} total."
    exit 0
  else
    errors.each { |e| puts(e) }
    exit 1
  end
end

main()
