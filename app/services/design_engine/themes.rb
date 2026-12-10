# frozen_string_literal: true

module DesignEngine
  # Hand-made themes (config/design_engine/themes.yml): fixed, approved designs offered to
  # the kinds of store they fit, like Shopify theme presets. A theme is settings only; its
  # sections are the normal section files in the variant 'pro'.
  #
  #   DesignEngine::Themes.names                  # ["tools"]
  #   DesignEngine::Themes.find('tools')          # the theme's settings, with 'key'
  #   DesignEngine::Themes.for_category('tools')  # "tools" (the theme a kind of store gets)
  #   DesignEngine::Themes.style('tools')         # the theme as a Personality style
  module Themes
    FILE = 'config/design_engine/themes.yml'
    HEADERS = %w[search_bar spree].freeze
    FOOTERS = %w[pro spree].freeze

    module_function

    def all
      @all ||= load_themes
    end

    def names
      all.keys
    end

    def known?(name)
      all.key?(name.to_s)
    end

    def find(name)
      all[name.to_s]
    end

    # The theme made for a kind of store (recipe key), or nil
    def for_category(category)
      return nil if category.blank?

      all.each_value.find { |theme| theme['fits'].include?(category.to_s) }&.fetch('key')
    end

    # Header and footer style of a store's design ('spree' when it is not in a theme)
    def header_for(design)
      theme = design.is_a?(Hash) ? find(design['personality']) : nil
      theme ? theme['header'] : 'spree'
    end

    def footer_for(design)
      theme = design.is_a?(Hash) ? find(design['personality']) : nil
      theme ? theme['footer'] : 'spree'
    end

    # The theme in the shape of a Personality style (Personality.apply!)
    def style(name)
      theme = find(name) or return nil
      areas = theme['areas']
      {
        fonts: theme['fonts'], shape: theme['shape'], density: theme['density'], tone: theme['tone'],
        ratio: theme['photo_ratio'], frame: theme['photo_frame'],
        header: areas['header'], footer: areas['footer'], top: areas['top'], heading: areas['heading'],
        layouts: [theme['home']], products: theme['products']
      }
    end

    def reload!
      @all = nil
    end

    def load_themes
      raw = YAML.safe_load(File.read(Rails.root.join(FILE))) || {}
      raw.each_with_object({}) do |(key, theme), out|
        theme = theme.merge('key' => key.to_s)
        check!(theme)
        out[key.to_s] = theme.freeze
      end.freeze
    end

    # A theme with a mistake would break every store using it: refuse it at load time
    def check!(theme)
      key = theme['key']
      raise "Theme #{key}: fits must list kinds of store" unless theme['fits'].is_a?(Array) && theme['fits'].all? { |k| Recipes.known?(k) }
      raise "Theme #{key}: colours must be [deep, accent, page] hex codes" unless theme['colours'].is_a?(Array) && theme['colours'].any? &&
                                                                               theme['colours'].all? { |set| set.is_a?(Array) && set.size == 3 && set.all? { |c| Palette.hex?(c) } }
      raise "Theme #{key}: unknown fonts" unless Array(theme['fonts']).any? && Array(theme['fonts']).all? { |f| Typography.known?(f) }
      raise "Theme #{key}: header must be one of #{HEADERS.join(', ')}" unless HEADERS.include?(theme['header'])
      raise "Theme #{key}: footer must be one of #{FOOTERS.join(', ')}" unless FOOTERS.include?(theme['footer'])
      raise "Theme #{key}: areas must set header, footer, top and heading" unless theme['areas'].is_a?(Hash) && %w[header footer top heading].all? { |a| theme['areas'][a].present? }
      raise "Theme #{key}: stylesheet must be a plain name" unless theme['stylesheet'].to_s.match?(/\A[a-z0-9_-]+\z/)

      home = theme['home']
      raise "Theme #{key}: home must list sections" unless home.is_a?(Array) && home.any?

      home.each do |type, variant|
        raise "Theme #{key}: unknown section #{type}/#{variant}" unless Recipes::VARIANTS[type]&.include?(variant)
      end
    end
  end
end
