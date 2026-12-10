# frozen_string_literal: true

# Override Spree's HomeController to add GenAI theme support.
#
# Cases:
#   00. The owner's own uploaded design (CustomDesign): their HTML page exactly as made,
#       with its product grid filled with this store's products. The finished page is
#       cached, and built again only when the design, the products or the currency change.
#   0. Design rebuilt from the owner's screenshots ("Move my store", MirrorDesign):
#      their own home page, with the product grid filled with this store's products.
#   1. GenAI theme with a style family (all Tellora stores): designer-made sections
#      in the owner's own order (PageLayout), words from the page plan, inside
#      Spree's own layout (header, newsletter, footer).
#      ?tl_design=<token>: the same page in one of the designs the owner is choosing
#      from in the builder (DesignEngine::StoreDesign.offer_choices!). Nothing is saved.
#   2. Older GenAI theme without a family: the previous GenAI home page, unchanged.
#   3. Any other theme: Spree's default home page.
module Spree
  class HomeController < Spree::StoreController
    include GenaiThemeHelper
    helper 'genai_theme'
    helper TelloraSectionsHelper
    before_action :ensure_theme_images_table, if: -> { using_genai_theme? }

    FAMILY_PRODUCT_LIMIT = 8
    MIRROR_PRODUCT_LIMIT = 24
    CUSTOM_PAGE_CACHE_FOR = 12.hours

    # Tenants whose theme_images table is known to exist (checked once per process)
    THEME_IMAGES_READY = Concurrent::Map.new

    def index
      if using_genai_theme? && (custom = CustomDesign.for(current_genai_theme))
        render html: custom_page(custom).html_safe, layout: false
      elsif using_genai_theme? && (mirror = MirrorDesign.for(current_genai_theme))
        @mirror_html = MirrorDesign.render_main(mirror, mirror_products(MIRROR_PRODUCT_LIMIT))
        render 'spree/home/index_mirror'
      elsif using_genai_theme? && (family = PagePlan.family_of(current_genai_theme))
        @style_family = family
        @page_plan = PagePlan.read(current_genai_theme)
        @plan_images = PagePlan.images(current_genai_theme)
        @sections = PageLayout.read(current_genai_theme)
        preview_design(params[:tl_design]) if params[:tl_design].present?
        @section_data = section_data(@sections)
        render 'spree/home/index_family'
      elsif using_genai_theme?
        @products = home_products(genai_product_limit)
        render 'spree/home/index_genai'
      else
        # Spree's default homepage rendering
        render 'spree/home/index'
      end
    rescue ActionView::MissingTemplate
      # Fallback if custom template doesn't exist yet
      render inline: homepage_content
    end

    private

    # One of the designs on offer in the builder, shown instead of the store's own for this
    # request only: its stylesheet and variables, its sections, its section variants
    def preview_design(token)
      design = DesignEngine::StoreDesign.preview(current_genai_theme, token)
      return unless design

      @design_override = design
      @style_family = design['family'] if StyleFamily.known?(design['family'])
      @sections = DesignEngine::StoreDesign.page_layout(design)
      current_store.storefront_custom_code_head = StyleFamily.preview_head(current_store, design)
      response.headers['Cache-Control'] = 'no-store'
    rescue StandardError => e
      Rails.logger.warn("[Home] design preview failed: #{e.class} - #{e.message}")
    end

    # The owner's own design as finished HTML, from the cache when nothing has changed.
    # Products are only loaded when the design has a product grid to fill (a design copied
    # from a live store ("Move my store") has none: its page is used exactly as copied).
    def custom_page(custom)
      grid = custom['products'].to_i.positive?
      Rails.cache.fetch(custom_page_cache_key(custom, grid), expires_in: CUSTOM_PAGE_CACHE_FOR) do
        CustomDesign.render(custom, grid ? mirror_products(MIRROR_PRODUCT_LIMIT) : [])
      end
    end

    # Changes when the design is replaced, when a product of the store changes (only for a
    # design with a product grid) or when the visitor's currency is different
    def custom_page_cache_key(custom, grid)
      stamp = if grid
                products = current_store.products
                [products.maximum(:updated_at)&.to_i, products.count]
              end
      ['custom-home', Apartment::Tenant.current, custom['version'], current_currency, stamp].flatten.compact.join('/')
    end

    # Products for a rebuilt design's product grid, as plain values for its card template
    def mirror_products(limit)
      helpers = view_context
      home_products(limit).map do |product|
        {
          name: product.name,
          price: helpers.tl_price(product),
          compare_price: mirror_compare_price(product),
          image: (product.default_image ? helpers.tl_image_url(product.default_image, width: 800, height: 800) : ''),
          url: spree.product_path(product)
        }
      end
    rescue StandardError => e
      Rails.logger.error("[Home] products for the rebuilt design failed: #{e.class} - #{e.message}")
      []
    end

    # "Was" price when the product is on sale, otherwise ''
    def mirror_compare_price(product)
      price = product.price_in(current_currency)
      return '' unless price.respond_to?(:compare_at_amount) && price.compare_at_amount.present? && price.amount.present?
      return '' unless price.compare_at_amount > price.amount

      price.respond_to?(:display_compare_at_price) ? price.display_compare_at_price.to_s : ''
    rescue StandardError
      ''
    end

    # Newest active products of this store that have a price in the current currency
    # (only those in one category, when taxon is given)
    def home_products(limit, taxon: nil)
      scope = current_store.products
                           .active(current_currency)
                           .preload(:taxons, master: [:prices, :images], variants_including_master: [:prices])
      scope = scope.in_taxon(taxon) if taxon
      scope.reorder(created_at: :desc).limit(limit).to_a
    rescue StandardError => e
      Rails.logger.error("[Home] products query failed: #{e.class} - #{e.message}")
      []
    end

    # What each section of the page needs, by position:
    #   products   -> { products: [...] }
    #   collection -> { taxon:, products: [...] }
    #   categories -> { categories: [{ taxon:, image: }] }
    #   slider     -> { slides: [{ title, text, cta, link, image }] }
    #   look       -> { products: [...] }
    #   countdown  -> { ends_at: Time } (nothing when the offer has ended: the section is skipped)
    #   hero       -> { offers: [{ taxon:, image: }] } the two offer boxes beside the hero
    #                 (hand-made themes only)
    # Categories carry their number of products (count:) in the hand-made themes.
    def section_data(sections)
      categories = nil
      pro = theme_design?
      sections.each_with_index.each_with_object({}) do |(section, index), data|
        case section['type']
        when 'hero'
          next unless pro

          categories ||= PageLayout.categories(current_store)
          data[index] = { offers: categories.first(2).map { |t| { taxon: t, image: category_image(t) } } }
        when 'slider'
          categories ||= PageLayout.categories(current_store)
          data[index] = { slides: slides_for(section, categories) }
        when 'look'
          taxon = section['category'].present? ? PageLayout.find_category(current_store, section['category']) : nil
          data[index] = { products: home_products(section['count'] || 3, taxon: taxon) }
        when 'countdown'
          ends = PageLayout.countdown_end(section)
          data[index] = { ends_at: ends } if ends && ends > Time.current
        when 'products'
          data[index] = { products: home_products(section['count'] || FAMILY_PRODUCT_LIMIT) }
        when 'collection'
          taxon = PageLayout.find_category(current_store, section['category'])
          data[index] = { taxon: taxon, products: taxon ? home_products(section['count'] || FAMILY_PRODUCT_LIMIT, taxon: taxon) : [] }
        when 'categories'
          categories ||= PageLayout.categories(current_store)
          data[index] = { categories: categories.first(section['count'] || 6).map do |t|
            { taxon: t, image: category_image(t), count: pro ? category_count(t) : nil }
          end }
        end
      end
    end

    # The slider's slides: the owner's own (with their photos), or the hero followed by the
    # store's top categories, each with its photo
    def slides_for(section, categories)
      own = Array(section['slides'])
      if own.any?
        return own.each_with_index.map do |slide, i|
          slide.merge('image' => @plan_images["slide_#{i + 1}"] || (i.zero? ? @plan_images['hero'] : nil),
                      'link' => slide['link'].presence || spree.products_path)
        end
      end

      hero = @page_plan['hero'] || {}
      first = { 'title' => [hero['title'], hero['emphasis']].compact_blank.join(' '), 'text' => hero['lede'].to_s,
                'cta' => hero['primary_cta'].to_s, 'link' => spree.products_path,
                'image' => @plan_images['slide_1'] || @plan_images['hero'] }
      rest = categories.first(PageLayout::MAX_SLIDES - 1).each_with_index.map do |taxon, i|
        { 'title' => taxon.name.to_s, 'text' => '', 'cta' => Spree.t(:shop_now, default: 'Shop now'),
          'link' => (spree.nested_taxons_path(taxon.permalink) rescue "/t/#{taxon.permalink}"),
          'image' => @plan_images["slide_#{i + 2}"] || category_image(taxon) }
      end
      [first] + rest.first(3)
    end

    # The page is shown in a hand-made theme (config/design_engine/themes.yml)
    def theme_design?
      design = @design_override || (DesignEngine::Spec.for(current_genai_theme) rescue nil)
      design.is_a?(Hash) && DesignEngine::Themes.known?(design['personality'])
    end

    # Number of products for sale in a category and its sub-categories
    def category_count(taxon)
      current_store.products.active(current_currency).in_taxon(taxon).reorder(nil).distinct.count(:id)
    rescue StandardError
      nil
    end

    # The category's own picture (square one first, as Spree's category tiles do), or the
    # photo of its newest product
    def category_image(taxon)
      %i[square_image image].each do |name|
        next unless taxon.respond_to?(name)

        picture = taxon.public_send(name)
        return picture if picture.respond_to?(:attached?) && picture.attached?
      end

      home_products(1, taxon: taxon).first&.default_image
    rescue StandardError
      nil
    end

    def genai_product_limit
      layout_config = current_genai_theme.layout
      grid_columns = (layout_config['grid_columns'] || 3).to_i
      grid_columns = 3 unless grid_columns.between?(1, 6)
      grid_columns * 2 # Show 2 rows
    end

    def homepage_content
      if using_genai_theme?
        <<~HTML
          <%= render 'shared/genai_promo_banner' %>
          <%= render 'shared/genai_hero' %>
          <%= render 'shared/genai_featured_products', products: @products %>
        HTML
      else
        <<~HTML
          <div class="container mx-auto px-4 py-8">
            <h1 class="text-4xl font-bold mb-4">Welcome to <%= current_store.name %></h1>
            <p>Your store is ready!</p>
          </div>
        HTML
      end
    end

    # Lazy migration: Create theme_images table on-demand
    def ensure_theme_images_table
      tenant = Apartment::Tenant.current
      return if THEME_IMAGES_READY[tenant]

      if ActiveRecord::Base.connection.table_exists?('theme_images')
        THEME_IMAGES_READY[tenant] = true
        return
      end

      Rails.logger.info "=== Creating theme_images table for tenant: #{Apartment::Tenant.current} ==="

      ActiveRecord::Migration.suppress_messages do
        ActiveRecord::Base.connection.create_table :theme_images do |t|
          t.references :theme, foreign_key: { to_table: :spree_themes }, null: false
          t.string :section, null: false
          t.string :source_url
          t.string :source_attribution
          t.text :metadata
          t.timestamps
        end

        ActiveRecord::Base.connection.add_index :theme_images, [:theme_id, :section], unique: true
      end

      THEME_IMAGES_READY[tenant] = true
      Rails.logger.info "=== theme_images table created successfully ==="
    rescue => e
      Rails.logger.error "=== ERROR creating theme_images table: #{e.message} ==="
    end
  end
end