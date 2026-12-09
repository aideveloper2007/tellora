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

    # Colour pairs known to look good together: [deep brand colour, accent]. Calculated pairs
    # can land on muddy browns next to hot pinks; these never do.
    BOLD_PAIRS = [
      %w[#0e1f3d #e6f21a],  # navy + neon yellow
      %w[#111111 #ff6a13],  # black + orange
      %w[#10362a #b8f02a],  # forest + lime
      %w[#1d2127 #e8322b],  # charcoal + red
      %w[#1336c9 #ffd400],  # royal blue + yellow
      %w[#4a0f1e #e3b04b],  # burgundy + gold
      %w[#0b3b3f #ff7a59],  # deep teal + coral
      %w[#1e1240 #33e1c4],  # midnight purple + aqua
      %w[#23262b #19c3ff],  # graphite + cyan
      %w[#0e2240 #e63946],  # navy + red
      %w[#0d0d0d #e6f21a],  # black + neon yellow
      %w[#14213d #fca311]   # navy + amber
    ].freeze
    # [deep colour (footer, top bar), header / button colour]
    MARKET_PAIRS = [
      %w[#1b1b1b #d62828], %w[#0f2a1d #1f9d55], %w[#14213d #f77f00],
      %w[#10203a #1463ff], %w[#2d0b3a #c2185b], %w[#1c1c1c #0a8f7f]
    ].freeze
    PLAYFUL_ACCENTS = %w[#ff6b6b #4d96ff #ffb703 #2ec4b6 #9b5de5 #f15bb5 #06d6a0].freeze
    GOLD = [0.78, 0.11, 80].freeze
    # Hues (OKLCH) that turn brown when made deep and dark; deep colours avoid them
    MUDDY = (35..115).freeze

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
          [%w[slider full], %w[story intro], %w[categories mosaic], %w[products square], %w[banner promo], %w[faq list]]
        ]
      },
      'market' => {
        fonts: %w[rubik_rubik poppins_poppins outfit_inter montserrat_inter jakarta_jakarta inter_roboto],
        shape: 'soft', density: 'compact', tone: 'light', ratio: '1/1', frame: 'plain',
        header: 'accent', footer: 'brand', top: 'brand', heading: 'plain',
        layouts: [
          [%w[hero split], %w[promises strip], %w[categories strip], %w[products compact], %w[banner centered], %w[look full], %w[faq list]],
          [%w[slider full], %w[promises strip], %w[categories strip], %w[products compact], %w[look full], %w[faq list]]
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
      pair = pair_for(name, rng)
      accent = owner_accent || (pair ? pair[1] : accent_for(name, hue, rng))
      background = owner_background || background_for(name, hue)
      palette = Palette.build(accent: accent, background: background, tone: style[:tone])
      tokens['palette'] =
        if name == 'luxury' then with_brand(palette, deep: nil)
        elsif pair then with_brand(palette, brand: pair[0])
        else with_brand(palette, hue: Palette.to_oklch(accent)[2])
        end
      tokens['fonts'] = style[:fonts][rng.rand(style[:fonts].size)]
      tokens.merge!('shape' => style[:shape], 'density' => style[:density], 'photo_ratio' => style[:ratio],
                    'photo_frame' => style[:frame], 'header' => style[:header], 'footer' => style[:footer],
                    'top' => style[:top], 'heading' => style[:heading])
      # A footer in the accent colour only when the accent is light (neon yellow, lime, aqua):
      # a big block of a strong dark accent (hot red, royal blue) looks cheap
      if tokens['footer'] == 'accent' && Palette.luminance(tokens['palette']['accent']) < 0.45
        tokens['footer'] = 'brand'
      end

      layout = style[:layouts][rng.rand(style[:layouts].size)]
      layout.map do |type, variant|
        entry = { 'type' => type, 'variant' => variant }
        # full rows: 5 small cards a row (compact), else 4
        entry['count'] = variant == 'compact' ? 10 : 8 if %w[products collection].include?(type)
        entry['count'] = 6 if type == 'categories'
        entry
      end
    end

    def pair_for(name, rng)
      list = { 'bold' => BOLD_PAIRS, 'market' => MARKET_PAIRS }[name]
      list && list[rng.rand(list.size)]
    end

    def accent_for(name, hue, rng)
      case name
      when 'playful'
        PLAYFUL_ACCENTS[rng.rand(PLAYFUL_ACCENTS.size)]
      when 'luxury'
        Palette.from_oklch(GOLD[0] + rng.rand(-0.03..0.03), GOLD[1], GOLD[2] + rng.rand(-10.0..10.0))
      when 'market'
        Palette.from_oklch(0.56, 0.19, hue)
      end
    end

    def background_for(name, hue)
      case name
      when 'bold', 'market' then '#ffffff'
      when 'playful' then Palette.from_oklch(0.975, 0.025, hue)
      when 'luxury' then Palette.from_oklch(0.16, 0.008, hue)
      end
    end

    # Adds the deep brand colour (header / footer / promo band) and the text on it: the
    # pair's own, or a deep shade of the hue (never a muddy brown: those hues get navy)
    def with_brand(palette, hue: nil, deep: 0.25, brand: nil)
      palette = palette.dup
      hue ||= Palette.to_oklch(palette['accent'])[2]
      hue = 255 if MUDDY.cover?(hue.round)
      brand ||= deep ? Palette.from_oklch(deep, 0.06, hue) : palette['background']
      palette['brand'] = brand
      palette['on_brand'] = Palette.best_text_on(brand)
      # A light accent (neon yellow, lime) darkened enough to read as link text turns olive:
      # links and prices use the deep brand colour instead
      if Palette.luminance(palette['accent']) > 0.45 && Palette.contrast(brand, palette['background']) >= 4.5
        palette['link'] = brand
      end
      palette
    end

    def angle(a, b)
      d = (a - b).abs % 360
      d > 180 ? 360 - d : d
    end
  end
end