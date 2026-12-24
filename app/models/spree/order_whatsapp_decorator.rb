# frozen_string_literal: true

# WhatsApp order messages (WhatsappOrderNotificationJob): when an order is completed, one to the
# customer ("confirmed") and one to the store owner ("new order"); when it is cancelled, one to
# the customer. Sent 20 seconds later in the background, so checkout is never slowed or stopped.
module Spree
  module OrderWhatsappDecorator
    def self.prepended(base)
      # Added once, even when this file is loaded again in development
      return if base.instance_variable_get(:@tellora_whatsapp_hook)

      base.state_machine.after_transition to: :complete, do: :queue_whatsapp_order_placed
      base.state_machine.after_transition to: :canceled, do: :queue_whatsapp_order_cancelled
      base.instance_variable_set(:@tellora_whatsapp_hook, true)
    end

    private

    def queue_whatsapp_order_placed
      queue_whatsapp('confirmed')
      queue_whatsapp('new_order')
    end

    def queue_whatsapp_order_cancelled
      queue_whatsapp('cancelled')
    end

    def queue_whatsapp(event)
      return unless WhatsappNotifier.enabled?

      tenant = Apartment::Tenant.current
      return if tenant.blank? || tenant == 'public'

      WhatsappOrderNotificationJob.perform_in(20, tenant, id, event)
    rescue StandardError => e
      Rails.logger.warn("[WhatsApp] could not queue #{event} for order #{number}: #{e.class} - #{e.message}")
    end
  end
end

Spree::Order.prepend(Spree::OrderWhatsappDecorator) unless Spree::Order.ancestors.include?(Spree::OrderWhatsappDecorator)
