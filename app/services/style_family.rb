# frozen_string_literal: true

# Designer-made style families for Tellora stores.
#
# A family is a complete, hand-built look (fonts, colours, spacing, product card,
# header, footer and home page sections). The AI never writes CSS: it only picks
# a family and writes the words and photo searches for the sections.
#
# The family stylesheet reaches every storefront page through the store's
# "custom code in <head>" field, inside marker comments. Anything the owner has
# written in that field outside the markers is kept untouched.
#
# Every store built by Tellora also gets its own design on top of the family
# (DesignEngine::StoreDesign): a whole palette, a font pairing and corner shapes made for
# its products, so no two stores look alike. The family keeps the layout.
#
# A store moved from another platform, or one whose owner asked for a colour in the
# builder ("make it blue"), also gets its own brand on top: accent colour and fonts
# (see .clean_brand). The brand wins over the design.
class StyleFamily
  START_MARK = '<!-- tellora:style-family:start -->'
  END_MARK   = '<!-- tellora:style-family:end -->'
  BLOCK_PATTERN = /\n?#{Regexp.escape(START_MARK)}.*?#{Regexp.escape(END_MARK)}\n?/m

  FAMILIES = {
    'warm_artisan' => {
      name: 'Warm Artisan',
      version: 1,
      fonts: 'https://fonts.googleapis.com/css2?family=Fraunces:ital,opsz,wght@0,9..144,400;0,9..144,600;0,9..144,700;1,9..144,400&family=Karla:wght@400;500;600;700&display=swap',
      fits: 'Food, coffee, tea, bakery, handmade goods, crafts, candles, ceramics, organic and farm products, home and kitchen',
      summary: 'Kraft paper, espresso and cherry red. Warm and handmade.',
      swatch: { background: '#efe6da', ink: '#1f1510', accent: '#8e2a22', display: "'Fraunces', Georgia, serif" },
      vars: { accent: '--wa-cherry', accent_dark: '--wa-cherry-dark', display: '--wa-display', body: '--wa-body', button_rgb: true },
      # Palette roles of a store's own design -> this family's variables
      palette: { 'background' => '--wa-paper', 'surface' => '--wa-surface', 'ink' => '--wa-ink', 'ink_soft' => '--wa-ink-soft',
                 'line' => '--wa-line', 'accent' => '--wa-cherry', 'accent_dark' => '--wa-cherry-dark', 'decor' => '--wa-crema',
                 'footer_text' => '--wa-footer-text', 'footer_line' => '--wa-footer-line' }
    },
    'editorial_luxury' => {
      name: 'Editorial Luxury',
      version: 1,
      fonts: 'https://fonts.googleapis.com/css2?family=Cormorant+Garamond:ital,wght@0,400;0,500;0,600;1,400;1,500&family=Manrope:wght@400;500;600&display=swap',
      fits: 'Fashion, clothing, shoes, bags, beauty, skincare, perfume, lifestyle and design-led brands',
      summary: 'Ivory and olive, big photos. Like a fashion magazine.',
      swatch: { background: '#fbfaf8', ink: '#161514', accent: '#3e4436', display: "'Cormorant Garamond', Georgia, serif" },
      vars: { accent: '--el-olive', accent_dark: '--el-olive-dark', display: '--el-display', body: '--el-body' },
      palette: { 'background' => '--el-paper', 'muted' => '--el-stone', 'ink' => '--el-ink', 'ink_soft' => '--el-ink-soft',
                 'line' => '--el-line', 'accent' => '--el-olive', 'accent_dark' => '--el-olive-dark' }
    },
    'modern_minimal' => {
      name: 'Modern Minimal',
      version: 1,
      fonts: 'https://fonts.googleapis.com/css2?family=Marcellus&family=Jost:wght@300;400;500&display=swap',
      fits: 'Jewellery, watches, accessories, cosmetics, gifts, electronics, home decor and anything small and precious',
      summary: 'White space, soft stone and gold. Arched photo frames.',
      swatch: { background: '#f5f3f0', ink: '#232120', accent: '#a8834d', display: "'Marcellus', Georgia, serif" },
      vars: { accent: '--mm-gold', accent_dark: '--mm-gold-dark', display: '--mm-display', body: '--mm-body' },
      palette: { 'background' => '--mm-paper', 'surface' => '--mm-mist', 'muted' => '--mm-stone', 'ink' => '--mm-ink',
                 'ink_soft' => '--mm-ink-soft', 'line' => '--mm-line', 'accent' => '--mm-gold', 'accent_dark' => '--mm-gold-dark' }
    }
  }.freeze

  # Corner shapes of a design: cards and fields / buttons
  SHAPE_RADIUS = {
    'sharp' => %w[0px 0px], 'soft' => %w[6px 8px], 'rounded' => %w[12px 999px], 'pill' => %w[14px 999px]
  }.freeze

  DEFAULT = 'warm_artisan'

  HEX_COLOR = /\A#\h{6}\z/
  FONT_NAME = /\A[A-Za-z0-9 ]{2,40}\z/
  FONT_SPEC = /\A[A-Za-z0-9+]{2,60}(:wght@[0-9;]{3,20})?\z/

  class << self
    def known?(key)
      FAMILIES.key?(key.to_s)
    end

    def keys
      FAMILIES.keys
    end

    # Short list sent to the AI so it can choose a family
    def catalogue
      FAMILIES.map { |key, f| { 'key' => key, 'name' => f[:name], 'fits' => f[:fits] } }
    end

    def resolve(key)
      known?(key) ? key.to_s : DEFAULT
    end

    # The HTML placed in <head> for a family, plus the store's own design and brand (if any)
    def head_code(key, brand: nil, design: nil)
      key = resolve(key)
      family = FAMILIES.fetch(key)
      brand = clean_brand(brand)
      lines = [
        START_MARK,
        %(<link rel="preconnect" href="https://fonts.googleapis.com">),
        %(<link rel="preconnect" href="https://fonts.gstatic.com" crossorigin>),
        # the family's own fonts, unless the store's design brings its own
        (%(<link rel="stylesheet" href="#{family[:fonts]}">) unless design.is_a?(Hash) && design['tokens'].is_a?(Hash)),
        %(<link rel="stylesheet" href="/families/#{key}.css?v=#{family[:version]}">)
      ].compact
      lines.concat(design_code(family, design)) if design.is_a?(Hash)
      lines.concat(brand_code(family, brand)) if brand.present?
      lines << END_MARK
      lines.join("\n")
    end

    # Only safe, known values from an imported brand: a hex accent colour and
    # Google Fonts that exist. Anything else is dropped. Returns a plain Hash or {}.
    def clean_brand(raw)
      return {} unless raw.is_a?(Hash)

      raw = raw.deep_stringify_keys
      out = {}
      accent = raw['accent'].to_s.downcase
      out['accent'] = accent if accent.match?(HEX_COLOR)

      # As read from a site: { 'fonts' => { 'display' => {...} } }; as stored: { 'display' => {...} }
      fonts = raw['fonts'].is_a?(Hash) ? raw['fonts'] : raw
      %w[display body].each do |role|
        font = fonts[role].is_a?(Hash) ? fonts[role] : {}
        name = font['name'].to_s
        spec = font['spec'].to_s
        next unless name.match?(FONT_NAME) && spec.match?(FONT_SPEC)

        out[role] = { 'name' => name, 'spec' => spec }
      end
      out
    end

    # Put the family into the store's head code, replacing any earlier family block.
    # Spree::Store lives in the public schema, so this works from any tenant.
    def install!(store, key, brand: nil, design: nil)
      existing = store.storefront_custom_code_head.to_s.gsub(BLOCK_PATTERN, "\n").strip
      code = [head_code(key, brand: brand, design: design), existing.presence].compact.join("\n")
      store.update_columns(storefront_custom_code_head: code, updated_at: Time.current)
      store.touch
    end

    # Take the family out again, keeping the owner's own code
    def remove!(store)
      existing = store.storefront_custom_code_head.to_s.gsub(BLOCK_PATTERN, "\n").strip
      store.update_columns(storefront_custom_code_head: existing.presence, updated_at: Time.current)
      store.touch
    end

    # Google Fonts for the style picker cards (all families in one request)
    def all_fonts_url
      families = FAMILIES.values.flat_map { |f| f[:fonts][/css2\?(.*)&display=/, 1].to_s.split('&') }
      "https://fonts.googleapis.com/css2?#{families.uniq.join('&')}&display=swap"
    end

    def installed_key(store)
      store.storefront_custom_code_head.to_s[%r{/families/([a-z_]+)\.css}, 1]
    end

    private

    # The store's own design (DesignEngine): its fonts and its whole palette and shapes, on
    # top of the family's variables and Spree's own, so every page (home, listing, product,
    # cart, checkout, account) uses it. Every value is checked again here: only hex colours,
    # known font pairings and known shapes reach the page.
    def design_code(family, design)
      tokens = design['tokens'].is_a?(Hash) ? design['tokens'] : {}
      palette = tokens['palette'].is_a?(Hash) ? tokens['palette'] : {}
      colors = %w[background surface muted ink ink_soft line accent accent_dark on_accent accent_soft].to_h do |role|
        value = palette[role].to_s.downcase
        [role, value.match?(HEX_COLOR) ? value : nil]
      end
      return [] unless colors.values_at('background', 'ink', 'accent', 'on_accent').all?

      colors['surface'] ||= colors['background']
      colors['muted'] ||= colors['surface']
      colors['ink_soft'] ||= colors['ink']
      colors['line'] ||= mix(colors['ink'], colors['background'], 0.85)
      colors['accent_dark'] ||= shade(colors['accent'], 0.82)
      colors['accent_soft'] ||= mix(colors['accent'], colors['background'], 0.85)
      colors['decor'] = mix(colors['accent'], colors['background'], 0.45)
      colors['footer_text'] = mix(colors['ink'], colors['background'], 0.8)
      colors['footer_line'] = mix(colors['ink'], colors['background'], 0.18)

      font = DesignEngine::Typography.find(tokens['fonts'])
      display = DesignEngine::Typography.stack(font[:display], :display)
      body = DesignEngine::Typography.stack(font[:body], :body)
      card_radius, button_radius = SHAPE_RADIUS[tokens['shape'].to_s] || SHAPE_RADIUS['soft']
      r, g, b = rgb(colors['accent'])

      accent_var = "var(#{family[:vars][:accent]})"
      accent_dark_var = "var(#{family[:vars][:accent_dark]})"
      rules = family[:palette].map { |role, var| "#{var}: #{colors[role]};" }
      rules << "#{family[:vars][:display]}: #{display};"
      rules << "#{family[:vars][:body]}: #{body};"
      {
        '--primary' => accent_var, '--accent' => colors['muted'], '--accent-100' => colors['surface'],
        '--neutral' => colors['ink_soft'], '--background' => colors['background'], '--text' => colors['ink'],
        '--border-default-color' => colors['line'], '--border-default-radius' => card_radius,
        '--button' => accent_var, '--button-rgb' => "#{r}, #{g}, #{b}", '--button-text' => colors['on_accent'],
        '--button-hover' => accent_dark_var, '--button-hover-text' => colors['on_accent'],
        '--button-border-radius' => button_radius,
        '--secondary-button-text' => colors['ink'], '--secondary-button-hover' => colors['ink'],
        '--secondary-button-hover-text' => colors['background'],
        '--input' => colors['line'], '--input-bg' => colors['surface'], '--input-text' => colors['ink'],
        '--input-border-radius' => card_radius,
        '--neutral-50' => mix(colors['ink'], colors['background'], 0.96), '--neutral-100' => colors['muted'],
        '--neutral-200' => colors['line'], '--neutral-300' => mix(colors['ink'], colors['background'], 0.72),
        '--neutral-400' => mix(colors['ink'], colors['background'], 0.55), '--neutral-500' => mix(colors['ink'], colors['background'], 0.42),
        '--neutral-600' => colors['ink_soft'], '--neutral-700' => mix(colors['ink'], colors['background'], 0.2),
        '--neutral-800' => mix(colors['ink'], colors['background'], 0.1), '--neutral-900' => colors['ink'],
        '--font-body' => body
      }.each { |var, value| rules << "#{var}: #{value} !important;" }

      [
        %(<link rel="stylesheet" href="#{DesignEngine::Typography.fonts_url(font)}">),
        "<style>:root { #{rules.join(' ')} }</style>"
      ]
    rescue StandardError => e
      Rails.logger.warn("[StyleFamily] design not used: #{e.class} - #{e.message}")
      []
    end

    # The store's own accent colour and fonts, on top of the family's variables
    def brand_code(family, brand)
      vars = family[:vars]
      lines = []
      specs = %w[display body].filter_map { |role| brand.dig(role, 'spec') }.uniq
      if specs.any?
        lines << %(<link rel="stylesheet" href="https://fonts.googleapis.com/css2?#{specs.map { |s| "family=#{s}" }.join('&')}&display=swap">)
      end

      rules = []
      if (accent = brand['accent'])
        rules << "#{vars[:accent]}: #{accent};"
        rules << "#{vars[:accent_dark]}: #{shade(accent, 0.82)};"
        r, g, b = rgb(accent)
        text = text_on(accent)
        rules << "--button-rgb: #{r}, #{g}, #{b} !important;"
        rules << "--button-text: #{text} !important;"
        rules << "--button-hover-text: #{text} !important;"
      end
      rules << "#{vars[:display]}: '#{brand.dig('display', 'name')}', Georgia, serif;" if brand['display']
      rules << "#{vars[:body]}: '#{brand.dig('body', 'name')}', 'Segoe UI', system-ui, sans-serif;" if brand['body']
      lines << "<style>:root { #{rules.join(' ')} }</style>" if rules.any?
      lines
    end

    def rgb(hex)
      [hex[1, 2], hex[3, 2], hex[5, 2]].map { |part| part.to_i(16) }
    end

    # White or near-black text, whichever reads better on the colour
    def text_on(hex)
      lum = rgb(hex).map do |c|
        v = c / 255.0
        v <= 0.03928 ? v / 12.92 : ((v + 0.055) / 1.055)**2.4
      end.zip([0.2126, 0.7152, 0.0722]).sum { |v, w| v * w }
      (1.05 / (lum + 0.05)) >= ((lum + 0.05) / 0.0625) ? '#ffffff' : '#111111'
    end

    # a and b mixed: amount_of_b 0 = a, 1 = b
    def mix(a, b, amount_of_b)
      format('#%02x%02x%02x', *rgb(a).zip(rgb(b)).map { |x, y| (x + ((y - x) * amount_of_b)).round.clamp(0, 255) })
    end

    # Darker version of a colour (factor 0.82 = 18% darker), for hover states
    def shade(hex, factor)
      format('#%02x%02x%02x', *rgb(hex).map { |c| (c * factor).round.clamp(0, 255) })
    end
  end
end