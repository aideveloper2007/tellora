# frozen_string_literal: true

# Which design each store uses (a short hash of its category, fonts, shapes, colour
# family, tone and section layout; see DesignEngine::Composer). Used to give every
# new store a design no other live store has.
#
# Always in the public schema (one list for all stores), whatever tenant is active.
class DesignFingerprint < ApplicationRecord
  self.table_name = 'public.design_fingerprints'

  validates :fingerprint, :tenant_code, presence: true

  # Is this design already used by another store?
  def self.taken?(fingerprint, except_tenant: nil)
    scope = where(fingerprint: fingerprint)
    scope = scope.where.not(tenant_code: except_tenant) if except_tenant.present?
    scope.exists?
  end

  # The store's current design (one row per store)
  def self.record!(tenant_code:, fingerprint:, category:)
    row = find_or_initialize_by(tenant_code: tenant_code)
    row.update!(fingerprint: fingerprint, category: category)
    row
  end

  def self.release!(tenant_code)
    where(tenant_code: tenant_code).delete_all
  end
end
