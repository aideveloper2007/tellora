# frozen_string_literal: true

# A store's favicon follows its colours (StoreFavicon): when the store's active design changes
# in Admin (theme settings saved, or another design made the active one), the favicon is drawn
# again from the store's new colours. Changes made in the builder are handled there.
module Spree
  module ThemeFaviconDecorator
    def self.prepended(base)
      # Added once, even when this file is loaded again in development
      return if base.instance_variable_get(:@tellora_favicon_hook)

      base.after_update_commit :queue_store_favicon, if: :favicon_colours_may_change?
      base.instance_variable_set(:@tellora_favicon_hook, true)
    end

    private

    def favicon_colours_may_change?
      default? && (saved_change_to_preferences? || saved_change_to_default?)
    end

    def queue_store_favicon
      StoreFavicon.later(store)
    rescue StandardError => e
      Rails.logger.warn("[StoreFavicon] could not queue for theme #{id}: #{e.class} - #{e.message}")
    end
  end
end

Spree::Theme.prepend(Spree::ThemeFaviconDecorator) unless Spree::Theme.ancestors.include?(Spree::ThemeFaviconDecorator)
