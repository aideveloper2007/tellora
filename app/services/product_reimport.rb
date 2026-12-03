# frozen_string_literal: true

# Fills a store that was already created by "Move my store" with the products of the
# store it was moved from, again. Nothing new is created: same store, same account.
#
#   ProductReimport.call('mystore')  # => "Imported 118 of 126 products into mystore (8 already there or skipped)"
#
# Reads the old store's address saved with the store (StoreBuild#source_url), asks the GenAI
# Theme API for its products (plain requests, or the browser when the store blocks them), and
# imports them with ProductImporter. Products that already exist (same address name) are
# skipped, so it is safe to run again. Run in the background by ProductImportJob.
class ProductReimport
  REQUEST_TIMEOUT = 15 * 60 # seconds: a store that blocks plain requests is read through a browser

  class Failed < StandardError; end

  def self.call(tenant_code)
    new(tenant_code).call
  end

  def initialize(tenant_code)
    @code = tenant_code.to_s.strip.downcase
  end

  def call
    build = StoreBuild.where(tenant_code: @code).where.not(store_id: nil).order(:id).last
    raise Failed, "No store named '#{@code}' was found" unless build

    url = source_address(build)
    raise Failed, "The store '#{@code}' was not moved from another web address" if url.blank?

    data = read_products(url)
    total = Array(data['products']).size
    raise Failed, "No products could be read from #{url}: #{data['error'] || 'none found'}" if total.zero?

    importer = nil
    imported = Apartment::Tenant.switch(@code) do
      importer = ProductImporter.new(store: Spree::Store.find(build.store_id), data: data)
      importer.call
    end
    reasons = importer.skipped.map { |reason, n| "#{reason} #{n}" }.join(', ')
    message = "Imported #{imported} of #{total} products into #{@code}"
    message += " (not imported: #{reasons})" if reasons.present?
    message += ", photos added to #{importer.photos_added} products already there" if importer.photos_added.positive?
    message += "\n" + importer.errors.map { |line| "  #{line}" }.join("\n") if importer.errors.any?
    Rails.logger.info "[ProductReimport] #{message}"
    message
  end

  private

  def source_address(build)
    return build.source_url if build.source_url.present?
    return nil unless build.respond_to?(:site_move_id) && build.site_move_id

    SiteMove.status(build.site_move_id)&.dig('url')
  end

  def read_products(url)
    response = HTTParty.post("#{ENV.fetch('GENAI_SERVICE_URL', 'http://localhost:8000')}/api/v1/store-products",
                             body: { url: url }.to_json,
                             headers: { 'Content-Type' => 'application/json' },
                             timeout: REQUEST_TIMEOUT)
    body = response.parsed_response
    return body if response.success? && body.is_a?(Hash)

    detail = body.is_a?(Hash) && body['detail'].is_a?(Hash) ? body['detail'].dig('error', 'message') : nil
    { 'products' => [], 'error' => detail || "error #{response.code}" }
  rescue Net::OpenTimeout, Net::ReadTimeout
    { 'products' => [], 'error' => 'reading the products took too long' }
  rescue Errno::ECONNREFUSED
    { 'products' => [], 'error' => 'the design service did not respond' }
  end
end