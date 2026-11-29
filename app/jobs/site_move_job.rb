# frozen_string_literal: true

# Copies a store's design and reads its products for "Move my store" (see SiteMove).
# Not retried automatically: the owner sees the error on the preview page and can try again.
class SiteMoveJob
  include Sidekiq::Job
  sidekiq_options retry: 0

  def perform(id)
    SiteMove.run(id)
  end
end
