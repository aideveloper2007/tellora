# frozen_string_literal: true

require 'digest'

module DesignEngine
  # Puts together a store's design from its category recipe, with no AI:
  # palette, fonts, shapes, spacing, photo style and the home page sections.
  #
  #   spec = DesignEngine::Composer.new(brief, seed: 'a1b2c3d4').compose { |fingerprint| taken?(fingerprint) }
  #
  # brief (from DesignEngine::Brief, or written by hand):
  #   'category' => 'coffee'                         a recipe key (general when unknown)
  #   'colors'   => { 'accent' => '#2f5d46', 'background' => '#f8fafb' }   the owner's wishes, optional
  #   'tone'     => 'light' | 'dark'                 optional
  #   'styles'   => %w[luxury calm]                  optional style words (see Typography tags)
  #
  # personality: bold | editorial | market | luxury | playful (DesignEngine::Personality),
  # the store's overall character. nil keeps the recipe's own (editorial) design.
  #
  # The seed is a random code given to each store once. The same brief and seed always give
  # the same design; another seed gives another design. When the block says a design's
  # fingerprint is already used by another live store, the composer tries again with the
  # next variation (up to ATTEMPTS times), so stores do not look alike.
  class Composer
    ATTEMPTS = 12
    ENGINE_VERSION = 2

    def initialize(brief, seed:, personality: nil)
      @brief = (brief || {}).to_h.transform_keys(&:to_s)
      @seed = seed.to_s
      @recipe = Recipes.find(@brief['category'])
      @personality = Personality.known?(personality) ? personality.to_s : 'editorial'
    end

    def compose(&taken)
      spec = nil
      ATTEMPTS.times do |attempt|
        spec = build(Random.new(Digest::SHA256.hexdigest("#{@seed}:#{attempt}").to_i(16) % (2**64)))
        return spec unless taken&.call(spec['fingerprint'])
      end
      spec
    end

    private

    def build(rng)
      colors = (@brief['colors'] || {}).to_h.transform_keys(&:to_s)
      owner_accent = Palette.hex?(colors['accent']) ? colors['accent'] : nil
      owner_background = Palette.hex?(colors['background']) ? colors['background'] : nil

      tone = %w[light dark].include?(@brief['tone'].to_s) ? @brief['tone'].to_s : pick(rng, @recipe['tones'])
      accent = owner_accent || vary(pick(rng, @recipe['accents']), rng)
      palette = Palette.build(accent: accent, background: owner_background, tone: tone)

      font = pick(rng, preferred_fonts)
      shape = pick(rng, @recipe['shapes'])
      density = pick(rng, @recipe['densities'])
      ratio = pick(rng, @recipe['ratios'])
      frame = pick(rng, @recipe['frames'])
      sections = pick(rng, @recipe['layouts']).map { |type| section(type, rng) }

      tokens = {
        'palette' => palette,
        'fonts' => font,
        'shape' => shape,
        'density' => density,
        'photo_ratio' => ratio,
        'photo_frame' => frame
      }
      sections = Personality.apply!(tokens, sections, @personality, rng: rng, recipe: @recipe,
                                    owner_accent: owner_accent, owner_background: owner_background)
      {
        'engine' => ENGINE_VERSION,
        'seed' => @seed,
        'personality' => @personality,
        'category' => @recipe['key'],
        'tokens' => tokens,
        'sections' => sections,
        'photo_words' => @recipe['photo_words'],
        'fingerprint' => fingerprint(tokens, sections)
      }
    end

    def section(type, rng)
      options = @recipe['variants'][type] || Recipes::VARIANTS.fetch(type)
      # The recipe's first variant is its most typical one: picked twice as often
      variant = pick(rng, [options.first] + options)
      entry = { 'type' => type, 'variant' => variant }
      entry['count'] = @recipe['products'] if %w[products collection].include?(type)
      entry['count'] = 6 if type == 'categories'
      entry
    end

    # Font pairings of the recipe that match the owner's style words, else all of them
    def preferred_fonts
      styles = Array(@brief['styles']).map(&:to_s)
      return @recipe['fonts'] if styles.empty?

      matching = @recipe['fonts'].select { |key| (Typography.find(key)[:tags] & styles).any? }
      matching.empty? ? @recipe['fonts'] : matching
    end

    # A recipe colour, turned a little (hue and lightness) so stores of the same
    # category do not share exactly the same colour
    def vary(hex, rng)
      l, c, h = Palette.to_oklch(hex)
      Palette.from_oklch((l + rng.rand(-0.04..0.04)).clamp(0.2, 0.85), c * rng.rand(0.9..1.1), (h + rng.rand(-12.0..12.0)) % 360)
    end

    def pick(rng, list)
      list[rng.rand(list.size)]
    end

    # What makes two designs look alike: category, fonts, shapes, colour family,
    # tone and the section layout
    def fingerprint(tokens, sections)
      _, _, hue = Palette.to_oklch(tokens['palette']['accent'])
      hue_family = (hue / 20).floor
      layout = sections.map { |s| "#{s['type']}:#{s['variant']}" }.join(',')
      Digest::SHA256.hexdigest([@recipe['key'], tokens['personality'], tokens['fonts'], tokens['shape'], tokens['palette']['tone'], hue_family, layout].join('|'))[0, 32]
    end
  end
end