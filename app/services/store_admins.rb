# frozen_string_literal: true

# Admin logins inside a store (call these inside Apartment::Tenant.switch(store code)).
#
#   add_default!(host, store) -> "admin@<store address>" (e.g. admin@shaaranga.tellora.store) with the
#                          default password, sent to the customer, who changes it later.
#                          An existing one is left as it is, so a changed password is never reset.
#   remove_demo!        -> removes Spree's demo admin (spree@example.com), so no store shows
#                          or accepts it.
class StoreAdmins
  DEFAULT_PASSWORD = 'Admin123!q@'
  DEMO_EMAILS = %w[spree@example.com].freeze

  def self.default_email(host)
    "admin@#{host.to_s.strip.downcase}"
  end

  # store: the store this login manages (Spree gives admin rights per store)
  def self.add_default!(host, store)
    raise ArgumentError, 'Store address missing for the default admin' if host.blank?
    raise ArgumentError, 'Store missing for the default admin' unless store

    email = default_email(host)
    user = Spree.user_class.find_by(email: email)
    unless user
      user = Spree.user_class.new(email: email, password: DEFAULT_PASSWORD, password_confirmation: DEFAULT_PASSWORD)
      user.login = email if user.respond_to?(:login=)
      user.save!
    end

    admin_role = Spree::Role.find_or_create_by!(name: Spree::Role::ADMIN_ROLE)
    Spree::RoleUser.find_or_create_by!(role: admin_role, user: user, resource: store)
    user
  end

  # Returns how many demo admins were removed
  def self.remove_demo!
    [Spree.user_class, Spree.admin_user_class].uniq.sum do |klass|
      users = klass.where(email: DEMO_EMAILS).to_a
      users.each(&:destroy!)
      users.size
    end
  end
end