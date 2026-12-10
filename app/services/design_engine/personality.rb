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
  # and the hand-made themes (DesignEngine::Themes, config/design_engine/themes.yml), which
  # are fixed designs offered first to the kinds of store they fit, never a random pick.
  #
  #   DesignEngine::Personality.apply!(tokens, sections, name, rng:, recipe:, owner_accent:)
  #   DesignEngine::Personality.pick(rng, count)   different personalities for previews
  module Personality
    NAMES = %w[bold editorial market luxury playful].freeze
    # Hand-made templates, by the kind of store they are made for (recipe key)
    LABELS = {
      'bold' => 'Bold retail', 'editorial' => 'Editorial', 'market' => 'Market',
      'luxury' => 'Luxury', 'playful' => 'Playful'
    }.freeze

    # Colours that suit each kind of store: [deep colour (header, footer, bands), accent
    # (buttons, links, highlights), page colour]. Every personality picks from its store's
    # own sets, so a bakery always gets bakery colours (cocoa, caramel, cream, raspberry)
    # and never a sports shop's (royal blue + yellow). The owner's own colours always win.
    COLOUR_SETS = {
      'coffee' => [%w[#2b1b14 #c8873a #faf6f0], %w[#1f3a2e #c69c6d #f7f4ee], %w[#3b2418 #b5522b #fbf5ec], %w[#241c17 #d9a441 #f6f1ea]],
      'bakery' => [%w[#3b2418 #c98a3c #fbf5ec], %w[#4a2a1c #b23a48 #fffaf3], %w[#3b2418 #e2607a #fdf1ee], %w[#5a3e2b #6f8f6a #faf7f2]],
      'food' => [%w[#1f3d2b #e07a2e #fbfaf5], %w[#2b2b2b #c0392b #fffaf5], %w[#2f4a1f #d9a441 #f8f6ee], %w[#3b2a20 #6d8b3a #faf8f2]],
      'drinks' => [%w[#14213d #ff4f5a #ffffff], %w[#1b1b1b #ffb000 #fffdf7], %w[#102a2a #00a6a6 #f5fbfb], %w[#24123d #ff7a00 #fbf8ff]],
      'fashion' => [%w[#111111 #b23a48 #ffffff], %w[#1c1c1c #c8553d #f7f3ee], %w[#1b2a41 #8a6d3b #f6f4f0], %w[#22301f #6b7f4e #f5f3ee]],
      'shoes' => [%w[#111111 #ff5a1f #ffffff], %w[#0e1f3d #ffd400 #ffffff], %w[#1d2127 #c1121f #f7f7f7], %w[#10362a #b8f02a #ffffff]],
      'bags' => [%w[#2b1d14 #a67c52 #f8f4ef], %w[#111111 #8a2c2c #f7f5f2], %w[#1f2f2f #b07d62 #f5f2ed], %w[#3a2a1e #c8a46b #fbf8f3]],
      'jewellery' => [%w[#111111 #b08d57 #faf8f4], %w[#3b0d1f #c9a25a #fbf7f4], %w[#0f1f33 #b08d57 #f7f6f2], %w[#1f1f1f #9a7b4f #f4efe8]],
      'beauty' => [%w[#3d2b30 #c06c84 #fdf6f5], %w[#2f2a3a #b5838d #faf6f7], %w[#2e3b33 #5f7f6d #f6f7f3], %w[#3a2622 #e07a5f #fdf5f0]],
      'health' => [%w[#14342f #2a9d8f #f5faf8], %w[#1d3b24 #6a994e #f7faf4], %w[#1b2d3a #457b9d #f5f8fa], %w[#22313a #e9a23b #fbfaf6]],
      'electronics' => [%w[#0b1220 #2f6bff #ffffff], %w[#111827 #00b894 #f7f9fb], %w[#160f2e #6c5ce7 #f8f7fd], %w[#111111 #ff6b00 #fafafa]],
      'home' => [%w[#2e2a24 #8a6d3b #f7f4ef], %w[#22301f #6b8f71 #f4f3ee], %w[#3a2a20 #b07d62 #faf6f1], %w[#263238 #c08552 #f5f5f2]],
      'toys' => [%w[#1f2a6b #ffb703 #fffbf2], %w[#2b1d52 #ff6b6b #fff7f5], %w[#0f3d3a #ff9f1c #f3fbfa], %w[#1d2b53 #4d96ff #f5f8ff]],
      'pets' => [%w[#1f3b3a #e76f51 #fbf7f2], %w[#263c5a #f4a261 #f8f9fb], %w[#2d2a4a #2a9d8f #f7f8f6], %w[#33261d #6a994e #faf7f0]],
      'sports' => [%w[#0e1f3d #e63946 #ffffff], %w[#111111 #ff5400 #f7f7f7], %w[#10362a #b8f02a #ffffff], %w[#1d2127 #00b4d8 #f6f8fa]],
      'books' => [%w[#2a1a14 #7f1d1d #faf7f0], %w[#13233a #b08d57 #f7f5ef], %w[#1f2a1a #9a3412 #f8f6f0], %w[#2b1630 #c2853d #faf7f2]],
      'handmade' => [%w[#2f2a1f #bc6c25 #faf6ee], %w[#283618 #dda15e #fefae0], %w[#3a2433 #c44536 #fbf6f3], %w[#1f3340 #e9c46a #f7f5ef]],
      'flowers' => [%w[#2d3a2e #c9184a #fdf7f6], %w[#3a2a3f #e07a5f #fbf6f7], %w[#1f3a2d #b5838d #f8f6f2], %w[#2b2233 #e6a5b8 #fdf8f9]],
      'tools' => [%w[#15171a #ffc414 #f4f4f2], %w[#1c1f24 #f26b1d #f4f4f2], %w[#22262b #d92d20 #f5f5f4], %w[#0f2a44 #ffb400 #f3f5f7]],
      'general' => [%w[#0e1f3d #2f6bff #ffffff], %w[#111827 #0f766e #f8fafa], %w[#1d2127 #e8322b #ffffff], %w[#23262b #c2410c #faf9f7]]
    }.freeze
    # Which set each personality starts from (index into the store's sets), so the four
    # designs on offer show different colours of the same family
    SET_FOR = { 'bold' => 0, 'market' => 1, 'playful' => 2, 'editorial' => 3, 'luxury' => 0 }.freeze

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
      NAMES.include?(name.to_s) || Themes.known?(name)
    end

    # A hand-made theme rather than a personality
    def preset?(name)
      Themes.known?(name)
    end

    # The hand-made theme for a kind of store (recipe key), or nil
    def preset_for(category)
      Themes.for_category(category)
    end

    # Every design style: the personalities and the themes
    def all
      NAMES + Themes.names
    end

    def label(name)
      Themes.find(name)&.fetch('name') || LABELS[name.to_s] || 'Editorial'
    end

    # count different personalities, in random order (editorial included only by chance).
    # A store kind with a hand-made theme gets it first.
    def pick(rng, count = 4, category: nil)
      preset = preset_for(category)
      names = NAMES.shuffle(random: rng)
      names = [preset] + names if preset
      names.first(count.clamp(1, names.size))
    end

    # Changes the composed tokens and sections to the personality. Editorial keeps the
    # recipe's own choices and only gets the header / footer / heading settings.
    def apply!(tokens, sections, name, rng:, recipe:, owner_accent: nil, owner_background: nil)
      name = known?(name) ? name.to_s : 'editorial'
      tokens['personality'] = name
      style = STYLES[name] || Themes.style(name)
      category = recipe.is_a?(Hash) ? recipe['key'].to_s : 'general'
      set = colour_set(category, name, rng)
      unless style
        # Editorial: the recipe's fonts, shapes and sections, in the store's own colours
        tokens['palette'] = palette_for(set, name, owner_accent: owner_accent, owner_background: owner_background,
                                             tone: tokens.dig('palette', 'tone') == 'dark' ? 'dark' : 'light')
        # footer and top bar in the set's deep colour (walnut, navy...), not the text colour
        tokens.merge!('header' => 'page', 'footer' => 'brand', 'top' => 'brand', 'heading' => 'plain')
        return sections
      end

      tokens['palette'] = palette_for(set, name, owner_accent: owner_accent, owner_background: owner_background,
                                           tone: style[:tone], rng: rng)
      # The personality's fonts that also suit the store's kind (a bakery's Fredoka, not
      # a sports shop's Anton), else the personality's own
      fonts = style[:fonts] & Array(recipe.is_a?(Hash) ? recipe['fonts'] : nil)
      fonts = style[:fonts] if fonts.empty?
      tokens['fonts'] = fonts[rng.rand(fonts.size)]
      tokens.merge!('shape' => style[:shape], 'density' => style[:density], 'photo_ratio' => style[:ratio],
                    'photo_frame' => style[:frame], 'header' => style[:header], 'footer' => style[:footer],
                    'top' => style[:top], 'heading' => style[:heading])
      # Never a footer in the accent colour: a big block of it (cyan, hot red, lime) looks
      # cheap. The footer takes the deep brand colour and the accent only marks it.
      tokens['footer'] = 'brand' if tokens['footer'] == 'accent'

      layout = style[:layouts][rng.rand(style[:layouts].size)]
      layout.map do |type, variant|
        entry = { 'type' => type, 'variant' => variant }
        # full rows: 5 small cards a row (compact), else 4
        entry['count'] = style[:products] || (variant == 'compact' ? 10 : 8) if %w[products collection].include?(type)
        entry['count'] = 6 if type == 'categories'
        entry
      end
    end

    # The store kind's colour sets ([deep, accent, page] each)
    def colour_sets(category)
      COLOUR_SETS[category.to_s] || COLOUR_SETS['general']
    end

    # The personality's own set of the store's kind (so the four designs on offer never
    # share colours), its accent turned a touch (hue and lightness) so two stores of the
    # same kind and personality are not exactly the same colour
    def colour_set(category, name, rng)
      sets = colour_sets(category)
      # a hand-made theme keeps its own exact colours (safety yellow stays safety yellow)
      return Themes.find(name)['colours'].first.dup if preset?(name)

      deep, accent, page = sets[SET_FOR.fetch(name, 0) % sets.size]
      l, c, h = Palette.to_oklch(accent)
      [deep, Palette.from_oklch((l + rng.rand(-0.025..0.025)).clamp(0.3, 0.9), c, (h + rng.rand(-6.0..6.0)) % 360), page]
    end

    # The full palette from a colour set. The owner's own colours win: their accent with a
    # deep shade of it, their page colour. Luxury: a near-black page in the set's deep hue
    # with a gold accent.
    def palette_for(set, name, owner_accent: nil, owner_background: nil, tone: 'light', rng: nil)
      deep, accent, page = set
      if name == 'luxury'
        accent = owner_accent || Palette.from_oklch(GOLD[0] + (rng ? rng.rand(-0.03..0.03) : 0), GOLD[1],
                                                    GOLD[2] + (rng ? rng.rand(-10.0..10.0) : 0))
        background = owner_background || Palette.from_oklch(0.16, 0.012, Palette.to_oklch(deep)[2])
        return with_brand(Palette.build(accent: accent, background: background, tone: 'dark'), deep: nil)
      end

      background = owner_background || (tone == 'dark' ? nil : page)
      palette = Palette.build(accent: owner_accent || accent, background: background, tone: tone)
      owner_accent ? with_brand(palette, hue: Palette.to_oklch(owner_accent)[2]) : with_brand(palette, brand: deep)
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