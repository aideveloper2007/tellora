# frozen_string_literal: true

require 'digest'

module DesignEngine
  # A store's own design, made when the store is built (PagePlan.apply!), without AI:
  #
  #   spec = DesignEngine::StoreDesign.compose(store: store, description: 'Running shoes for city runners')
  #   spec['family']    # the style family that carries it ('modern_minimal', ...)
  #   spec['tokens']    # palette, fonts, shapes, spacing, photo style
  #   spec['sections']  # home page sections in the recipe's order
  #
  # The owner's words decide the category and any colours they named (DesignEngine::Brief);
  # the category recipe decides everything else, varied by a random seed per store. A design
  # already used by another store is not reused (DesignFingerprint). Never raises: nil when
  # anything goes wrong, and the store keeps its family's own look.
  #
  # An existing store gets a design of its own with:
  #   DesignEngine::StoreDesign.redesign!('kloudk')
  module StoreDesign
    # Which hand-built families suit each category (first = most typical)
    FAMILIES = {
      'coffee' => %w[warm_artisan editorial_luxury], 'food' => %w[warm_artisan modern_minimal],
      'bakery' => %w[warm_artisan modern_minimal], 'drinks' => %w[modern_minimal warm_artisan],
      'fashion' => %w[editorial_luxury modern_minimal], 'shoes' => %w[modern_minimal editorial_luxury],
      'bags' => %w[editorial_luxury warm_artisan], 'jewellery' => %w[modern_minimal editorial_luxury],
      'beauty' => %w[editorial_luxury modern_minimal], 'health' => %w[modern_minimal warm_artisan],
      'electronics' => %w[modern_minimal], 'home' => %w[warm_artisan modern_minimal editorial_luxury],
      'toys' => %w[modern_minimal warm_artisan], 'pets' => %w[warm_artisan modern_minimal],
      'sports' => %w[modern_minimal editorial_luxury], 'books' => %w[editorial_luxury warm_artisan],
      'handmade' => %w[warm_artisan editorial_luxury], 'flowers' => %w[editorial_luxury warm_artisan],
      'general' => %w[modern_minimal warm_artisan editorial_luxury]
    }.freeze

    module_function

    def compose(store:, description:)
      tenant = store.code.to_s
      brief = Brief.from_text(description)
      seed = Spec.new_seed
      spec = Composer.new(brief, seed: seed).compose { |fingerprint| taken?(fingerprint, tenant) }
      options = FAMILIES[spec['category']] || FAMILIES['general']
      spec['family'] = options[Digest::SHA256.hexdigest("family:#{seed}").to_i(16) % options.size]
      spec['brief'] = brief
      remember(tenant, spec)
      spec
    rescue StandardError => e
      Rails.logger.warn("[DesignEngine] no design for #{store&.code}: #{e.class} - #{e.message}")
      nil
    end

    # The home page sections of a design, for PageLayout
    def page_layout(spec)
      list = Array(spec && spec['sections']).filter_map do |section|
        next unless PageLayout::TYPES.include?(section['type'].to_s)

        entry = { 'type' => section['type'].to_s }
        entry['count'] = section['count'].to_i if section['count'].to_i.positive?
        entry
      end
      PageLayout.normalize(list).presence || PageLayout::DEFAULT.map(&:dup)
    end

    # Gives an existing store (its current design) a design of its own. Run inside nothing:
    # switches to the store's tenant itself. Words, photos, products and the owner's own
    # section list stay as they are.
    def redesign!(tenant_code, description: nil)
      store = Spree::Store.find_by!(code: tenant_code.to_s)
      Apartment::Tenant.switch(store.code) do
        theme = store.themes.find_by(default: true)
        raise "Store #{store.code} has no active design" unless theme

        text = description.presence ||
               StoreBuild.where(tenant_code: store.code).order(:id).last&.prompt.presence ||
               theme.preferences.to_h.dig('metadata', 'original_prompt').to_s.presence || store.name
        spec = compose(store: store, description: text) or raise 'The design could not be made'
        Spec.save!(theme, spec)
        PageLayout.save!(theme, page_layout(spec)) unless PageLayout.saved?(theme)
        PagePlan.switch_family!(theme: theme, store: store, family: spec['family'])
        "#{store.code}: #{spec['category']} design, family #{spec['family']}, accent #{spec.dig('tokens', 'palette', 'accent')}, " \
          "fonts #{spec.dig('tokens', 'fonts')}"
      end
    end

    def taken?(fingerprint, tenant)
      DesignFingerprint.taken?(fingerprint, except_tenant: tenant)
    rescue StandardError
      false # the fingerprints table is missing: any design is fine
    end

    def remember(tenant, spec)
      DesignFingerprint.record!(tenant_code: tenant, fingerprint: spec['fingerprint'], category: spec['category'])
    rescue StandardError => e
      Rails.logger.warn("[DesignEngine] design of #{tenant} not recorded: #{e.class} - #{e.message}")
    end
  end
end
