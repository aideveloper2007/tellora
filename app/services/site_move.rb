# frozen_string_literal: true

# "Move my store" by web address: copies the store's design exactly and reads its products,
# so the owner can compare the copy with their live site before creating their account.
#
#   id = SiteMove.start('https://theirstore.com', ip)  # starts SiteMoveJob, returns the id
#   SiteMove.status(id)    # { 'state' => 'queued'|'products'|'design'|'ready'|'failed', ... }
#   SiteMove.ready?(id)
#   SiteMove.site_folder(id), SiteMove.manifest(id), SiteMove.products(id)
#   SiteMove.preview_file(id, 'home-1440-original.jpg')
#
# The GenAI Theme API does the work (/site-capture and /store-products). Everything is kept in
# storage/moves/<id>/ (shared by the web and Sidekiq containers):
#   status.json     progress, errors, the summary shown on the preview page
#   manifest.json   pages, match report, site title / description
#   site/           the copied design: index.html, product.html, collection.html, assets/...
#   products.json   the products read from the store
#   preview/        original / copy / differences pictures, per page and screen size
class SiteMove
  ROOT = Rails.root.join('storage', 'moves')
  ID_FORMAT = /\A\h{24}\z/
  PREVIEW_NAME = /\A(home|product|collection)-(1440|768|390)-(original|copy|diff)\.jpg\z/
  CAPTURE_TIMEOUT = 40 * 60 # seconds: the service runs one copy at a time, so a request can wait for another
  PRODUCTS_TIMEOUT = 10 * 60
  KEEP_FOR = 14.days
  MAX_PER_IP_PER_DAY = ENV.fetch('MAX_MOVES_PER_IP_PER_DAY', 5).to_i
  ADDRESS_FORMAT = %r{\A(https?://)?([a-z0-9-]+\.)+[a-z]{2,}(:\d+)?(/\S*)?\z}i

  class Invalid < StandardError; end
  class Failed < StandardError; end

  class << self
    def start(address, ip)
      url = clean_address(address)
      raise Invalid, "You can copy up to #{MAX_PER_IP_PER_DAY} stores per day. Please try again tomorrow." if over_limit?(ip)

      remove_old
      id = SecureRandom.hex(12)
      FileUtils.mkdir_p(ROOT.join(id))
      write_status(id, 'state' => 'queued', 'url' => url, 'ip' => ip.to_s, 'started_at' => Time.current.iso8601)
      SiteMoveJob.perform_async(id)
      id
    end

    def valid_id?(id)
      id.to_s.match?(ID_FORMAT) && File.exist?(ROOT.join(id.to_s, 'status.json'))
    end

    def status(id)
      return nil unless valid_id?(id)

      JSON.parse(File.read(ROOT.join(id, 'status.json')))
    rescue JSON::ParserError
      nil
    end

    def ready?(id)
      status(id)&.dig('state') == 'ready'
    end

    def manifest(id)
      read_json(id, 'manifest.json') or raise Failed, 'the copy of your store was not found, please copy it again'
    end

    def products(id)
      read_json(id, 'products.json') || { 'products' => [], 'categories' => [] }
    end

    def site_folder(id)
      folder = ROOT.join(id.to_s, 'site')
      raise Failed, 'the copy of your store was not found, please copy it again' unless valid_id?(id) && folder.directory?

      folder
    end

    def preview_file(id, name)
      return nil unless valid_id?(id) && name.to_s.match?(PREVIEW_NAME)

      path = ROOT.join(id, 'preview', name)
      path.file? ? path : nil
    end

    # ---- run by SiteMoveJob ---------------------------------------------------------

    def run(id)
      url = status(id)&.dig('url') or return

      update_status(id, 'state' => 'products')
      products = read_products(id, url)

      update_status(id, 'state' => 'design')
      manifest = copy_design(id, url)

      update_status(id, 'state' => 'ready', 'finished_at' => Time.current.iso8601,
                        'summary' => summary(manifest, products))
    rescue StandardError => e
      Rails.logger.error "[SiteMove #{id}] #{e.class}: #{e.message}"
      update_status(id, 'state' => 'failed', 'error' => e.is_a?(Failed) ? e.message : 'We could not copy that store. Please try again.')
    end

    private

    def clean_address(address)
      value = address.to_s.strip
      raise Invalid, "Enter your store's web address, for example https://yourstore.com" unless value.match?(ADDRESS_FORMAT)

      value = "https://#{value}" unless value.match?(%r{\Ahttps?://}i)
      uri = URI.parse(value)
      "#{uri.scheme}://#{uri.host}#{":#{uri.port}" unless [80, 443].include?(uri.port)}#{uri.path.presence || '/'}"
    rescue URI::InvalidURIError
      raise Invalid, "Enter your store's web address, for example https://yourstore.com"
    end

    def over_limit?(ip)
      return false if ip.blank? || MAX_PER_IP_PER_DAY <= 0

      Dir.glob(ROOT.join('*', 'status.json')).count do |path|
        File.mtime(path) > 24.hours.ago && JSON.parse(File.read(path))['ip'] == ip.to_s
      rescue JSON::ParserError
        false
      end >= MAX_PER_IP_PER_DAY
    end

    def remove_old
      Dir.glob(ROOT.join('*')).each do |path|
        next unless File.basename(path).match?(ID_FORMAT) && File.mtime(path) < KEEP_FOR.ago

        FileUtils.rm_rf(path)
      end
    end

    def service_url(path)
      "#{ENV.fetch('GENAI_SERVICE_URL', 'http://localhost:8000')}/api/v1/#{path}"
    end

    # Products are optional: a store with no readable products still gets its design
    def read_products(id, url)
      response = HTTParty.post(service_url('store-products'), body: { url: url }.to_json,
                                                              headers: { 'Content-Type' => 'application/json' },
                                                              timeout: PRODUCTS_TIMEOUT)
      data = response.success? && response.parsed_response.is_a?(Hash) ? response.parsed_response : nil
      data ||= { 'products' => [], 'categories' => [], 'error' => service_error(response) }
      File.write(ROOT.join(id, 'products.json'), data.to_json)
      data
    rescue Net::OpenTimeout, Net::ReadTimeout, Errno::ECONNREFUSED => e
      data = { 'products' => [], 'categories' => [], 'error' => "products could not be read (#{e.class.name.demodulize})" }
      File.write(ROOT.join(id, 'products.json'), data.to_json)
      data
    end

    # The answer can be large (every file of the site), so it is streamed to disk, read once,
    # and split into files.
    def copy_design(id, url)
      dir = ROOT.join(id)
      raw = dir.join('capture.json')
      response = File.open(raw, 'wb') do |file|
        HTTParty.post(service_url('site-capture'), body: { url: url, pixel_check: true }.to_json,
                                                   headers: { 'Content-Type' => 'application/json' },
                                                   timeout: CAPTURE_TIMEOUT, stream_body: true) do |chunk|
          file.write(chunk)
        end
      end
      data = JSON.parse(File.read(raw))
      raise Failed, service_message(data) || "the design service answered with error #{response.code}" unless response.success?
      raise Failed, 'nothing came back from the design service' unless data.is_a?(Hash) && data['files'].is_a?(Array)

      write_site(dir.join('site'), data['files'])
      write_previews(dir.join('preview'), data['previews'])
      manifest = data.slice('source', 'index', 'pages', 'links', 'site', 'report', 'report_text', 'stats')
      File.write(dir.join('manifest.json'), manifest.to_json)
      manifest
    rescue Net::OpenTimeout, Net::ReadTimeout
      raise Failed, 'copying your store took too long. Please try again.'
    rescue Errno::ECONNREFUSED
      raise Failed, 'the design service did not respond. Please try again.'
    rescue JSON::ParserError
      raise Failed, 'the design service sent an answer we could not read. Please try again.'
    ensure
      FileUtils.rm_f(raw) if raw
    end

    def write_site(folder, files)
      FileUtils.rm_rf(folder)
      FileUtils.mkdir_p(folder)
      root = folder.to_s
      files.each do |file|
        full = File.expand_path(file['path'].to_s, root)
        next unless full.start_with?("#{root}/")

        FileUtils.mkdir_p(File.dirname(full))
        File.binwrite(full, Base64.decode64(file['data'].to_s))
      end
    end

    def write_previews(folder, previews)
      FileUtils.rm_rf(folder)
      FileUtils.mkdir_p(folder)
      (previews.is_a?(Hash) ? previews : {}).each do |page, widths|
        (widths.is_a?(Hash) ? widths : {}).each do |width, kinds|
          (kinds.is_a?(Hash) ? kinds : {}).each do |kind, data|
            name = "#{page}-#{width}-#{kind}.jpg"
            File.binwrite(folder.join(name), Base64.decode64(data.to_s)) if name.match?(PREVIEW_NAME)
          end
        end
      end
    end

    def summary(manifest, products)
      list = Array(products['products'])
      {
        'title' => manifest.dig('site', 'title').to_s.squish.truncate(60),
        'description' => manifest.dig('site', 'description').to_s.squish.truncate(400),
        'platform' => products['platform'],
        'currency' => products['currency'],
        'products' => list.size,
        'categories' => Array(products['categories']).map { |c| c['name'] }.compact.first(30),
        'sample' => list.first(6).map { |p| p['name'] },
        'products_error' => products['error'],
        'pages' => manifest['pages']&.keys,
        'report' => manifest['report'],
        'report_text' => manifest['report_text'].to_s
      }
    end

    def service_error(response)
      service_message(response.parsed_response) || "error #{response.code}"
    rescue StandardError
      "error #{response&.code}"
    end

    def service_message(body)
      detail = body.is_a?(Hash) ? body['detail'] : nil
      detail.is_a?(Hash) ? detail.dig('error', 'message') : nil
    end

    def read_json(id, name)
      return nil unless valid_id?(id)

      path = ROOT.join(id, name)
      path.file? ? JSON.parse(File.read(path)) : nil
    rescue JSON::ParserError
      nil
    end

    def write_status(id, data)
      path = ROOT.join(id, 'status.json')
      File.write("#{path}.tmp", data.to_json)
      File.rename("#{path}.tmp", path)
    end

    def update_status(id, changes)
      write_status(id, (status(id) || {}).merge(changes))
    end
  end
end