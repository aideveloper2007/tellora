# frozen_string_literal: true

# Store admins manage their own store only: they cannot add or delete stores from the admin
# (the "+ > New store" menu). New stores are created only by the platform's store builder.
module Spree
  module AbilityDecorator
    def initialize(user, options = {})
      super
      cannot %i[create destroy], Spree::Store
    end
  end

  Ability.prepend(AbilityDecorator) unless Ability.ancestors.include?(AbilityDecorator)
end
