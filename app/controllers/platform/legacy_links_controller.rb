# frozen_string_literal: true

module Platform
  # Old addresses of a moved store, sent to the same page in the new store (301, so search
  # engines move their ranking too):
  #   /collections/<handle>             -> its category      (Shopify)
  #   /product-category/<a>/<handle>    -> its category      (WooCommerce)
  # Product addresses (/products/<handle>, /product/<handle>) and /collections/all are
  # redirected in config/routes.rb. Unknown categories go to all products.
  class LegacyLinksController < ApplicationController
    # GET /collections/:handle  and  /product-category/*path
    def category
      handle = (params[:handle] || params[:path].to_s.split('/').last).to_s.parameterize
      taxon = handle.present? ? find_taxon(handle) : nil
      target = taxon ? "/t/#{taxon.permalink}" : '/products'
      redirect_to target, status: :moved_permanently
    end

    private

    # Imported categories keep their old name as the end of their permalink ("categories/<handle>")
    def find_taxon(handle)
      scope = Spree::Taxon.where.not(parent_id: nil)
      scope.find_by('permalink LIKE ?', "%/#{Spree::Taxon.sanitize_sql_like(handle)}") || scope.find_by(permalink: handle)
    end
  end
end
