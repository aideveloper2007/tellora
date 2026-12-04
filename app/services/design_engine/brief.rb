# frozen_string_literal: true

module DesignEngine
  # What the owner's own words say about the design, read without AI:
  #
  #   DesignEngine::Brief.from_text('Organic coffee from Manali, snow white with pine green')
  #   # => { 'category' => 'coffee', 'colors' => { 'accent' => '#2f5d46', 'background' => '#fbfbfd' },
  #   #      'tone' => 'light', 'styles' => [] }
  #
  # category  the recipe that fits the business (DesignEngine::Recipes.match)
  # colors    only colours the owner named ("blue", "pine green", "#2563eb"); when none are
  #           named the recipe chooses sensible colours for the products
  # tone      'dark' only when the owner asks for a dark or black store
  # styles    style words ("luxury", "minimal", "playful", ...) used to choose the fonts
  module Brief
    # Colour words owners use, as accent colours that work on buttons
    ACCENTS = {
      'pine green' => '#2f5d46', 'forest green' => '#2e5e3a', 'dark green' => '#1f4d3a', 'olive green' => '#5f6f2e',
      'sky blue' => '#0284c7', 'navy blue' => '#1e3a8a', 'royal blue' => '#2847c9', 'dark blue' => '#1e3a8a',
      'light blue' => '#2b8ad6', 'baby pink' => '#d46a8c', 'hot pink' => '#d1347a', 'wine red' => '#7b1e2b',
      'blood red' => '#a11d1d', 'burnt orange' => '#c2561a', 'mustard yellow' => '#c79a18', 'sea green' => '#13855e',
      'navy' => '#1e3a8a', 'blue' => '#2563eb', 'teal' => '#0f766e', 'turquoise' => '#0e8f9a', 'cyan' => '#0891b2',
      'green' => '#2e7d32', 'olive' => '#6b7a2e', 'mint' => '#2f9d78', 'emerald' => '#047857', 'sage' => '#5e7a63',
      'red' => '#c0392b', 'maroon' => '#7b1e2b', 'burgundy' => '#7a1f3d', 'crimson' => '#b0153a',
      'pink' => '#d14d72', 'rose' => '#c2185b', 'magenta' => '#b3147a', 'purple' => '#7c3aed',
      'violet' => '#6d28d9', 'lavender' => '#7d62c9', 'orange' => '#e0661a', 'peach' => '#d9773e',
      'coral' => '#e0573f', 'yellow' => '#d4a106', 'mustard' => '#c79a18', 'gold' => '#b8892e', 'golden' => '#b8892e',
      'brown' => '#7a4a2a', 'chocolate' => '#5d3a22', 'coffee' => nil, 'beige' => '#a47e5a', 'tan' => '#a06b3c',
      'black' => '#141414', 'charcoal' => '#2f3135', 'grey' => '#4b5563', 'gray' => '#4b5563', 'silver' => '#6b7280'
    }.freeze

    # Page colours ("snow white", "cream") and dark pages
    BACKGROUNDS = {
      'snow white' => '#fbfbfd', 'pure white' => '#ffffff', 'off white' => '#faf8f4', 'off-white' => '#faf8f4',
      'ivory' => '#fbf8f0', 'cream' => '#faf5ec', 'pastel' => '#fbf6f8'
    }.freeze
    DARK_WORDS = ['dark theme', 'dark mode', 'dark store', 'black background', 'dark background', 'all black'].freeze

    # Words for COLOURS that are only colours when the owner talks about the design
    DESIGN_WORDS = /\b(colou?rs?|theme|look|style|design|background|brand)\b/

    STYLE_WORDS = {
      'luxury' => %w[luxury luxurious premium elegant exclusive high-end], 'minimal' => %w[minimal minimalist clean simple],
      'playful' => %w[playful fun colourful colorful cheerful kids], 'bold' => %w[bold loud strong street],
      'modern' => %w[modern contemporary sleek], 'classic' => %w[classic traditional heritage vintage timeless],
      'calm' => %w[calm soft gentle peaceful], 'handmade' => %w[handmade handcrafted artisan crafted],
      'tech' => %w[tech gadget gadgets digital smart]
    }.freeze

    HEX_IN_TEXT = /#\h{6}\b/

    module_function

    def from_text(text)
      words = " #{text.to_s.downcase.gsub(/[^\p{L}\p{N}#\-]+/, ' ')} "
      {
        'category' => Recipes.match(text),
        'colors' => colors(text.to_s.downcase, words),
        'tone' => DARK_WORDS.any? { |w| words.include?(" #{w} ") } ? 'dark' : 'light',
        'styles' => STYLE_WORDS.select { |_, list| list.any? { |w| words.include?(" #{w} ") } }.keys
      }
    end

    # The owner's colours: a hex code, or colour words when they speak about the design
    # ("blue theme", "colours: pine green and snow white"). A colour word on its own is
    # often the product ("green tea", "black pepper"), so it is not taken as a wish.
    def colors(text, words)
      out = {}
      background = BACKGROUNDS.find { |phrase, _| words.include?(" #{phrase} ") }&.last
      out['background'] = background if background

      hex = text.scan(HEX_IN_TEXT).first
      if hex
        out['accent'] = hex
      elsif text.match?(DESIGN_WORDS) || background
        accent = ACCENTS.sort_by { |phrase, _| -phrase.length }
                        .find { |phrase, value| value && words.include?(" #{phrase} ") }&.last
        out['accent'] = accent if accent
      end
      out
    end
  end
end
