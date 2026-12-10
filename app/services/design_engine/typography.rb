# frozen_string_literal: true

module DesignEngine
  # Tested font pairings (Google Fonts). Recipes choose pairings by their style tags.
  #
  #   DesignEngine::Typography.find('fraunces_karla')
  #   DesignEngine::Typography.with_tags(%w[warm editorial])
  #   DesignEngine::Typography.fonts_url(pairing)   # Google Fonts stylesheet URL
  #
  # Each pairing:
  #   display / body   font families (headings / text)
  #   display_weight   weight used for headings
  #   display_case     'none' or 'uppercase' (condensed display faces)
  #   tracking         heading letter-spacing in em
  #   scale            heading size multiplier (big, loud faces < 1, quiet faces > 1)
  #   tags             style words recipes ask for
  module Typography
    PAIRINGS = {
      'fraunces_karla' => { display: 'Fraunces', body: 'Karla', display_weight: 600, display_case: 'none', tracking: -0.015, scale: 1.0,
                            weights: { display: '400;600;700', body: '400;500;700' }, tags: %w[warm editorial handmade food] },
      'playfair_manrope' => { display: 'Playfair Display', body: 'Manrope', display_weight: 500, display_case: 'none', tracking: -0.01, scale: 1.0,
                              weights: { display: '400;500;700', body: '400;500;700' }, tags: %w[luxury editorial classic fashion] },
      'cormorant_nunito' => { display: 'Cormorant Garamond', body: 'Nunito Sans', display_weight: 500, display_case: 'none', tracking: -0.005, scale: 1.12,
                              weights: { display: '400;500;600', body: '400;600;700' }, tags: %w[luxury calm editorial beauty] },
      'dmserif_dmsans' => { display: 'DM Serif Display', body: 'DM Sans', display_weight: 400, display_case: 'none', tracking: -0.01, scale: 1.0,
                            weights: { display: '400', body: '400;500;700' }, tags: %w[classic warm editorial food] },
      'baskerville_source' => { display: 'Libre Baskerville', body: 'Source Sans 3', display_weight: 400, display_case: 'none', tracking: -0.01, scale: 0.92,
                                weights: { display: '400;700', body: '400;600;700' }, tags: %w[classic bookish calm] },
      'lora_lato' => { display: 'Lora', body: 'Lato', display_weight: 600, display_case: 'none', tracking: -0.01, scale: 1.0,
                       weights: { display: '400;600;700', body: '400;700' }, tags: %w[warm classic food friendly] },
      'marcellus_jost' => { display: 'Marcellus', body: 'Jost', display_weight: 400, display_case: 'none', tracking: 0.01, scale: 1.0,
                            weights: { display: '400', body: '300;400;500' }, tags: %w[luxury minimal jewellery calm] },
      'josefin_lato' => { display: 'Josefin Sans', body: 'Lato', display_weight: 600, display_case: 'uppercase', tracking: 0.06, scale: 0.82,
                          weights: { display: '400;600', body: '400;700' }, tags: %w[elegant minimal fashion] },
      'spacegrotesk_inter' => { display: 'Space Grotesk', body: 'Inter', display_weight: 600, display_case: 'none', tracking: -0.025, scale: 0.95,
                                weights: { display: '500;600;700', body: '400;500;600' }, tags: %w[tech modern bold] },
      'sora_inter' => { display: 'Sora', body: 'Inter', display_weight: 600, display_case: 'none', tracking: -0.025, scale: 0.92,
                        weights: { display: '400;600;700', body: '400;500;600' }, tags: %w[tech modern clean] },
      'outfit_inter' => { display: 'Outfit', body: 'Inter', display_weight: 600, display_case: 'none', tracking: -0.02, scale: 0.96,
                          weights: { display: '400;600;700', body: '400;500;600' }, tags: %w[modern clean friendly] },
      'manrope_manrope' => { display: 'Manrope', body: 'Manrope', display_weight: 700, display_case: 'none', tracking: -0.03, scale: 0.92,
                             weights: { display: '700;800', body: '400;500;600' }, tags: %w[modern minimal clean tech] },
      'archivo_archivo' => { display: 'Archivo Black', body: 'Archivo', display_weight: 400, display_case: 'uppercase', tracking: -0.01, scale: 0.85,
                             weights: { display: '400', body: '400;500;700' }, tags: %w[bold streetwear sport] },
      'bebas_inter' => { display: 'Bebas Neue', body: 'Inter', display_weight: 400, display_case: 'uppercase', tracking: 0.01, scale: 1.15,
                         weights: { display: '400', body: '400;500;600' }, tags: %w[bold sport streetwear] },
      'anton_worksans' => { display: 'Anton', body: 'Work Sans', display_weight: 400, display_case: 'uppercase', tracking: 0.0, scale: 0.95,
                            weights: { display: '400', body: '400;500;600' }, tags: %w[bold streetwear loud] },
      'syne_inter' => { display: 'Syne', body: 'Inter', display_weight: 700, display_case: 'none', tracking: -0.02, scale: 0.9,
                        weights: { display: '600;700;800', body: '400;500;600' }, tags: %w[artistic bold modern] },
      'fredoka_nunito' => { display: 'Fredoka', body: 'Nunito', display_weight: 600, display_case: 'none', tracking: -0.01, scale: 0.95,
                            weights: { display: '500;600;700', body: '400;600;700' }, tags: %w[playful kids friendly] },
      'baloo_nunito' => { display: 'Baloo 2', body: 'Nunito', display_weight: 700, display_case: 'none', tracking: -0.01, scale: 0.95,
                          weights: { display: '600;700', body: '400;600;700' }, tags: %w[playful kids friendly] },
      'rubik_rubik' => { display: 'Rubik', body: 'Rubik', display_weight: 700, display_case: 'none', tracking: -0.02, scale: 0.95,
                         weights: { display: '600;700;800', body: '400;500' }, tags: %w[playful bold friendly drinks] },
      'poppins_poppins' => { display: 'Poppins', body: 'Poppins', display_weight: 600, display_case: 'none', tracking: -0.02, scale: 0.92,
                             weights: { display: '500;600;700', body: '400;500' }, tags: %w[friendly modern clean] },
      # The pairings most used by leading Shopify themes and stores (added Dec 2026)
      'manrope_inter' => { display: 'Manrope', body: 'Inter', display_weight: 700, display_case: 'none', tracking: -0.03, scale: 0.92,
                           weights: { display: '600;700;800', body: '400;500;600' }, tags: %w[modern clean minimal] },
      'montserrat_inter' => { display: 'Montserrat', body: 'Inter', display_weight: 700, display_case: 'none', tracking: -0.02, scale: 0.9,
                              weights: { display: '600;700;800', body: '400;500;600' }, tags: %w[modern clean sport] },
      'jakarta_jakarta' => { display: 'Plus Jakarta Sans', body: 'Plus Jakarta Sans', display_weight: 700, display_case: 'none', tracking: -0.025, scale: 0.92,
                             weights: { display: '700;800', body: '400;500;600' }, tags: %w[modern clean tech] },
      'inter_roboto' => { display: 'Inter', body: 'Roboto', display_weight: 700, display_case: 'none', tracking: -0.025, scale: 0.92,
                          weights: { display: '600;700;800', body: '400;500' }, tags: %w[tech clean minimal] },
      'outfit_dmsans' => { display: 'Outfit', body: 'DM Sans', display_weight: 600, display_case: 'none', tracking: -0.02, scale: 0.96,
                           weights: { display: '500;600;700', body: '400;500;700' }, tags: %w[modern friendly clean] },
      'poppins_dmsans' => { display: 'Poppins', body: 'DM Sans', display_weight: 600, display_case: 'none', tracking: -0.02, scale: 0.92,
                            weights: { display: '500;600;700', body: '400;500;700' }, tags: %w[friendly modern beauty] },
      'playfair_dmsans' => { display: 'Playfair Display', body: 'DM Sans', display_weight: 500, display_case: 'none', tracking: -0.01, scale: 1.0,
                             weights: { display: '400;500;600', body: '400;500;700' }, tags: %w[luxury editorial elegant] },
      'bodoni_jost' => { display: 'Bodoni Moda', body: 'Jost', display_weight: 500, display_case: 'none', tracking: -0.01, scale: 1.0,
                         weights: { display: '400;500;600', body: '400;500' }, tags: %w[luxury fashion elegant] },
      'instrument_inter' => { display: 'Instrument Serif', body: 'Inter', display_weight: 400, display_case: 'none', tracking: -0.01, scale: 1.12,
                              weights: { display: '400', body: '400;500;600' }, tags: %w[editorial modern elegant] },
      'oswald_inter' => { display: 'Oswald', body: 'Inter', display_weight: 600, display_case: 'uppercase', tracking: 0.0, scale: 0.95,
                          weights: { display: '500;600;700', body: '400;500;600' }, tags: %w[bold sport loud] },
      'barlow_barlow' => { display: 'Barlow Condensed', body: 'Barlow', display_weight: 700, display_case: 'uppercase', tracking: 0.0, scale: 1.05,
                           weights: { display: '600;700;800', body: '400;500;600' }, tags: %w[bold sport streetwear] },
      'barlowcond_inter' => { display: 'Barlow Condensed', body: 'Inter', display_weight: 800, display_case: 'uppercase', tracking: 0.01, scale: 1.08,
                              weights: { display: '600;700;800', body: '400;500;600;700' }, tags: %w[bold industrial tools] },
      'bricolage_inter' => { display: 'Bricolage Grotesque', body: 'Inter', display_weight: 700, display_case: 'none', tracking: -0.03, scale: 0.95,
                             weights: { display: '600;700;800', body: '400;500;600' }, tags: %w[artistic modern bold] },
      'unbounded_manrope' => { display: 'Unbounded', body: 'Manrope', display_weight: 600, display_case: 'none', tracking: -0.02, scale: 0.8,
                               weights: { display: '500;600;700', body: '400;500;600' }, tags: %w[bold modern tech] }
    }.freeze

    DEFAULT = 'outfit_inter'

    module_function

    def find(key)
      data = PAIRINGS[key.to_s] || PAIRINGS[DEFAULT]
      data.merge(key: PAIRINGS.key?(key.to_s) ? key.to_s : DEFAULT)
    end

    def known?(key)
      PAIRINGS.key?(key.to_s)
    end

    # Pairing keys that have at least one of the tags, best matches first
    def with_tags(tags)
      wanted = Array(tags).map(&:to_s)
      scored = PAIRINGS.map { |key, data| [key, (data[:tags] & wanted).size] }.select { |_, score| score.positive? }
      scored.sort_by { |key, score| [-score, key] }.map(&:first)
    end

    # Google Fonts stylesheet for one pairing
    def fonts_url(pairing)
      families = [[pairing[:display], pairing[:weights][:display]], [pairing[:body], pairing[:weights][:body]]]
                 .uniq(&:first)
      families = families.map { |name, weights| name == pairing[:body] && name == pairing[:display] ? [name, (pairing[:weights][:display].split(';') + pairing[:weights][:body].split(';')).uniq.sort.join(';')] : [name, weights] }
      query = families.map { |name, weights| "family=#{name.tr(' ', '+')}:wght@#{weights}" }.join('&')
      "https://fonts.googleapis.com/css2?#{query}&display=swap"
    end

    # CSS font stacks with good fallbacks
    def stack(name, kind)
      serif = %w[Fraunces Playfair\ Display Cormorant\ Garamond DM\ Serif\ Display Libre\ Baskerville Lora Marcellus Bodoni\ Moda Instrument\ Serif].include?(name)
      fallback = if kind == :display && serif then "Georgia, 'Times New Roman', serif"
                 else "system-ui, -apple-system, 'Segoe UI', sans-serif"
                 end
      "'#{name}', #{fallback}"
    end
  end
end