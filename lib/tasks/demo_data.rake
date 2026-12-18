# frozen_string_literal: true

# Demo data for showing a store (customers, orders over the last 60 days, returns, promotions).
#
#   bin/rails "demo:fill[shaaranga]"    adds the demo data (and sets the store to INR)
#   bin/rails "demo:clear[shaaranga]"   removes every demo customer, order, return and promotion
#
# Uses the store's own products. Everything added is remembered in the store's private
# metadata ("demo_data"), so "clear" removes exactly that and nothing else.
# Demo customers have emails like priya.sharma@demo.<store address>.
module DemoData
  CURRENCY = 'INR'
  DAYS = 60
  ORDERS = 60
  SEED = 2026

  PEOPLE = [
    %w[Priya Sharma], %w[Rahul Verma], %w[Ananya Iyer], %w[Arjun Reddy], %w[Sneha Patil],
    %w[Vikram Singh], %w[Kavya Nair], %w[Rohan Mehta], %w[Divya Rao], %w[Aditya Joshi],
    %w[Meera Pillai], %w[Karthik Subramanian], %w[Pooja Gupta], %w[Siddharth Menon], %w[Neha Kulkarni],
    %w[Manish Agarwal], %w[Lakshmi Krishnan], %w[Varun Kapoor], %w[Ishita Banerjee], %w[Harish Gowda],
    %w[Shruti Desai], %w[Nikhil Chauhan], %w[Aishwarya Hegde], %w[Suresh Babu], %w[Ritu Malhotra]
  ].freeze

  # city, state code, state name, pin code, street
  PLACES = [
    ['Bengaluru', 'KA', 'Karnataka', '560038', '12th Main Road, Indiranagar'],
    ['Mumbai', 'MH', 'Maharashtra', '400050', 'Hill Road, Bandra West'],
    ['Chennai', 'TN', 'Tamil Nadu', '600017', 'Usman Road, T. Nagar'],
    ['Hyderabad', 'TG', 'Telangana', '500034', 'Road No. 10, Banjara Hills'],
    ['Pune', 'MH', 'Maharashtra', '411004', 'FC Road, Shivajinagar'],
    ['New Delhi', 'DL', 'Delhi', '110048', 'M Block Market, Greater Kailash'],
    ['Kolkata', 'WB', 'West Bengal', '700019', 'Gariahat Road, Ballygunge'],
    ['Kochi', 'KL', 'Kerala', '682016', 'MG Road, Ernakulam'],
    ['Jaipur', 'RJ', 'Rajasthan', '302001', 'MI Road, C-Scheme'],
    ['Ahmedabad', 'GJ', 'Gujarat', '380009', 'CG Road, Navrangpura']
  ].freeze

  module_function

  def store_for(code)
    raise ArgumentError, 'Give the store code, e.g. bin/rails "demo:fill[shaaranga]"' if code.blank?

    public_store = Spree::Store.find_by!(code: code)
    connection = ActiveRecord::Base.connection
    unless connection.select_value("SELECT 1 FROM pg_namespace WHERE nspname = #{connection.quote(code)}")
      raise ArgumentError, "No store schema for #{code}"
    end

    public_store
  end

  def host_of(store)
    store.url.to_s.sub(%r{\Ahttps?://}, '').split(%r{[/:]}).first.to_s.downcase
  end

  def remember(store, data)
    meta = (store.private_metadata || {}).to_h
    store.update_column(:private_metadata, meta.merge('demo_data' => data))
  end

  def remembered(store)
    (store.private_metadata || {}).to_h['demo_data'] || {}
  end

  # ---- currency ------------------------------------------------------------------

  def use_inr!(store)
    store.update_columns(default_currency: CURRENCY, supported_currencies: CURRENCY)
    begin
      store.update_column(:preferences, store.preferences.merge(timezone: 'Asia/Kolkata')) if store.respond_to?(:preferences)
    rescue StandardError => e
      puts "  time zone not changed: #{e.message}"
    end

    added = 0
    Spree::Variant.includes(:prices).find_each do |variant|
      next if variant.prices.any? { |p| p.currency == CURRENCY && p.amount.present? }

      source = variant.prices.detect { |p| p.amount.present? }
      next unless source

      price = variant.prices.find_or_initialize_by(currency: CURRENCY)
      price.amount = source.amount
      price.compare_at_amount = source.compare_at_amount if price.respond_to?(:compare_at_amount=)
      price.save!
      added += 1
    end
    added
  end

  # ---- people ----------------------------------------------------------------------

  def india
    Spree::Country.find_by(iso: 'IN') or raise 'India is missing from the countries list'
  end

  def state_for(country, code, name)
    country.states.find_by(abbr: code) || country.states.find_by(name: name) ||
      (code == 'TG' && country.states.find_by(abbr: 'TS'))
  end

  def address_for(user, first, last, place, rng, country)
    city, code, state_name, pin, street = place
    state = state_for(country, code, state_name) || country.states.order(:name).first
    attrs = {
      firstname: first, lastname: last, address1: "#{rng.rand(2..220)}, #{street}", city: city,
      zipcode: pin, phone: "9#{rng.rand(100_000_000..999_999_999)}", country: country
    }
    state ? attrs[:state] = state : attrs[:state_name] = state_name
    attrs[:user] = user if Spree::Address.reflect_on_association(:user)
    Spree::Address.create!(attrs)
  end

  def create_customers!(store, rng)
    host = host_of(store)
    country = india
    PEOPLE.each_with_index.map do |(first, last), i|
      email = "#{first.downcase}.#{last.downcase}@demo.#{host}"
      user = Spree.user_class.find_by(email: email)
      unless user
        password = SecureRandom.base58(24)
        user = Spree.user_class.new(email: email, password: password, password_confirmation: password)
        user.first_name = first if user.respond_to?(:first_name=)
        user.last_name = last if user.respond_to?(:last_name=)
        user.login = email if user.respond_to?(:login=)
        user.save!
        joined = (DAYS - (i * DAYS / PEOPLE.size)).days.ago - rng.rand(0..20).hours
        user.update_columns(created_at: joined, updated_at: joined)
      end
      address = Spree::Address.where(user_id: user.id).first if Spree::Address.column_names.include?('user_id')
      address ||= address_for(user, first, last, PLACES[i % PLACES.size], rng, country)
      if user.respond_to?(:bill_address_id) && user.bill_address_id.nil?
        user.update_columns(bill_address_id: address.id, ship_address_id: address.id)
      end
      [user, address]
    end
  end

  # ---- orders ----------------------------------------------------------------------

  def payment_method_for(store)
    method = Spree::PaymentMethod.where(active: true).detect { |m| !m.respond_to?(:source_required?) || !m.source_required? }
    return [method, false] if method

    method = Spree::PaymentMethod::Check.create!(name: 'Cash on Delivery', active: true, display_on: 'both',
                                                 stores: [store])
    [method, true]
  end

  def demo_variants
    Spree::Variant.joins(:product).merge(Spree::Product.where(deleted_at: nil)).includes(:prices, :product)
                  .select { |v| v.prices.any? { |p| p.currency == CURRENCY && p.amount.to_f.positive? } }
                  .reject { |v| v.is_master? && v.product.has_variants? }
  end

  # Most orders in the last weeks, so the sales chart grows
  def order_times(rng)
    Array.new(ORDERS) do
      day = (DAYS * (1 - Math.sqrt(rng.rand))).floor
      (day.days + rng.rand(9..21).hours + rng.rand(0..59).minutes).ago.change(sec: 0)
    end.sort
  end

  # delivered / shipped / paid (ready to ship) / pending payment
  def status_for(time)
    age = (Time.current - time) / 1.day
    return :delivered if age > 6
    return :shipped if age > 3
    return :paid if age > 1

    :pending
  end

  def create_order!(store, user, address, variants, time, status, rng, payment_method, stock_location)
    order = Spree::Order.new(store: store, user: user, email: user.email, currency: CURRENCY,
                             bill_address: address, ship_address: address)
    order.private_metadata = { 'demo' => true } if order.respond_to?(:private_metadata=)
    order.save!

    variants.sample(rng.rand(1..3), random: rng).each do |variant|
      line = order.line_items.new(variant: variant, quantity: rng.rand(1..2), currency: CURRENCY,
                                  price: variant.amount_in(CURRENCY))
      line.valid? # fills price and tax category from the product
      line.price = variant.amount_in(CURRENCY) if line.price.blank?
      line.save!(validate: false) # demo order: skip the stock check, stock is not changed
    end
    order.reload.update_with_updater!

    shipped = %i[delivered shipped].include?(status)
    shipment = Spree::Shipment.create!(order: order, stock_location: stock_location, address: address, cost: 0,
                                       state: shipped ? 'shipped' : (status == :paid ? 'ready' : 'pending'),
                                       shipped_at: shipped ? time + rng.rand(1..2).days : nil,
                                       tracking: shipped ? "SR#{rng.rand(10**9..(10**10) - 1)}" : nil)
    order.line_items.each do |line|
      Spree::InventoryUnit.create!(order: order, shipment: shipment, line_item: line, variant: line.variant,
                                   quantity: line.quantity, state: shipped ? 'shipped' : 'on_hand')
    end

    paid = status != :pending
    payment = order.payments.new(payment_method: payment_method, amount: order.total)
    payment.valid? # gives the payment its number
    payment.save!(validate: false)
    payment.update_columns(state: paid ? 'completed' : 'pending', created_at: time, updated_at: time)

    order.update_columns(state: 'complete', completed_at: time, created_at: time - rng.rand(5..40).minutes,
                         updated_at: time, payment_total: paid ? order.total : 0,
                         payment_state: paid ? 'paid' : 'balance_due',
                         shipment_state: shipped ? 'shipped' : (paid ? 'ready' : 'pending'))
    order
  end

  # ---- returns -----------------------------------------------------------------------

  def create_returns!(store, orders, stock_location)
    reasons = ['Wrong size', 'Damaged in delivery'].map do |name|
      Spree::ReturnAuthorizationReason.find_or_create_by!(name: name)
    end
    candidates = orders.select { |o| o.shipment_state == 'shipped' && o.inventory_units.size >= 2 }.last(3)
    result = { 'return_authorization_ids' => [], 'customer_return_ids' => [] }

    candidates.each_with_index do |order, i|
      unit = order.inventory_units.first
      authorization = Spree::ReturnAuthorization.new(order: order, stock_location: stock_location,
                                                     reason: reasons[i % reasons.size],
                                                     memo: 'Customer asked to return one item')
      authorization.return_items.build(inventory_unit: unit, return_quantity: unit.quantity)
      authorization.save!
      result['return_authorization_ids'] << authorization.id

      next if i.zero? # one return stays "authorized": waiting for the parcel

      customer_return = Spree::CustomerReturn.create!(store: store, stock_location: stock_location,
                                                      return_items: authorization.return_items.to_a)
      result['customer_return_ids'] << customer_return.id
    rescue StandardError => e
      puts "  return for order #{order.number} skipped: #{e.class}: #{e.message}"
    end
    result
  end

  # ---- promotions --------------------------------------------------------------------

  def create_promotions!(store)
    [['Welcome offer', 'welcome10', 10, 'First order: 10% off'],
     ['Festive sale', 'festive15', 15, 'Festive season: 15% off']].filter_map do |name, code, percent, text|
      next if Spree::Promotion.where(code: code).exists?

      promotion = Spree::Promotion.new(name: name, code: code, description: text, starts_at: 30.days.ago,
                                       expires_at: 60.days.from_now)
      promotion.kind = :coupon_code if promotion.respond_to?(:kind=)
      promotion.stores = [store] if promotion.respond_to?(:stores=)
      promotion.private_metadata = { 'demo' => true } if promotion.respond_to?(:private_metadata=)
      action = Spree::Promotion::Actions::CreateAdjustment.new
      action.calculator = Spree::Calculator::FlatPercentItemTotal.new(preferred_flat_percent: percent)
      promotion.promotion_actions << action
      promotion.save!
      promotion.id
    end
  end

  # ---- fill / clear ------------------------------------------------------------------

  def fill!(public_store)
    Apartment::Tenant.switch(public_store.code) do
      store = Spree::Store.find_by(id: public_store.id) || public_store
      if remembered(store).present?
        puts "#{store.code} already has demo data. Run demo:clear first."
        return
      end

      rng = Random.new(SEED)
      prices = use_inr!(store)
      puts "Currency set to #{CURRENCY} (#{prices} prices added)"

      variants = demo_variants
      raise 'This store has no products with a price' if variants.empty?

      sample = variants.first
      puts "Example price: #{sample.product.name} = #{Spree::Money.new(sample.amount_in(CURRENCY), currency: CURRENCY)}"

      stock_location = Spree::StockLocation.order(:id).first or raise 'The store has no stock location'
      payment_method, own_method = payment_method_for(store)
      people = create_customers!(store, rng)
      puts "#{people.size} customers"

      data = { 'user_ids' => people.map { |u, _| u.id }, 'address_ids' => people.map { |_, a| a.id },
               'order_ids' => [], 'payment_method_id' => (own_method ? payment_method.id : nil) }
      remember(store, data)

      order_times(rng).each do |time|
        user, address = people.sample(random: rng)
        order = create_order!(store, user, address, variants, time, status_for(time), rng, payment_method, stock_location)
        data['order_ids'] << order.id
        remember(store, data) # so "clear" can remove it even if a later step fails
      end
      remember(store, data)
      puts "#{data['order_ids'].size} orders"

      orders = Spree::Order.where(id: data['order_ids']).order(:completed_at).to_a
      data.merge!(create_returns!(store, orders, stock_location))
      remember(store, data)
      puts "#{data['return_authorization_ids'].size} returns (#{data['customer_return_ids'].size} received)"

      data['promotion_ids'] = create_promotions!(store)
      remember(store, data)
      puts "#{data['promotion_ids'].size} promotions: WELCOME10, FESTIVE15"
      puts "Done. Remove it all with: bin/rails \"demo:clear[#{store.code}]\""
    end
  end

  def clear!(public_store)
    Apartment::Tenant.switch(public_store.code) do
      store = Spree::Store.find_by(id: public_store.id) || public_store
      data = remembered(store)
      if data.blank?
        puts "#{store.code} has no demo data."
        return
      end

      order_ids = Array(data['order_ids'])
      ActiveRecord::Base.transaction do
        return_item_ids = Spree::ReturnItem.where(return_authorization_id: Array(data['return_authorization_ids'])).ids
        Spree::StockMovement.where(originator_type: 'Spree::ReturnAuthorization',
                                   originator_id: Array(data['return_authorization_ids'])).delete_all
        Spree::ReturnItem.where(id: return_item_ids).delete_all
        Spree::CustomerReturn.where(id: Array(data['customer_return_ids'])).delete_all
        Spree::ReturnAuthorization.where(id: Array(data['return_authorization_ids'])).delete_all

        shipment_ids = Spree::Shipment.where(order_id: order_ids).ids
        line_item_ids = Spree::LineItem.where(order_id: order_ids).ids
        Spree::InventoryUnit.where(order_id: order_ids).delete_all
        Spree::Adjustment.where(order_id: order_ids).delete_all
        Spree::ShippingRate.where(shipment_id: shipment_ids).delete_all
        Spree::Shipment.where(id: shipment_ids).delete_all
        Spree::Payment.where(order_id: order_ids).delete_all
        Spree::LineItem.where(id: line_item_ids).delete_all
        Spree::StateChange.where(stateful_type: 'Spree::Order', stateful_id: order_ids).delete_all
        Spree::Order.where(id: order_ids).delete_all

        promotion_ids = Array(data['promotion_ids'])
        Spree::PromotionAction.where(promotion_id: promotion_ids).find_each(&:destroy!)
        Spree::StorePromotion.where(promotion_id: promotion_ids).delete_all if defined?(Spree::StorePromotion)
        Spree::Promotion.where(id: promotion_ids).delete_all

        user_ids = Array(data['user_ids'])
        Spree.user_class.where(id: user_ids).update_all(bill_address_id: nil, ship_address_id: nil) if Spree.user_class.column_names.include?('bill_address_id')
        Spree::Address.where(id: Array(data['address_ids'])).delete_all
        Spree.user_class.where(id: user_ids).find_each(&:destroy!)

        Spree::PaymentMethod.where(id: data['payment_method_id']).find_each(&:destroy!) if data['payment_method_id']

        meta = (store.private_metadata || {}).to_h.except('demo_data')
        store.update_column(:private_metadata, meta)
      end
      puts "Demo data removed from #{store.code}: #{order_ids.size} orders, #{Array(data['user_ids']).size} customers. " \
           'Currency stays INR.'
    end
  end
end

namespace :demo do
  desc 'Add demo customers, orders, returns and promotions to a store: bin/rails "demo:fill[shaaranga]"'
  task :fill, [:store] => :environment do |_t, args|
    DemoData.fill!(DemoData.store_for(args[:store]))
  end

  desc 'Remove the demo data of a store: bin/rails "demo:clear[shaaranga]"'
  task :clear, [:store] => :environment do |_t, args|
    DemoData.clear!(DemoData.store_for(args[:store]))
  end
end

