# frozen_string_literal: true

require 'open-uri'

# Creates AI-generated sample products for a newly themed store so it doesn't start empty.
#
# - Asks the GenAI Theme API (Claude + Pixabay) for products matching the store type
# - Creates real Spree products (price, category, stock, image) in the CURRENT Apartment tenant
# - Gives each category its own photo (Spree's square category image, used by the home page tiles)
# - Marks them with private_metadata { sample: true } so they can be removed later
# - Does nothing if the store already has products
#
# Stock: Spree's seeded stock location does not add every product to itself
# (propagate_all_variants: false), so stock is put on every active location explicitly.
# Without it the products are "out of stock" and cannot be added to the cart.
#
#   SampleProductsGenerator.restock!   # fixes the sample products of a store made before this
class SampleProductsGenerator
  DEFAULT_COUNT = 8
  STOCK_PER_PRODUCT = 50
  REQUEST_TIMEOUT = 180 # seconds; Claude can take a while for 8+ products

  def initialize(store:, store_type:, count: DEFAULT_COUNT)
    @store = store
    @store_type = store_type.to_s.presence || 'general'
    @count = count
  end

  # Returns the number of products created
  def call
    unless @store
      log 'No store found, skipping sample products'
      return 0
    end

    if @store.products.exists?
      log "Store #{@store.code} already has products, skipping sample products"
      return 0
    end

    items = fetch_products
    log "Received #{items.size} sample products for '#{@store_type}'"

    created = 0
    items.each do |item|
      created += 1 if create_product(item)
    end
    attach_category_photos(items)

    log "Created #{created} sample products in store #{@store.code}"
    created
  end

  # Sample products of the current tenant that cannot be bought: stock on every active
  # location. Returns the number of products fixed.
  def self.restock!
    fixed = 0
    Spree::Product.find_each do |product|
      meta = product.respond_to?(:private_metadata) ? product.private_metadata.to_h : {}
      next unless meta['sample'] == true || meta['sample'] == 'true'

      variants = product.has_variants? ? product.variants.to_a : [product.master]
      next if variants.all?(&:purchasable?)

      variants.each { |variant| put_in_stock(variant) }
      fixed += 1
    end
    fixed
  end

  def self.put_in_stock(variant)
    locations = Spree::StockLocation.where(active: true).to_a
    if locations.empty?
      # No stock location set up yet: keep samples purchasable
      variant.update!(track_inventory: false)
      return
    end

    locations.each do |location|
      item = location.stock_item_or_create(variant)
      item.set_count_on_hand(STOCK_PER_PRODUCT) if item.count_on_hand < STOCK_PER_PRODUCT
    end
    variant.touch
  end

  private

  def fetch_products
    url = "#{ENV.fetch('GENAI_SERVICE_URL', 'http://localhost:8000')}/api/v1/sample-products"
    response = HTTParty.post(
      url,
      body: {
        store_type: @store_type,
        store_name: @store.name,
        count: @count,
        currency: @store.default_currency.presence || 'USD'
      }.to_json,
      headers: { 'Content-Type' => 'application/json' },
      timeout: REQUEST_TIMEOUT
    )

    raise "Sample products API error #{response.code}: #{response.body.to_s.truncate(500)}" unless response.success?

    Array(response.parsed_response['products'])
  end

  def create_product(item)
    price = BigDecimal(item['price'].to_s)
    return false if item['name'].blank? || price <= 0

    product = nil
    Spree::Product.transaction do
      product = Spree::Product.new(
        name: item['name'].to_s.truncate(200),
        description: item['description'].to_s,
        shipping_category: shipping_category,
        status: 'active',
        available_on: Time.current,
        stores: [@store]
      )
      # Spree 5.1: price lives on the master variant's default price (store default currency)
      product.master.price = price
      product.master.currency = @store.default_currency.presence || 'USD'
      product.private_metadata = { 'sample' => true, 'source' => 'genai' } if product.respond_to?(:private_metadata=)
      product.taxons << category_taxon(item['category'])
      product.save!

      set_stock(product.master)
    end

    attach_image(product.master, item['image_url'], product.name)
    true
  rescue StandardError => e
    log "Failed to create sample product '#{item['name']}': #{e.class} - #{e.message}"
    false
  end

  def set_stock(variant)
    self.class.put_in_stock(variant)
  end

  # Each category's own photo (from the same request), once per category, only when the
  # category has none yet
  def attach_category_photos(items)
    items.map { |item| [item['category'].to_s.strip.presence || 'General', item['category_image_url'].to_s] }
         .reject { |_, url| url.blank? }.uniq(&:first).each do |name, url|
      taxon = category_taxon(name)
      next if taxon.square_image.attached? || taxon.image.attached?

      io = open_https(url) or next
      taxon.square_image.attach(io: io, filename: File.basename(URI.parse(url).path).presence || 'category.jpg',
                                content_type: io.content_type)
    rescue StandardError => e
      log "Category photo failed for '#{name}': #{e.message}"
    end
  end

  def open_https(url)
    uri = URI.parse(url.to_s)
    return unless uri.is_a?(URI::HTTPS)

    uri.open(open_timeout: 10, read_timeout: 30)
  end

  def attach_image(variant, url, alt)
    return if url.blank?

    io = open_https(url) or return
    filename = File.basename(URI.parse(url).path).presence || 'product.jpg'
    variant.images.create!(
      attachment: { io: io, filename: filename, content_type: io.content_type },
      alt: alt
    )
  rescue StandardError => e
    log "Image download failed for '#{alt}': #{e.message}"
  end

  def shipping_category
    @shipping_category ||= Spree::ShippingCategory.first || Spree::ShippingCategory.create!(name: 'Default')
  end

  def categories_taxonomy
    @categories_taxonomy ||= @store.taxonomies.find_or_create_by!(name: 'Categories')
  end

  def category_taxon(name)
    name = name.to_s.strip.presence || 'General'
    root = categories_taxonomy.root
    root.children.find_by(name: name) ||
      Spree::Taxon.create!(name: name, parent: root, taxonomy: categories_taxonomy)
  end

  def log(message)
    Rails.logger.info "[SampleProducts] #{message}"
  end
end