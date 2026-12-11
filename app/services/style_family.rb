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
# Every store built by Tellora has its own design (DesignEngine::StoreDesign): palette,
# font pairing, corner shapes, spacing, photo shape and a variant per home page section,
# made for its products, so no two stores look alike. A store with a design does not use
# a family stylesheet at all: it gets the engine stylesheet (public/design_engine/engine.css)
# and its design as --de-* variables. Older stores without a design keep their family
# until the owner chooses "New design" in the builder.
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

  # The engine stylesheet every store with a design of its own uses (bump after changing it)
  ENGINE_CSS = '/design_engine/engine.css'
  ENGINE_CSS_VERSION = 6
  # Extra home page sections (slider, video, shop the look, brands, countdown): every store
  SECTIONS_CSS = '/design_engine/sections.css'
  SECTIONS_CSS_VERSION = 2
  # Hand-made themes (config/design_engine/themes.yml): the shared look of the 'pro'
  # sections, header and footer (pro.css), then the theme's own details (presets/<name>.css)
  PRO_CSS = '/design_engine/pro.css'
  PRESET_CSS = '/design_engine/presets/%s.css'
  PRO_CSS_VERSION = 4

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

    # The HTML placed in <head>: the store's own design (engine stylesheet + its variables),
    # or for older stores the family stylesheet; then the store's brand (if any) on top.
    def head_code(key, brand: nil, design: nil)
      key = resolve(key)
      family = FAMILIES.fetch(key)
      brand = clean_brand(brand)
      lines = [
        START_MARK,
        %(<link rel="preconnect" href="https://fonts.googleapis.com">),
        %(<link rel="preconnect" href="https://fonts.gstatic.com" crossorigin>)
      ]
      own = design.is_a?(Hash) ? design_code(design) : []
      if own.any?
        lines.concat(own)
        lines.concat(design_brand_code(design, brand)) if brand.present?
      else
        lines << %(<link rel="stylesheet" href="#{family[:fonts]}">)
        lines << %(<link rel="stylesheet" href="/families/#{key}.css?v=#{family[:version]}">)
        lines.concat(brand_code(family, brand)) if brand.present?
      end
      lines << %(<link rel="stylesheet" href="#{SECTIONS_CSS}?v=#{SECTIONS_CSS_VERSION}">)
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

    # The head code a store would have with another design, without saving it
    # (the builder's design previews, ?tl_design=...)
    def preview_head(store, design)
      existing = store.storefront_custom_code_head.to_s.gsub(BLOCK_PATTERN, "\n").strip
      key = known?(design['family']) ? design['family'] : DEFAULT
      [head_code(key, design: design), existing.presence].compact.join("\n")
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

    # The family stylesheet in use, or 'design' for a store using its own design
    def installed_key(store)
      code = store.storefront_custom_code_head.to_s
      return 'design' if code.include?(ENGINE_CSS)

      code[%r{/families/([a-z_]+)\.css}, 1]
    end

    private

    # The store's own design (DesignEngine) as the engine stylesheet plus its values as
    # --de-* variables, and Spree's own variables pointing at them, so every page (home,
    # listing, product, cart, checkout, account) uses it. Every value is checked again
    # here: only hex colours, known font pairings, shapes, spacings and photo shapes reach
    # the page. [] when the design is not usable (the store then keeps its family).
    def design_code(design)
      vars = design_variables(design)
      return [] unless vars

      font = DesignEngine::Typography.find(design.dig('tokens', 'fonts'))
      rules = vars.map { |var, value| "#{var}: #{value};" }
      spree_variables.each { |var, value| rules << "#{var}: #{value} !important;" }
      r, g, b = rgb(vars['--de-accent'])
      rules << "--button-rgb: #{r}, #{g}, #{b} !important;"
      lines = [
        %(<link rel="stylesheet" href="#{DesignEngine::Typography.fonts_url(font)}">),
        %(<link rel="stylesheet" href="#{ENGINE_CSS}?v=#{ENGINE_CSS_VERSION}">)
      ]
      if (theme = DesignEngine::Themes.find(design['personality']))
        lines << %(<link rel="stylesheet" href="#{PRO_CSS}?v=#{PRO_CSS_VERSION}">)
        lines << %(<link rel="stylesheet" href="#{format(PRESET_CSS, theme['stylesheet'])}?v=#{PRO_CSS_VERSION}">)
      end
      lines << "<style>:root { #{rules.join(' ')} }</style>"
      lines
    rescue StandardError => e
      Rails.logger.warn("[StyleFamily] design not used: #{e.class} - #{e.message}")
      []
    end

    # The design's values for engine.css, or nil when its colours are missing
    def design_variables(design)
      tokens = design['tokens'].is_a?(Hash) ? design['tokens'] : {}
      palette = tokens['palette'].is_a?(Hash) ? tokens['palette'] : {}
      c = %w[background surface muted ink ink_soft line accent accent_dark on_accent accent_soft link].to_h do |role|
        value = palette[role].to_s.downcase
        [role, value.match?(HEX_COLOR) ? value : nil]
      end
      return nil unless c.values_at('background', 'ink', 'accent', 'on_accent').all?

      bg = c['background']
      ink = c['ink']
      c['surface'] ||= bg
      c['muted'] ||= mix(bg, ink, 0.04)
      c['ink_soft'] ||= mix(ink, bg, 0.35)
      c['line'] ||= mix(ink, bg, 0.85)
      c['accent_dark'] ||= shade(c['accent'], 0.82)
      c['accent_soft'] ||= mix(c['accent'], bg, 0.85)
      c['link'] ||= DesignEngine::Palette.readable(c['accent'], bg, 4.5)
      dark = palette['tone'].to_s == 'dark'

      # The dark band (top bar, banner, footer): the page's ink on a light store,
      # a deeper shade of the page on a dark one
      band = dark ? mix(bg, '#000000', 0.35) : ink
      band_text = dark ? ink : bg
      band_soft = DesignEngine::Palette.readable(mix(band_text, band, 0.22), band, 4.5)
      band_line = mix(band, band_text, 0.16)
      band_deep = dark ? mix(bg, '#000000', 0.55) : shade(ink, 0.72)

      # The deep brand colour of the store's personality (header, footer, promo band)
      brand = palette['brand'].to_s.downcase.match?(HEX_COLOR) ? palette['brand'].to_s.downcase : band
      on_brand = DesignEngine::Palette.best_text_on(brand)
      areas = {
        'page' => [bg, ink, c['ink_soft'], c['line']],
        'band' => [band, band_text, band_soft, band_line],
        'brand' => area(brand, on_brand),
        'accent' => area(c['accent'], c['on_accent']),
        'soft' => [c['accent_soft'], DesignEngine::Palette.readable(ink, c['accent_soft'], 7.0),
                   DesignEngine::Palette.readable(c['ink_soft'], c['accent_soft'], 4.5), mix(c['accent_soft'], ink, 0.12)]
      }
      header_key = areas.key?(tokens['header'].to_s) ? tokens['header'].to_s : 'page'
      footer_key = areas.key?(tokens['footer'].to_s) ? tokens['footer'].to_s : 'band'
      # A footer filled with the accent colour (cyan, hot pink, lime) dominates the page: the
      # footer always takes the deep brand colour, the accent only marks it (top line, links)
      footer_key = 'brand' if footer_key == 'accent'
      top_key = areas.key?(tokens['top'].to_s) ? tokens['top'].to_s : 'band'
      header, footer, top = areas.values_at(header_key, footer_key, top_key)
      heading = %w[plain bar caps].include?(tokens['heading'].to_s) ? tokens['heading'].to_s : 'plain'

      font = DesignEngine::Typography.find(tokens['fonts'])
      shape = DesignEngine::Recipes::SHAPES[tokens['shape'].to_s] || DesignEngine::Recipes::SHAPES['soft']
      density = DesignEngine::Recipes::DENSITIES[tokens['density'].to_s] || DesignEngine::Recipes::DENSITIES['regular']
      ratio = DesignEngine::Recipes::RATIOS.include?(tokens['photo_ratio'].to_s) ? tokens['photo_ratio'].to_s : '4/5'
      arch = tokens['photo_frame'].to_s == 'arch'
      br, bg_g, bb = rgb(bg)

      {
        '--de-bg' => bg, '--de-surface' => c['surface'], '--de-muted' => c['muted'], '--de-ink' => ink,
        '--de-ink-soft' => c['ink_soft'], '--de-line' => c['line'], '--de-accent' => c['accent'],
        '--de-accent-dark' => c['accent_dark'], '--de-on-accent' => c['on_accent'], '--de-accent-soft' => c['accent_soft'],
        '--de-link' => c['link'],
        '--de-band' => band, '--de-band-text' => band_text, '--de-band-soft' => band_soft,
        '--de-band-line' => band_line, '--de-band-deep' => band_deep,
        '--de-ph-1' => mix(c['accent'], bg, 0.88), '--de-ph-2' => mix(c['accent'], bg, 0.7),
        '--de-brand' => brand, '--de-on-brand' => on_brand,
        '--de-brand-accent' => DesignEngine::Palette.contrast(c['accent'], brand) >= 3 ? c['accent'] : on_brand,
        '--de-header-bg' => header_key == 'page' ? "rgba(#{br}, #{bg_g}, #{bb}, 0.94)" : header[0],
        '--de-header-ink' => header[1], '--de-header-line' => header[3],
        '--de-footer-bg' => footer[0], '--de-footer-ink' => footer[1], '--de-footer-soft' => footer[2],
        '--de-footer-line' => footer[3], '--de-footer-deep' => deeper(footer[0], footer[1]),
        '--de-top-bg' => top[0], '--de-top-ink' => top[1],
        '--de-head-case' => heading == 'plain' ? (font[:display_case] == 'uppercase' ? 'uppercase' : 'none') : 'uppercase',
        '--de-head-tracking' => heading == 'caps' ? '0.14em' : "#{font[:tracking].to_f}em",
        '--de-head-size' => { 'plain' => '1', 'bar' => '0.85', 'caps' => '0.62' }[heading],
        '--de-head-bar' => heading == 'bar' ? c['accent'] : 'transparent',
        '--de-head-bar-h' => heading == 'bar' ? '4px' : '0px',
        '--de-display' => DesignEngine::Typography.stack(font[:display], :display),
        '--de-body' => DesignEngine::Typography.stack(font[:body], :body),
        '--de-display-weight' => font[:display_weight].to_i.to_s,
        '--de-display-case' => font[:display_case] == 'uppercase' ? 'uppercase' : 'none',
        '--de-tracking' => "#{font[:tracking].to_f}em",
        '--de-scale' => font[:scale].to_f.to_s,
        '--de-radius' => shape['radius'],
        '--de-button-radius' => shape['button_radius'],
        '--de-photo-radius' => arch ? '999px 999px 0 0' : shape['radius'],
        '--de-ratio' => ratio.sub('/', ' / '),
        '--de-space' => density['space']
      }
    end

    # Background, text, soft text and line colours of a coloured area (header, footer, top bar)
    def area(background, text)
      soft = DesignEngine::Palette.readable(mix(text, background, 0.22), background, 4.5)
      [background, text, soft, mix(background, text, 0.18)]
    end

    # The footer's bottom strip: a little deeper than the footer
    def deeper(background, text)
      DesignEngine::Palette.luminance(background) < 0.3 ? shade(background, 0.8) : mix(background, text, 0.07)
    end

    # Spree's own theme variables, pointing at the design's
    def spree_variables
      {
        '--primary' => 'var(--de-accent)', '--accent' => 'var(--de-muted)', '--accent-100' => 'var(--de-surface)',
        '--neutral' => 'var(--de-ink-soft)', '--background' => 'var(--de-bg)', '--text' => 'var(--de-ink)',
        '--border-default-color' => 'var(--de-line)', '--border-default-radius' => 'var(--de-radius)',
        '--button' => 'var(--de-accent)', '--button-text' => 'var(--de-on-accent)',
        '--button-hover' => 'var(--de-accent-dark)', '--button-hover-text' => 'var(--de-on-accent)',
        '--button-border-radius' => 'var(--de-button-radius)', '--button-border-width' => '1.5px',
        '--secondary-button' => 'transparent', '--secondary-button-text' => 'var(--de-ink)',
        '--secondary-button-hover' => 'var(--de-ink)', '--secondary-button-hover-text' => 'var(--de-bg)',
        '--input' => 'var(--de-line)', '--input-bg' => 'var(--de-surface)', '--input-text' => 'var(--de-ink)',
        '--input-focus-bg' => 'var(--de-surface)', '--input-border-radius' => 'var(--de-radius)',
        '--neutral-50' => 'var(--de-muted)', '--neutral-100' => 'var(--de-muted)', '--neutral-200' => 'var(--de-line)',
        '--neutral-300' => 'var(--de-line)', '--neutral-400' => 'var(--de-ink-soft)', '--neutral-500' => 'var(--de-ink-soft)',
        '--neutral-600' => 'var(--de-ink-soft)', '--neutral-700' => 'var(--de-ink)', '--neutral-800' => 'var(--de-ink)',
        '--neutral-900' => 'var(--de-ink)', '--font-body' => 'var(--de-body)'
      }
    end

    # The store's own accent colour and fonts on top of its design
    def design_brand_code(design, brand)
      lines = []
      specs = %w[display body].filter_map { |role| brand.dig(role, 'spec') }.uniq
      if specs.any?
        lines << %(<link rel="stylesheet" href="https://fonts.googleapis.com/css2?#{specs.map { |s| "family=#{s}" }.join('&')}&display=swap">)
      end

      rules = []
      if (accent = brand['accent'])
        background = design.dig('tokens', 'palette', 'background').to_s
        background = '#ffffff' unless background.match?(HEX_COLOR)
        r, g, b = rgb(accent)
        rules << "--de-accent: #{accent};"
        rules << "--de-accent-dark: #{shade(accent, 0.82)};"
        rules << "--de-on-accent: #{text_on(accent)};"
        rules << "--de-accent-soft: #{mix(accent, background, 0.85)};"
        rules << "--de-link: #{DesignEngine::Palette.readable(accent, background, 4.5)};"
        rules << "--button-rgb: #{r}, #{g}, #{b} !important;"
      end
      rules << "--de-display: '#{brand.dig('display', 'name')}', Georgia, serif;" if brand['display']
      rules << "--de-body: '#{brand.dig('body', 'name')}', 'Segoe UI', system-ui, sans-serif;" if brand['body']
      lines << "<style>:root { #{rules.join(' ')} }</style>" if rules.any?
      lines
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