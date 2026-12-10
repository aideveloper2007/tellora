# frozen_string_literal: true

require 'yaml'

module DesignEngine
  # Design recipes per universal product category (config/design_engine/recipes.yml),
  # plus the fixed building blocks every recipe chooses from.
  #
  #   DesignEngine::Recipes.find('coffee')              # recipe hash (general when unknown)
  #   DesignEngine::Recipes.match('Organic coffee from Kerala, beans and filter coffee')  # 'coffee'
  #   DesignEngine::Recipes::VARIANTS['hero']           # %w[split full_bleed ...]
  module Recipes
    # Section variants that exist (app/views/design_engine/sections/<type>/_<variant>.html.erb)
    # 'pro': the hand-made themes' look of a section (config/design_engine/themes.yml)
    VARIANTS = {
      'hero' => %w[split full_bleed boxed pro],
      'promises' => %w[icons strip pro],
      'products' => %w[tall square compact pro],
      'collection' => %w[tall square compact pro],
      'categories' => %w[tiles strip mosaic pro],
      'story' => %w[side overlay intro],
      'steps' => %w[numbered cards pro],
      'banner' => %w[split centered promo pro],
      'faq' => %w[list],
      'text' => %w[plain],
      'reviews' => %w[cards]
    }.freeze

    # Corner radius of cards/photos, and of buttons
    SHAPES = {
      'sharp' => { 'radius' => '0px', 'button_radius' => '0px' },
      'soft' => { 'radius' => '10px', 'button_radius' => '8px' },
      'rounded' => { 'radius' => '18px', 'button_radius' => '999px' },
      'pill' => { 'radius' => '24px', 'button_radius' => '999px' }
    }.freeze

    # Space between and inside sections
    DENSITIES = {
      'compact' => { 'space' => '0.8' },
      'regular' => { 'space' => '1' },
      'airy' => { 'space' => '1.25' }
    }.freeze

    FRAMES = %w[plain arch].freeze
    RATIOS = %w[1/1 4/5 3/4].freeze
    DEFAULT = 'general'
    PATH = 'config/design_engine/recipes.yml'

    module_function

    def all
      @all ||= load_recipes
    end

    def reload!
      @all = nil
      all
    end

    def find(key)
      all[key.to_s] || all.fetch(DEFAULT)
    end

    def known?(key)
      all.key?(key.to_s)
    end

    def categories
      all.keys
    end

    # Best category for a description, from the recipes' keywords (any language).
    # Used when the AI brief is not available.
    def match(text)
      words = " #{text.to_s.downcase.gsub(/[^\p{L}\p{N}\-]+/, ' ')} "
      best = all.map do |key, recipe|
        score = recipe['keywords'].sum { |word| words.include?(" #{word.downcase} ") ? (word.include?(' ') ? 3 : 2) : 0 }
        [key, score]
      end.max_by { |_, score| score }
      best && best[1].positive? ? best[0] : DEFAULT
    end

    # ---- loading and checks ------------------------------------------------------

    def load_recipes
      root = defined?(Rails) ? Rails.root.join(PATH).to_s : File.expand_path("../../../#{PATH}", __dir__)
      raw = YAML.safe_load(File.read(root, encoding: 'UTF-8'))
      raw.each_with_object({}) { |(key, recipe), out| out[key.to_s] = check(key.to_s, recipe) }.freeze
    end

    # Drops anything a recipe names that does not exist, so a typo never breaks a store
    def check(key, recipe)
      r = recipe.to_h
      fonts = Array(r['fonts']).map(&:to_s).select { |f| Typography.known?(f) }
      variants = (r['variants'] || {}).to_h.each_with_object({}) do |(type, list), out|
        valid = Array(list).map(&:to_s) & VARIANTS.fetch(type.to_s, [])
        out[type.to_s] = valid if valid.any?
      end
      layouts = Array(r['layouts']).map { |layout| Array(layout).map(&:to_s) & VARIANTS.keys }.reject(&:empty?)
      photos = (r['photos'] || {}).to_h
      {
        'key' => key,
        'name' => r['name'].to_s,
        'keywords' => Array(r['keywords']).map(&:to_s),
        'tones' => (Array(r['tones']).map(&:to_s) & %w[light dark]).then { |t| t.empty? ? ['light'] : t },
        'accents' => Array(r['accents']).map(&:to_s).select { |c| Palette.hex?(c) }.then { |a| a.empty? ? ['#2f6bff'] : a },
        'fonts' => fonts.empty? ? [Typography::DEFAULT] : fonts,
        'shapes' => (Array(r['shapes']).map(&:to_s) & SHAPES.keys).then { |s| s.empty? ? ['soft'] : s },
        'densities' => (Array(r['densities']).map(&:to_s) & DENSITIES.keys).then { |d| d.empty? ? ['regular'] : d },
        'ratios' => (Array(photos['ratios']).map(&:to_s) & RATIOS).then { |x| x.empty? ? ['1/1'] : x },
        'frames' => (Array(photos['frames']).map(&:to_s) & FRAMES).then { |x| x.empty? ? ['plain'] : x },
        'layouts' => layouts.empty? ? [%w[hero promises products story banner]] : layouts,
        'variants' => variants,
        'products' => r['products'].to_i.clamp(4, 24).then { |n| n.zero? ? 8 : n },
        'photo_words' => Array(r['photo_words']).map(&:to_s)
      }
    end
  end
end