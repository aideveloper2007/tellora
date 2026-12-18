# frozen_string_literal: true

# For stores that already exist:
#   bin/rails stores:admins
# In every store: removes spree@example.com and adds admin@<store address> with the default
# password (an existing admin@ login is left as it is).
namespace :stores do
  desc 'Remove the Spree demo admin and add admin@<store address> to every store'
  task admins: :environment do
    connection = ActiveRecord::Base.connection
    Spree::Store.where.not(code: [nil, '']).order(:id).each do |store|
      code = store.code
      unless connection.select_value("SELECT 1 FROM pg_namespace WHERE nspname = #{connection.quote(code)}")
        puts "#{code}: no store schema, skipped"
        next
      end

      host = store.url.to_s.sub(%r{\Ahttps?://}, '').split(%r{[/:]}).first.to_s.downcase
      if host.blank?
        puts "#{code}: no store address, skipped"
        next
      end

      Apartment::Tenant.switch(code) do
        removed = StoreAdmins.remove_demo!
        tenant_store = Spree::Store.find_by(id: store.id) || store
        admin = StoreAdmins.add_default!(host, tenant_store)
        ok = admin.valid_password?(StoreAdmins::DEFAULT_PASSWORD) && admin.spree_admin?(tenant_store)
        puts "#{code}: #{admin.email} #{ok ? 'can log in to admin' : 'CHECK: no admin access or password changed'}, demo admin removed: #{removed}"
      end
    rescue StandardError => e
      puts "#{code}: FAILED - #{e.class}: #{e.message}"
    end
  end
end
