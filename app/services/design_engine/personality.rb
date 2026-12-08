# frozen_string_literal: true

module DesignEngine
  # A store's personality: the overall character of its design, on top of its category
  # recipe. The same store (same products, same words) looks completely different in
  # each one: colours, fonts, header and footer, headings, and which home page sections
  # it has, in which style.
  #
  #   bold       Bold retail: deep brand colour + one vivid accent, dark header, square
  #              product cards, category mosaic, promo band, uppercase headings with a bar
  #   editorial  Calm and spacious: the category recipe as it is (serif, soft colours)
  #   market     Busy shop: strong colour header, many small products, category strip
  #   luxury     Dark page, gold accent, big photos, few products, airy
  #   playful    Bright colour, tinted page, round shapes, friendly fonts
  #
  #   DesignEngine::Personality.apply!(tokens, sections, name, rng:, recipe:, owner_accent:)
  #   DesignEngine::Personality.pick(rng, count)   different personalities for previews
  module Personality
    NAMES = %w[bold editorial market luxury playful].freeze
    LABELS = {
      'bold' => 'Bold retail', 'editorial' => 'Editorial', 'market' => 'Market',
      'luxury' => 'Luxury', 'playful' => 'Playful'
    }.freeze

    # Vivid accents for bold retail, as OKLCH lightness / chroma / hue
    VIVID = [[0.92, 0.2, 112], [0.72, 0.19, 50], [0.64, 0.23, 18], [0.78, 0.19, 150], [0.82, 0.14, 195]].freeze
    GOLD = [0.78, 0.11, 80].freeze

    # header / footer / top bar: which colour each one takes
    #   page    same as the page          brand   the deep brand colour
    #   accent  the accent colour         soft    a light tint of the accent
    #   band    the page's ink (dark band on a light page)
    # heading: plain | bar (uppercase, accent bar under it) | caps (small, spaced capitals)
    STYLES = {
      'bold' => {
        fonts: %w[archivo_archivo anton_worksans bebas_inter oswald_inter barlow_barlow unbounded_manrope],
        shape: 'sharp', density: 'regular', tone: 'light', ratio: '1/1', frame: 'plain',
        header: 'brand', footer: 'accent', top: 'page', heading: 'bar',
        layouts: [
          [%w[hero boxed], %w[story intro], %w[categories mosaic], %w[banner promo], %w[products square], %w[promises strip], %w[faq list]],
          [%w[hero boxed], %w[categories mosaic], %w[products square], %w[banner promo], %w[story intro], %w[faq list]]
        ]
      },
      'market' => {
        fonts: %w[rubik_rubik poppins_poppins outfit_inter montserrat_inter jakarta_jakarta inter_roboto],
        shape: 'soft', density: 'compact', tone: 'light', ratio: '1/1', frame: 'plain',
        header: 'accent', footer: 'brand', top: 'brand', heading: 'plain',
        layouts: [
          [%w[hero split], %w[promises strip], %w[categories strip], %w[products compact], %w[banner centered], %w[collection compact], %w[faq list]],
          [%w[hero full_bleed], %w[categories strip], %w[products compact], %w[promises icons], %w[collection compact], %w[faq list]]
        ]
      },
      'luxury' => {
        fonts: %w[cormorant_nunito marcellus_jost playfair_dmsans bodoni_jost instrument_inter],
        shape: 'sharp', density: 'airy', tone: 'dark', ratio: '3/4', frame: 'plain',
        header: 'page', footer: 'page', top: 'page', heading: 'caps',
        layouts: [
          [%w[hero full_bleed], %w[story overlay], %w[products tall], %w[banner centered], %w[categories tiles], %w[faq list]],
          [%w[hero full_bleed], %w[products tall], %w[story side], %w[categories tiles], %w[banner centered]]
        ]
      },
      'playful' => {
        fonts: %w[fredoka_nunito baloo_nunito poppins_dmsans bricolage_inter],
        shape: 'pill', density: 'regular', tone: 'light', ratio: '1/1', frame: 'plain',
        header: 'soft', footer: 'accent', top: 'accent', heading: 'plain',
        layouts: [
          [%w[hero split], %w[promises icons], %w[categories strip], %w[products square], %w[steps cards], %w[banner split], %w[faq list]],
          [%w[hero split], %w[categories strip], %w[products square], %w[story side], %w[steps cards], %w[faq list]]
        ]
      }
    }.freeze

    module_function

    def known?(name)
      NAMES.include?(name.to_s)
    end

    # count different personalities, in random order (editorial included only by chance)
    def pick(rng, count = 4)
      NAMES.shuffle(random: rng).first(count.clamp(1, NAMES.size))
    end

    # Changes the composed tokens and sections to the personality. Editorial keeps the
    # recipe's own choices and only gets the header / footer / heading settings.
    def apply!(tokens, sections, name, rng:, recipe:, owner_accent: nil, owner_background: nil)
      name = known?(name) ? name.to_s : 'editorial'
      tokens['personality'] = name
      style = STYLES[name]
      unless style
        tokens.merge!('header' => 'page', 'footer' => 'band', 'top' => 'band', 'heading' => 'plain')
        tokens['palette'] = with_brand(tokens['palette'])
        return sections
      end

      hue = Palette.to_oklch(tokens['palette']['accent'])[2]
      accent = owner_accent || accent_for(name, hue, rng)
      background = owner_background || background_for(name, hue)
      palette = Palette.build(accent: accent, background: background, tone: style[:tone])
      tokens['palette'] = with_brand(palette, hue: hue, deep: name == 'luxury' ? nil : 0.25)
      tokens['fonts'] = style[:fonts][rng.rand(style[:fonts].size)]
      tokens.merge!('shape' => style[:shape], 'density' => style[:density], 'photo_ratio' => style[:ratio],
                    'photo_frame' => style[:frame], 'header' => style[:header], 'footer' => style[:footer],
                    'top' => style[:top], 'heading' => style[:heading])

      layout = style[:layouts][rng.rand(style[:layouts].size)]
      layout.map do |type, variant|
        entry = { 'type' => type, 'variant' => variant }
        # full rows: 5 small cards a row (compact), else 4
        entry['count'] = variant == 'compact' ? 10 : 8 if %w[products collection].include?(type)
        entry['count'] = 6 if type == 'categories'
        entry
      end
    end

    def accent_for(name, hue, rng)
      case name
      when 'bold'
        # a vivid colour far from the brand's own hue, so the two stand apart
        far = VIVID.select { |_, _, h| angle(h, hue) >= 70 }
        l, c, h = (far.empty? ? VIVID : far)[rng.rand(far.empty? ? VIVID.size : far.size)]
        Palette.from_oklch(l, c, h)
      when 'luxury'
        Palette.from_oklch(GOLD[0] + rng.rand(-0.03..0.03), GOLD[1], GOLD[2] + rng.rand(-10.0..10.0))
      when 'market'
        Palette.from_oklch(0.56, 0.19, hue)
      when 'playful'
        Palette.from_oklch(0.7, 0.18, (hue + rng.rand(-20.0..20.0)) % 360)
      end
    end

    def background_for(name, hue)
      case name
      when 'bold', 'market' then '#ffffff'
      when 'playful' then Palette.from_oklch(0.975, 0.025, hue)
      when 'luxury' then Palette.from_oklch(0.16, 0.008, hue)
      end
    end

    # Adds the deep brand colour (header / footer / promo band) and the text on it
    def with_brand(palette, hue: nil, deep: 0.25)
      palette = palette.dup
      hue ||= Palette.to_oklch(palette['accent'])[2]
      brand = deep ? Palette.from_oklch(deep, 0.06, hue) : palette['background']
      palette['brand'] = brand
      palette['on_brand'] = Palette.best_text_on(brand)
      palette
    end

    def angle(a, b)
      d = (a - b).abs % 360
      d > 180 ? 360 - d : d
    end
  end
end
