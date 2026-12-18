# frozen_string_literal: true

# Every customer's store is its own shop. Spree's admin lists "all stores" in a few places
# (product "Stores" box, payment method stores, the store switcher in the top-left menu),
# which showed the names and addresses of every other customer's store.
# Here the admin only ever sees the store it is on.
module Spree
  module Admin
    module StoresHelperDecorator
      def available_stores
        @available_stores ||= Spree::Store.where(id: current_store&.id)
                                          .includes(:logo_attachment, :favicon_image_attachment, :default_custom_domain)
      end
    end

    StoresHelper.prepend(StoresHelperDecorator) unless StoresHelper.ancestors.include?(StoresHelperDecorator)
  end
end
