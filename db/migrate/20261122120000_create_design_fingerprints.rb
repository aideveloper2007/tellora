# frozen_string_literal: true

# One row per store: the fingerprint of its design (see DesignFingerprint).
# Created in the public schema only, even when the migration runs for every tenant.
class CreateDesignFingerprints < ActiveRecord::Migration[8.0]
  def up
    create_table 'public.design_fingerprints', if_not_exists: true do |t|
      t.string :tenant_code, null: false
      t.string :fingerprint, null: false
      t.string :category
      t.timestamps
    end
    add_index 'public.design_fingerprints', :tenant_code, unique: true, if_not_exists: true,
                                                          name: 'index_design_fingerprints_on_tenant_code'
    add_index 'public.design_fingerprints', :fingerprint, if_not_exists: true,
                                                          name: 'index_design_fingerprints_on_fingerprint'
  end

  def down
    drop_table 'public.design_fingerprints', if_exists: true
  end
end
