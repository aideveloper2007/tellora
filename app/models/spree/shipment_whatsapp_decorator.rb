# frozen_string_literal: true

# WhatsApp "your order has shipped" message to the customer (WhatsappOrderNotificationJob) when
# a shipment is marked shipped, with its tracking number when there is one.
module Spree
  module ShipmentWhatsappDecorator
    def self.prepended(base)
      # Added once, even when this file is loaded again in development
      return if base.instance_variable_get(:@tellora_whatsapp_hook)

      base.state_machine.after_transition to: :shipped, do: :queue_whatsapp_shipped
      base.instance_variable_set(:@tellora_whatsapp_hook, true)
    end

    private

    def queue_whatsapp_shipped
      return unless WhatsappNotifier.enabled?

      tenant = Apartment::Tenant.current
      return if tenant.blank? || tenant == 'public'

      WhatsappOrderNotificationJob.perform_in(20, tenant, order_id, 'shipped', id)
    rescue StandardError => e
      Rails.logger.warn("[WhatsApp] could not queue shipped for shipment #{number}: #{e.class} - #{e.message}")
    end
  end
end

Spree::Shipment.prepend(Spree::ShipmentWhatsappDecorator) unless Spree::Shipment.ancestors.include?(Spree::ShipmentWhatsappDecorator)
