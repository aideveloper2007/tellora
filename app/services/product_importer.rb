# frozen_string_literal: true

require 'ipaddr'
require 'resolv'

# Imports a moved store's real products ("Move my store") into the CURRENT Apartment tenant:
# names, descriptions, prices and sale prices, options and variants, SKUs, stock state,
# categories, tags and photos.
#
#   ProductImporter.new(store: store, data: SiteMove.products(id)).call  # => number imported
#
# data is the GenAI Theme API's /store-products answer (see genai_theme_api store_products.py).
# Each product keeps its old address name (handle) as its slug, so /products/<handle> keeps
# working, and categories keep theirs (/collections/<handle> is redirected by LegacyLinksController).
# Safe to run again: products that already exist are skipped.
class ProductImporter
  MAX_IMAGES = 8
  MAX_IMAGE_BYTES = 15 * 1024 * 1024
  IMAGE_TYPES = %w[image/jpeg image/png image/webp image/gif image/avif].freeze

  def initialize(store:, data:)
    @store = store
    @data = data.is_a?(Hash) ? data : {}
    @currency = @store.default_currency.presence || 'USD'
  end

  def call
    categories = Array(@data['categories']).to_h { |c| [c['handle'].to_s, c] }
    imported = 0
    Array(@data['products']).each do |item|
      imported += 1 if import(item, categories)
    end
    log "Imported #{imported} of #{Array(@data['products']).size} products into #{@store.code}"
    imported
  end

  private

  def import(item, categories)
    name = item['name'].to_s.squish
    return false if name.blank?

    slug = item['handle'].to_s.parameterize.presence || name.parameterize.presence
    return false if slug && Spree::Product.with_deleted.exists?(slug: slug)

    variants = Array(item['variants']).select { |v| money(v['price']) }
    return false if variants.empty?

    options = option_types(item)
    product = nil
    Spree::Product.transaction do
      product = Spree::Product.new(
        name: name.truncate(250),
        description: clean_html(item['description_html']),
        shipping_category: shipping_category,
        status: 'active',
        available_on: Time.current,
        stores: [@store]
      )
      product.slug = slug if slug
      product.option_types = options.map(&:first) if options.any?
      product.tag_list = Array(item['tags']).first(30) if product.respond_to?(:tag_list=)
      if product.respond_to?(:private_metadata=)
        product.private_metadata = { 'source' => 'site_move', 'url' => item['url'].to_s, 'vendor' => item['vendor'].to_s }
      end
      product.master.price = money(variants.first['price'])
      product.master.currency = @currency
      Array(item['categories']).each do |handle|
        taxon = category_taxon(categories[handle.to_s] || { 'handle' => handle, 'name' => handle.to_s.titleize })
        product.taxons << taxon if taxon && !product.taxons.include?(taxon)
      end
      product.save!

      if options.any?
        variants.each { |v| create_variant(product, options, v) }
      else
        fill_variant(product.master, variants.first)
      end
    end

    attach_images(product, item)
    true
  rescue StandardError => e
    log "Skipped '#{item['name']}': #{e.class} - #{e.message}"
    false
  end

  # [[Spree::OptionType, { 'Red' => Spree::OptionValue, ... }], ...] in the product's order
  def option_types(item)
    Array(item['options']).filter_map do |option|
      label = option['name'].to_s.squish
      values = Array(option['values']).map { |v| v.to_s.squish }.reject(&:blank?)
      next if label.blank? || values.empty?

      type = Spree::OptionType.where('LOWER(presentation) = ?', label.downcase).first ||
             Spree::OptionType.create!(name: unique_option_name(label), presentation: label)
      found = values.to_h do |value|
        option_value = type.option_values.where('LOWER(presentation) = ?', value.downcase).first ||
                       type.option_values.create!(name: value.parameterize.presence || value, presentation: value)
        [value, option_value]
      end
      [type, found]
    end
  end

  def unique_option_name(label)
    base = label.parameterize.presence || "option-#{SecureRandom.hex(3)}"
    Spree::OptionType.exists?(name: base) ? "#{base}-#{SecureRandom.hex(3)}" : base
  end

  def create_variant(product, options, data)
    values = Array(data['options']).each_with_index.filter_map do |value, index|
      options[index] && options[index][1][value.to_s.squish]
    end
    return if values.empty?

    variant = product.variants.new(option_values: values)
    variant.price = money(data['price'])
    variant.currency = @currency
    variant.save!
    fill_variant(variant, data)
  end

  # SKU, sale price ("compare at") and stock state of one variant
  def fill_variant(variant, data)
    sku = data['sku'].to_s.strip
    variant.update_column(:sku, sku) if sku.present? && !Spree::Variant.where(sku: sku).where.not(id: variant.id).exists?

    price = variant.prices.find_or_initialize_by(currency: @currency)
    price.amount = money(data['price'])
    compare = money(data['compare_at_price'])
    price.compare_at_amount = compare if compare && compare > price.amount && price.respond_to?(:compare_at_amount=)
    price.save!

    # The old store does not say how many are in stock: available ones stay purchasable,
    # sold-out ones are tracked with 0 in stock
    if data['available'] == false
      variant.update!(track_inventory: true)
      variant.stock_items.each { |stock_item| stock_item.set_count_on_hand(0) }
    else
      variant.update!(track_inventory: false)
    end
  end

  def attach_images(product, item)
    blobs = {}
    Array(item['images']).uniq.first(MAX_IMAGES).each_with_index do |url, index|
      image = download(url)
      next unless image

      created = product.master.images.create!(attachment: image.merge(filename: image_name(url, index)), alt: product.name)
      blobs[url] = created.attachment.blob
    end

    # A variant's own photo (a colour, say) is added to that variant too
    Array(item['variants']).each do |data|
      blob = blobs[data['image']]
      next unless blob

      values = Array(data['options']).map { |v| v.to_s.squish.downcase }
      variant = product.variants.find do |v|
        v.option_values.map { |ov| ov.presentation.to_s.downcase }.sort == values.sort
      end
      variant.images.create!(attachment: blob, alt: product.name) if variant && variant.images.none?
    end
  rescue StandardError => e
    log "Photos of '#{product&.name}' not added: #{e.class} - #{e.message}"
  end

  def download(url)
    uri = URI.parse(url.to_s)
    uri = URI.parse("https:#{url}") if url.to_s.start_with?('//')
    return nil unless uri.is_a?(URI::HTTP) && public_host?(uri.host)

    response = HTTParty.get(uri.to_s, timeout: 30, follow_redirects: true)
    type = response.headers['content-type'].to_s.split(';').first.to_s.downcase
    return nil unless response.success? && IMAGE_TYPES.include?(type) && response.body.bytesize.between?(1, MAX_IMAGE_BYTES)

    { io: StringIO.new(response.body), content_type: type }
  rescue StandardError => e
    log "Photo #{url} not downloaded: #{e.class}"
    nil
  end

  # Photos are downloaded from addresses in the old store's data: never from the server's own network
  def public_host?(host)
    return false if host.blank?

    addresses = Resolv.getaddresses(host)
    addresses.any? && addresses.none? do |address|
      ip = IPAddr.new(address)
      ip.loopback? || ip.private? || ip.link_local? || address == '0.0.0.0' || address.start_with?('::ffff:127.')
    end
  rescue IPAddr::InvalidAddressError
    false
  end

  def image_name(url, index)
    name = File.basename(URI.parse(url.to_s).path.to_s).gsub(/[^\w.\-]/, '_')
    name.presence || "photo-#{index + 1}.jpg"
  rescue URI::InvalidURIError
    "photo-#{index + 1}.jpg"
  end

  def money(value)
    amount = BigDecimal(value.to_s)
    amount.positive? ? amount : nil
  rescue ArgumentError, TypeError
    nil
  end

  def clean_html(html)
    ActionController::Base.helpers.sanitize(html.to_s, tags: %w[p br strong b em i u ul ol li h2 h3 h4 h5 a span div table thead tbody tr th td img blockquote],
                                                       attributes: %w[href src alt title colspan rowspan])
  end

  def shipping_category
    @shipping_category ||= Spree::ShippingCategory.first || Spree::ShippingCategory.create!(name: 'Default')
  end

  def categories_taxonomy
    @categories_taxonomy ||= @store.taxonomies.find_or_create_by!(name: 'Categories')
  end

  # The category keeps its old address name: permalink "categories/<handle>"
  def category_taxon(category)
    handle = category['handle'].to_s.parameterize
    return nil if handle.blank?

    root = categories_taxonomy.root
    @taxons ||= {}
    @taxons[handle] ||= root.children.find_by(permalink: "#{root.permalink}/#{handle}") ||
                        Spree::Taxon.create!(name: category['name'].to_s.squish.presence || handle.titleize,
                                             permalink: handle, parent: root, taxonomy: categories_taxonomy)
  end

  def log(message)
    Rails.logger.info "[ProductImporter] #{message}"
  end
end
