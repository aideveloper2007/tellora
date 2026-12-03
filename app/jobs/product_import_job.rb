# frozen_string_literal: true

# Runs ProductReimport in the background (photos take a while to download).
#   ProductImportJob.perform_async('mystore')
class ProductImportJob
  include Sidekiq::Job
  sidekiq_options retry: 0

  def perform(tenant_code)
    ProductReimport.call(tenant_code)
  rescue ProductReimport::Failed => e
    Rails.logger.warn "[ProductReimport] #{tenant_code}: #{e.message}"
  end
end
