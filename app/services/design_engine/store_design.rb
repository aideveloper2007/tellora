# frozen_string_literal: true

require 'digest'

module DesignEngine
  # A store's own design, made when the store is built (PagePlan.apply!), without AI:
  #
  #   spec = DesignEngine::StoreDesign.compose(store: store, description: 'Running shoes for city runners')
  #   spec['family']    # the style family that carries it ('modern_minimal', ...)
  #   spec['tokens']    # palette, fonts, shapes, spacing, photo style
  #   spec['sections']  # home page sections in the recipe's order
  #   spec['personality']  # bold | editorial | market | luxury | playful (DesignEngine::Personality)
  #
  # Four different designs of the same store to choose from (nothing saved until one is used):
  #   DesignEngine::StoreDesign.choices(store: store, description: '...')   # [spec, spec, spec, spec]
  #
  # The builder's "Choose your design" (the store's current design + 3 other personalities,
  # shown live on the store's home page with ?tl_design=<token>):
  #   DesignEngine::StoreDesign.offer_choices!(store:, theme:)     # [{ 'index', 'label', 'token', ... }]
  #   DesignEngine::StoreDesign.preview(theme, token)              # the design to show, or nil
  #   DesignEngine::StoreDesign.use_choice!(store:, theme:, version:, index:)
  #   DesignEngine::StoreDesign.picked?(theme) / dismiss_choices!(theme)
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
  #
  # The builder chat ("make it brown and cream", "more elegant fonts", "undo the colours"):
  #   DesignEngine::StoreDesign.restyle!(store:, theme:, page: '#hex', deep: '#hex', accent: '#hex', fonts: 'key')
  #   DesignEngine::StoreDesign.undo_style!(store:, theme:)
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

    CHOICES_KEY = 'design_choices'   # theme preference: the designs on offer
    PREVIOUS_KEY = 'design_previous' # theme preference: colours and fonts before the last chat change
    PICKED_KEY = 'design_picked'     # theme preference: the owner has chosen (or closed the picker)
    PREVIEW_FOR = 2.hours

    module_function

    # avoid:       a fingerprint not to come back with (the store's current design, on "New design")
    # personality: bold | editorial | market | luxury | playful; nil picks one at random
    # record:      false for previews (the fingerprint is recorded when a design is used)
    def compose(store:, description:, avoid: nil, personality: nil, record: true)
      tenant = store.code.to_s
      brief = description.is_a?(Hash) ? description : Brief.from_text(description)
      seed = Spec.new_seed
      # A kind of store with a hand-made theme (themes.yml) gets it; others a random personality
      personality = Personality.known?(personality) ? personality.to_s : Personality.pick(Random.new, 1, category: brief['category']).first
      spec = Composer.new(brief, seed: seed, personality: personality)
                     .compose { |fingerprint| fingerprint == avoid || taken?(fingerprint, tenant) }
      options = FAMILIES[spec['category']] || FAMILIES['general']
      spec['family'] = options[Digest::SHA256.hexdigest("family:#{seed}").to_i(16) % options.size]
      spec['brief'] = brief
      remember(tenant, spec) if record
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

        text = description.presence || description_for(store, theme)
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

    # count designs of the same store, each with a different personality, for the owner to
    # choose from. Nothing is recorded: call use_choice! with the one picked.
    def choices(store:, description:, count: 4)
      brief = Brief.from_text(description)
      Personality.pick(Random.new, count, category: brief['category']).filter_map do |name|
        compose(store: store, description: brief, personality: name, record: false)
      end
    end

    # The designs the owner can choose from: the store's current design first, then other
    # personalities. Kept on the theme until one is used. Returns what the picker shows.
    def offer_choices!(store:, theme:, count: 4)
      current = Spec.for(theme)
      brief = current.is_a?(Hash) && current['brief'].is_a?(Hash) ? current['brief'] : Brief.from_text(description_for(store, theme))
      kind = current.is_a?(Hash) ? current['category'] : brief['category']
      names = Personality.pick(Random.new, Personality.all.size, category: kind).reject { |n| current && n == (current['personality'] || 'editorial') }
      specs = current ? [current] : []
      names.each do |name|
        break if specs.size >= count

        spec = compose(store: store, description: brief, personality: name, record: false)
        specs << spec if spec
      end
      version = SecureRandom.hex(6)
      write_pref!(theme, CHOICES_KEY, { 'version' => version, 'specs' => specs, 'at' => Time.current.iso8601 })
      specs.each_with_index.map { |spec, index| choice_card(store, spec, version, index, current: current && index.zero?) }
    end

    # The design a preview token asks for (only this store's, only the designs on offer now)
    def preview(theme, token)
      tenant, version, index = preview_verifier.verified(token.to_s, purpose: :design_preview)
      return nil unless tenant.to_s == Apartment::Tenant.current.to_s

      choice(theme, version, index)
    rescue StandardError
      nil
    end

    def choice(theme, version, index)
      offer = read_pref(theme, CHOICES_KEY)
      return nil unless offer.is_a?(Hash) && offer['version'].to_s == version.to_s

      spec = Array(offer['specs'])[index.to_i]
      spec.is_a?(Hash) && spec['tokens'].is_a?(Hash) ? spec : nil
    end

    # Makes the chosen design the store's own: colours, fonts, header and footer, and the
    # home page sections of that personality. Words, photos and products stay.
    def use_choice!(store:, theme:, version:, index:)
      spec = choice(theme, version, index)
      raise Refused, 'These designs are no longer on offer. Choose "New design" to see new ones.' unless spec

      if spec['fingerprint'] != Spec.for(theme)&.dig('fingerprint')
        Spec.save!(theme, spec)
        PageLayout.save!(theme, page_layout(spec))
        remember(store.code.to_s, spec)
        forget_brand!(theme, %w[accent display body])
        family = StyleFamily.known?(spec['family']) ? spec['family'] : (PagePlan.family_of(theme) || StyleFamily::DEFAULT)
        PagePlan.switch_family!(theme: theme, store: store, family: family)
      end
      write_pref!(theme, CHOICES_KEY, nil)
      write_pref!(theme, PICKED_KEY, true)
      spec
    end

    def picked?(theme)
      read_pref(theme, PICKED_KEY) == true
    end

    # The owner closed the picker: keep the design they have
    def dismiss_choices!(theme)
      write_pref!(theme, PICKED_KEY, true)
    end

    def choice_card(store, spec, version, index, current: false)
      font = Typography.find(spec.dig('tokens', 'fonts'))
      palette = spec.dig('tokens', 'palette') || {}
      {
        'index' => index,
        'version' => version,
        'current' => current ? true : false,
        'label' => Personality.label(spec['personality']),
        'fonts' => font[:display] == font[:body] ? font[:display] : "#{font[:display]} & #{font[:body]}",
        'colours' => [(palette['brand'] unless spec['personality'].to_s.in?(['', 'editorial'])), palette['accent'], palette['background']].compact.uniq,
        'token' => preview_verifier.generate([store.code.to_s, version, index], expires_in: PREVIEW_FOR, purpose: :design_preview)
      }
    end

    def description_for(store, theme)
      StoreBuild.where(tenant_code: store.code).order(:id).last&.prompt.presence ||
        theme.preferences.to_h.dig('metadata', 'original_prompt').to_s.presence || store.name
    end

    def preview_verifier
      Rails.application.message_verifier('tellora-design-preview')
    end

    def read_pref(theme, key)
      prefs = (theme.preferences || {}).to_h
      prefs[key] || prefs[key.to_sym]
    end

    def write_pref!(theme, key, value)
      prefs = (theme.preferences || {}).to_h.reject { |k, _| k.to_s == key }
      prefs[key] = value unless value.nil?
      theme.update_column(:preferences, prefs)
    end

    # The owner's own main colour (buttons, links, highlights). The whole palette is worked
    # out again from it, keeping the page tone (light or dark) and any page colour the owner
    # asked for. Fonts, shapes and layout stay.
    def recolour!(store:, theme:, accent:)
      raise Refused, 'Choose a colour.' unless Palette.hex?(accent)

      spec = own_design!(theme)
      palette = spec.dig('tokens', 'palette') || {}
      background = spec.dig('brief', 'colors', 'background')
      # a personality's own page colour (white, tinted, near-black) stays
      background = palette['background'] unless Palette.hex?(background) || %w[editorial].include?(spec['personality'].to_s) || spec['personality'].nil?
      new_palette = Palette.build(
        accent: Palette.normalize(accent),
        background: Palette.hex?(background) ? background : nil,
        tone: palette['tone'] == 'dark' ? 'dark' : 'light'
      )
      # the deep brand colour (header, footer, promo band) stays as it was
      if Palette.hex?(palette['brand'])
        new_palette['brand'] = palette['brand']
        new_palette['on_brand'] = Palette.best_text_on(palette['brand'])
      end
      spec['tokens']['palette'] = new_palette
      update!(store, theme, spec, forget: %w[accent])
      spec['tokens']['palette']['accent']
    end

    # Colours and / or fonts from the builder chat, all in one change. Any of page (page
    # colour), deep (header, footer, bands), accent (buttons, links) and fonts (a pairing key)
    # can be nil: it stays as it is. The palette is worked out again, so text always reads
    # on the page and on the deep colour. The colours and fonts before are kept for undo_style!.
    # Returns what changed: { 'page', 'deep', 'accent', 'fonts' } (the values in use now).
    def restyle!(store:, theme:, page: nil, deep: nil, accent: nil, fonts: nil)
      page = Palette.hex?(page) ? Palette.normalize(page) : nil
      deep = Palette.hex?(deep) ? Palette.normalize(deep) : nil
      accent = Palette.hex?(accent) ? Palette.normalize(accent) : nil
      fonts = Typography.known?(fonts) ? fonts.to_s : nil
      raise Refused, 'Tell me the colours or fonts you would like.' unless page || deep || accent || fonts

      spec = own_design!(theme)
      before = { 'palette' => spec.dig('tokens', 'palette'), 'fonts' => spec.dig('tokens', 'fonts') }
      palette = spec.dig('tokens', 'palette') || {}
      changed = {}

      if page || deep || accent
        background = page || palette['background']
        new_palette = Palette.build(accent: accent || palette['accent'] || '#111111', background: background)
        brand = deep || palette['brand']
        # text on the deep colour is white or near-black, whichever reads (on_brand)
        if Palette.hex?(brand)
          new_palette['brand'] = brand
          new_palette['on_brand'] = Palette.best_text_on(brand)
          if Palette.luminance(new_palette['accent']) > 0.45 && Palette.contrast(brand, new_palette['background']) >= 4.5
            new_palette['link'] = brand
          end
        end
        spec['tokens']['palette'] = new_palette
        changed['page'] = new_palette['background'] if page
        changed['deep'] = new_palette['brand'] if deep
        changed['accent'] = new_palette['accent'] if accent
      end
      if fonts
        spec['tokens']['fonts'] = fonts
        changed['fonts'] = fonts
      end

      update!(store, theme, spec, forget: (page || deep || accent ? %w[accent] : []) + (fonts ? %w[display body] : []))
      write_pref!(theme, PREVIOUS_KEY, before)
      changed
    end

    # Back to the colours and fonts before the last chat change (once: undoing again
    # goes back to the change)
    def undo_style!(store:, theme:)
      before = read_pref(theme, PREVIOUS_KEY)
      raise Refused, 'There is no earlier colour or font change to go back to.' unless before.is_a?(Hash) && before['palette'].is_a?(Hash)

      spec = own_design!(theme)
      now = { 'palette' => spec.dig('tokens', 'palette'), 'fonts' => spec.dig('tokens', 'fonts') }
      spec['tokens']['palette'] = before['palette']
      spec['tokens']['fonts'] = before['fonts'] if Typography.known?(before['fonts'])
      update!(store, theme, spec, forget: %w[accent display body])
      write_pref!(theme, PREVIOUS_KEY, now)
      true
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
        'colours' => ([accent] + Personality.colour_sets(recipe['key']).map { |set| Palette.normalize(set[1]) }).compact.uniq.first(7),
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