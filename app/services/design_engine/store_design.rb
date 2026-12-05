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
  #
  # The builder's Design panel (owner's choices, no AI, about a second):
  #   DesignEngine::StoreDesign.summary(theme)                          what the panel shows
  #   DesignEngine::StoreDesign.redesign!(code)                         "New design"
  #   DesignEngine::StoreDesign.recolour!(store:, theme:, accent: '#hex')  "Colour"
  #   DesignEngine::StoreDesign.refont!(store:, theme:, fonts: 'lora_lato') "Fonts"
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

    # Raised for owner choices that cannot be applied (shown to the owner as is)
    class Refused < StandardError; end

    module_function

    # avoid: a fingerprint not to come back with (the store's current design, on "New design")
    def compose(store:, description:, avoid: nil)
      tenant = store.code.to_s
      brief = Brief.from_text(description)
      seed = Spec.new_seed
      spec = Composer.new(brief, seed: seed).compose { |fingerprint| fingerprint == avoid || taken?(fingerprint, tenant) }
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

    # Gives an existing store (its current design) a new design of its own, different from
    # the one it has. Switches to the store's tenant itself. Words, photos, products and the
    # owner's own section list stay as they are; colours and fonts the owner asked for
    # earlier ("make it blue") make way for the new design.
    def redesign!(tenant_code, description: nil)
      store = Spree::Store.find_by!(code: tenant_code.to_s)
      Apartment::Tenant.switch(store.code) do
        theme = store.themes.find_by(default: true)
        raise "Store #{store.code} has no active design" unless theme

        text = description.presence ||
               StoreBuild.where(tenant_code: store.code).order(:id).last&.prompt.presence ||
               theme.preferences.to_h.dig('metadata', 'original_prompt').to_s.presence || store.name
        current = Spec.for(theme)
        spec = compose(store: store, description: text, avoid: current && current['fingerprint']) or raise 'The design could not be made'
        Spec.save!(theme, spec)
        PageLayout.save!(theme, page_layout(spec)) unless PageLayout.saved?(theme)
        forget_brand!(theme, %w[accent display body])
        PagePlan.switch_family!(theme: theme, store: store, family: spec['family'])
        "#{store.code}: #{spec['category']} design, family #{spec['family']}, accent #{spec.dig('tokens', 'palette', 'accent')}, " \
          "fonts #{spec.dig('tokens', 'fonts')}"
      end
    end

    # The owner's own main colour (buttons, links, highlights). The whole palette is worked
    # out again from it, keeping the page tone (light or dark) and any page colour the owner
    # asked for. Fonts, shapes and layout stay.
    def recolour!(store:, theme:, accent:)
      raise Refused, 'Choose a colour.' unless Palette.hex?(accent)

      spec = own_design!(theme)
      palette = spec.dig('tokens', 'palette') || {}
      background = spec.dig('brief', 'colors', 'background')
      spec['tokens']['palette'] = Palette.build(
        accent: Palette.normalize(accent),
        background: Palette.hex?(background) ? background : nil,
        tone: palette['tone'] == 'dark' ? 'dark' : 'light'
      )
      update!(store, theme, spec, forget: %w[accent])
      spec['tokens']['palette']['accent']
    end

    # One of the tested font pairings (DesignEngine::Typography)
    def refont!(store:, theme:, fonts:)
      raise Refused, 'Those fonts are not available.' unless Typography.known?(fonts)

      spec = own_design!(theme)
      spec['tokens']['fonts'] = fonts.to_s
      update!(store, theme, spec, forget: %w[display body])
      Typography.find(fonts)
    end

    # What the builder's Design panel shows. nil when the store has no design of its own yet.
    #   category   'Food & groceries'
    #   accent / background / ink   the colours in use (an accent the owner asked for wins)
    #   fonts      pairing key in use (nil when the store uses fonts of its own, e.g. moved stores)
    #   font_name  'DM Serif Display & DM Sans'
    #   display    heading font family, for the panel's sample
    #   colours    colour choices for the category, the one in use first
    #   pairings   [{ 'key', 'name', 'display', 'url' }] font choices for the category
    def summary(theme)
      spec = Spec.for(theme)
      return nil unless spec

      recipe = Recipes.find(spec['category'])
      palette = spec.dig('tokens', 'palette') || {}
      brand = PagePlan.brand_of(theme)
      accent = brand['accent'].presence || palette['accent']
      font = Typography.find(spec.dig('tokens', 'fonts'))
      own_fonts = brand['display'].is_a?(Hash) || brand['body'].is_a?(Hash)
      display = brand.dig('display', 'name').presence || font[:display]
      body = brand.dig('body', 'name').presence || font[:body]

      keys = ([font[:key]] + recipe['fonts']).uniq
      {
        'category' => recipe['name'].presence || recipe['key'].to_s.humanize,
        'accent' => accent,
        'background' => palette['background'],
        'ink' => palette['ink'],
        'fonts' => own_fonts ? nil : font[:key],
        'font_name' => display == body ? display : "#{display} & #{body}",
        'display' => display,
        'colours' => ([accent] + recipe['accents'].map { |c| Palette.normalize(c) }).compact.uniq.first(7),
        'pairings' => keys.first(6).map do |key|
          pair = Typography.find(key)
          { 'key' => key, 'name' => pair[:display] == pair[:body] ? pair[:display] : "#{pair[:display]} & #{pair[:body]}",
            'display' => Typography.stack(pair[:display], :display), 'url' => Typography.fonts_url(pair) }
        end
      }
    end

    def own_design!(theme)
      spec = Spec.for(theme)
      raise Refused, 'Your store has no design of its own yet. Choose "New design" first.' unless spec

      spec.deep_dup
    end

    # Saves a changed design, records its new fingerprint and puts it on every page
    def update!(store, theme, spec, forget:)
      spec['fingerprint'] = Composer.new({ 'category' => spec['category'] }, seed: spec['seed']).send(:fingerprint, spec['tokens'], spec['sections'] || [])
      Spec.save!(theme, spec)
      remember(store.code.to_s, spec)
      forget_brand!(theme, forget)
      family = PagePlan.family_of(theme) || (StyleFamily.known?(spec['family']) ? spec['family'] : StyleFamily::DEFAULT)
      PagePlan.switch_family!(theme: theme, store: store, family: family)
    end

    # An earlier colour or font wish (kept as the store's "brand", which wins over the
    # design) makes way for the owner's new choice
    def forget_brand!(theme, keys)
      prefs = (theme.preferences || {}).to_h
      brand_key = prefs.key?('brand') ? 'brand' : (prefs.key?(:brand) ? :brand : nil)
      return unless brand_key && prefs[brand_key].is_a?(Hash)

      brand = prefs[brand_key].reject { |k, _| keys.include?(k.to_s) }
      prefs = prefs.reject { |k, _| k.to_s == 'brand' }
      prefs['brand'] = brand if brand.present?
      theme.update_column(:preferences, prefs)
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