# frozen_string_literal: true

# Sends one WhatsApp message about an order (in the background, so checkout is never slowed).
#
#   WhatsappOrderNotificationJob.perform_async(tenant, order_id, 'confirmed')        # to the customer
#   WhatsappOrderNotificationJob.perform_async(tenant, order_id, 'new_order')        # to the store owner
#   WhatsappOrderNotificationJob.perform_async(tenant, order_id, 'shipped', shipment_id)
#   WhatsappOrderNotificationJob.perform_async(tenant, order_id, 'cancelled')
#
# The customer's number is the phone entered at checkout (shipping address, else billing); the
# owner's is the store's contact phone (Admin -> Settings -> Store). No number, no message.
#
# Templates to create in Meta WhatsApp Manager (category Utility, language English), with these
# exact names and texts:
#
#   order_confirmed  Hi {{1}}, your order {{2}} from {{3}} is confirmed. Total: {{4}}.
#                    View your order: {{5}} Thank you for shopping with us.
#   order_new_owner  New order {{1}} on {{2}}: {{3}} item(s), total {{4}}, from {{5}}.
#                    Open it here: {{6}} Please pack and ship it soon.
#   order_shipped    Hi {{1}}, your order {{2}} from {{3}} has been shipped. Tracking: {{4}}.
#                    Thank you for shopping with us.
#   order_cancelled  Hi {{1}}, your order {{2}} from {{3}} has been cancelled.
#                    For any questions, please contact the store. Thank you.
class WhatsappOrderNotificationJob
  include Sidekiq::Job
  sidekiq_options queue: 'default', retry: 5

  TEMPLATES = {
    'confirmed' => 'order_confirmed',
    'new_order' => 'order_new_owner',
    'shipped' => 'order_shipped',
    'cancelled' => 'order_cancelled'
  }.freeze

  def perform(tenant, order_id, event, shipment_id = nil)
    return unless WhatsappNotifier.enabled? && TEMPLATES.key?(event)

    Apartment::Tenant.switch(tenant) do
      order = Spree::Order.find_by(id: order_id)
      return unless order

      to = event == 'new_order' ? order.store&.contact_phone : customer_phone(order)
      return if WhatsappNotifier.phone(to).nil?

      WhatsappNotifier.send_template(to: to, template: TEMPLATES[event], params: params_for(order, event, shipment_id))
      Rails.logger.info("[WhatsApp] #{event} sent for order #{order.number} (#{tenant})")
    end
  rescue WhatsappNotifier::Rejected => e
    Rails.logger.warn("[WhatsApp] #{event} not sent for order #{order_id} (#{tenant}): #{e.message}")
  end

  private

  def params_for(order, event, shipment_id)
    store = order.store
    case event
    when 'confirmed'
      [first_name(order), order.number, store.name, order.display_total.to_s, order_link(order)]
    when 'new_order'
      [order.number, store.name, order.item_count, order.display_total.to_s, customer_label(order), admin_link(order)]
    when 'shipped'
      [first_name(order), order.number, store.name, tracking(order, shipment_id)]
    when 'cancelled'
      [first_name(order), order.number, store.name]
    end
  end

  def customer_phone(order)
    order.ship_address&.phone.presence || order.bill_address&.phone
  end

  def first_name(order)
    order.ship_address&.firstname.presence || order.bill_address&.firstname.presence || 'there'
  end

  def customer_label(order)
    name = [order.bill_address&.firstname, order.bill_address&.lastname].compact.join(' ').squish.presence || order.email
    city = order.ship_address&.city.presence
    city ? "#{name} (#{city})" : name.to_s
  end

  # The customer's order page (works for guests too, with the order's token)
  def order_link(order)
    "#{order.store.formatted_url_or_custom_domain}/orders/#{order.number}?token=#{order.token}"
  end

  def admin_link(order)
    "#{order.store.formatted_url}/admin/orders/#{order.number}/edit"
  end

  def tracking(order, shipment_id)
    shipment = order.shipments.find_by(id: shipment_id) || order.shipments.shipped.last
    shipment&.tracking.presence || 'shared by the store soon'
  end
end
