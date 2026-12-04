# frozen_string_literal: true

require 'securerandom'

module DesignEngine
  # A store's design, saved on its theme (preferences 'design'), and what the
  # storefront needs from it: the CSS variables and the fonts stylesheet.
  #
  #   DesignEngine::Spec.new_seed                 # random code for a new store
  #   DesignEngine::Spec.save!(theme, spec)
  #   DesignEngine::Spec.for(theme)               # the saved design, or nil
  #   DesignEngine::Spec.css_variables(spec)      # ":root{--de-bg:#f8fafb;...}"
  #   DesignEngine::Spec.fonts_url(spec)          # Google Fonts stylesheet
  #   DesignEngine::Spec.body_classes(spec)       # "de-tone-light de-frame-arch ..."
  #
  # Every value is checked again when it is turned into CSS, so a damaged or edited
  # record can never inject anything into the page.
  module Spec
    KEY = 'design'
    COLOR_ROLES = %w[background surface muted ink ink_soft line accent accent_dark on_accent accent_soft link].freeze

    module_function

    def new_seed
      SecureRandom.hex(4)
    end

    def save!(theme, spec)
      prefs = (theme.preferences || {}).to_h.reject { |k, _| k.to_s == KEY }
      theme.update_column(:preferences, prefs.merge(KEY => plain(spec)))
    end

    def for(theme)
      prefs = theme&.preferences || {}
      spec = prefs[KEY] || prefs[KEY.to_sym]
      spec.is_a?(Hash) && spec['tokens'].is_a?(Hash) ? spec : nil
    end

    # The design as CSS custom properties, used by public/design_engine/engine.css
    def css_variables(spec)
      tokens = spec['tokens'] || {}
      palette = tokens['palette'] || {}
      font = Typography.find(tokens['fonts'])
      shape = Recipes::SHAPES[tokens['shape'].to_s] || Recipes::SHAPES['soft']
      density = Recipes::DENSITIES[tokens['density'].to_s] || Recipes::DENSITIES['regular']
      ratio = Recipes::RATIOS.include?(tokens['photo_ratio'].to_s) ? tokens['photo_ratio'].to_s : '1/1'
      arch = tokens['photo_frame'].to_s == 'arch'

      vars = COLOR_ROLES.to_h do |role|
        value = palette[role].to_s
        ["--de-#{role.tr('_', '-')}", Palette.hex?(value) ? Palette.normalize(value) : fallback(role)]
      end
      vars.merge!(
        '--de-font-display' => Typography.stack(font[:display], :display),
        '--de-font-body' => Typography.stack(font[:body], :body),
        '--de-display-weight' => font[:display_weight].to_i.to_s,
        '--de-display-case' => font[:display_case] == 'uppercase' ? 'uppercase' : 'none',
        '--de-tracking' => "#{font[:tracking].to_f}em",
        '--de-scale' => font[:scale].to_f.to_s,
        '--de-radius' => shape['radius'],
        '--de-button-radius' => shape['button_radius'],
        '--de-space' => density['space'],
        '--de-photo-ratio' => ratio.sub('/', ' / '),
        '--de-photo-radius' => arch ? '999px 999px 0 0' : shape['radius']
      )
      ":root{#{vars.map { |k, v| "#{k}:#{v}" }.join(';')}}"
    end

    def fonts_url(spec)
      Typography.fonts_url(Typography.find(spec.dig('tokens', 'fonts')))
    end

    def body_classes(spec)
      tokens = spec['tokens'] || {}
      [
        "de-tone-#{tokens.dig('palette', 'tone') == 'dark' ? 'dark' : 'light'}",
        "de-frame-#{tokens['photo_frame'].to_s == 'arch' ? 'arch' : 'plain'}",
        "de-shape-#{Recipes::SHAPES.key?(tokens['shape'].to_s) ? tokens['shape'] : 'soft'}",
        "de-cat-#{Recipes.known?(spec['category']) ? spec['category'] : Recipes::DEFAULT}"
      ].join(' ')
    end

    def fallback(role)
      {
        'background' => '#ffffff', 'surface' => '#ffffff', 'muted' => '#f4f4f5', 'ink' => '#111111',
        'ink_soft' => '#555555', 'line' => '#e4e4e7', 'accent' => '#111111', 'accent_dark' => '#000000',
        'on_accent' => '#ffffff', 'accent_soft' => '#f4f4f5', 'link' => '#111111'
      }.fetch(role)
    end

    # Theme preferences are stored as YAML that only accepts plain Ruby types
    def plain(value)
      case value
      when Hash then value.each_with_object({}) { |(k, v), out| out[String.new(k.to_s)] = plain(v) }
      when Array then value.map { |v| plain(v) }
      when String then String.new(value.to_str)
      when Numeric, true, false, nil then value
      else String.new(value.to_s)
      end
    end
  end
end
