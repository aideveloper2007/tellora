# frozen_string_literal: true

# After a moved store is made ("Move my store"): checks the finished store against the live site
# it was copied from, on every screen width (GenAI Theme API, POST /api/v1/store-check). Finds
# what the copy's own check cannot see: anything lost between the copy and the store.
#
#   StoreCheckJob.perform_in(60, build_id)
#
# A file of the copy the store could not load (/tellora/design-files/<version>/<path>) is put
# back from the copy and the store is checked once more. The result is kept next to the copy,
# storage/moves/<move id>/store_check.json, and written to the log:
#   [StoreCheck] bakeryshop: home 1440px 99.6%, 768px 99.1% ... | 0 missing files, 0 videos not playing
#
#   StoreCheckJob.result(build)  # the saved result, or nil
class StoreCheckJob
  include Sidekiq::Job
  sidekiq_options queue: 'default', retry: 2

  TIMEOUT = 30 * 60 # seconds: the service runs one check at a time
  RESULT_FILE = 'store_check.json'

  def self.result(build)
    path = SiteMove::ROOT.join(build.site_move_id.to_s, RESULT_FILE)
    path.file? ? JSON.parse(File.read(path)) : nil
  rescue JSON::ParserError
    nil
  end

  def perform(build_id)
    build = StoreBuild.find_by(id: build_id)
    return unless build&.site_move? && SiteMove.valid_id?(build.site_move_id)

    live_url = SiteMove.status(build.site_move_id)&.dig('url')
    return if live_url.blank? || build.store_url.blank?

    result = check(live_url, build.store_url)
    restored = restore_files(build, result['missing_files'])
    result = check(live_url, build.store_url).merge('restored' => restored) if restored.any?

    save(build, result)
  end

  private

  def check(live_url, store_url)
    response = HTTParty.post("#{ENV.fetch('GENAI_SERVICE_URL', 'http://localhost:8000')}/api/v1/store-check",
                             body: { live_url: live_url, store_url: store_url }.to_json,
                             headers: { 'Content-Type' => 'application/json' }, timeout: TIMEOUT)
    data = response.parsed_response
    raise "store check answered #{response.code}" unless response.success? && data.is_a?(Hash)

    data.merge('checked_at' => Time.current.iso8601, 'live_url' => live_url, 'store_url' => store_url)
  end

  # Files of the copy the store asked for but could not load: copied again from the copy
  def restore_files(build, missing)
    restored = []
    Array(missing).each do |url|
      path = URI.parse(url.to_s).path.to_s
      match = path.match(%r{\A#{Regexp.escape(CustomDesign::FILES_PATH)}/(\d{14}-\h{8})/(.+)\z})
      next unless match

      version, rel = match[1], URI::DEFAULT_PARSER.unescape(match[2])
      design_root = CustomDesign::ROOT.join(build.tenant_code, version).to_s
      target = File.expand_path(rel, design_root)
      source = File.expand_path(rel, SiteMove.site_folder(build.site_move_id).to_s)
      next unless target.start_with?("#{design_root}/") && source.start_with?("#{SiteMove.site_folder(build.site_move_id)}/")
      next if File.file?(target) || !File.file?(source)

      FileUtils.mkdir_p(File.dirname(target))
      FileUtils.cp(source, target)
      restored << rel
    rescue URI::InvalidURIError, SiteMove::Failed
      next
    end
    restored
  end

  def save(build, result)
    File.write(SiteMove::ROOT.join(build.site_move_id, RESULT_FILE), result.to_json)
    home = result.dig('report', 'home') || {}
    widths = home.map { |width, r| r['error'] ? "#{width}px could not check" : "#{width}px #{r['match']}%" }.join(', ')
    videos = home.values.sum { |r| Array(r['videos_not_playing']).size }
    Rails.logger.info("[StoreCheck] #{build.tenant_code}: home #{widths} | #{Array(result['missing_files']).size} missing files, " \
                      "#{videos} videos not playing#{", restored #{result['restored'].size} files" if result['restored'].present?}")
  end
end
