# frozen_string_literal: true

# Draws a store's favicon again from its colours (StoreFavicon), in the background:
# after the store is made and after its design or colours change.
#
#   StoreFavicon.later(store)   # queues this job
#
# Skipped when a newer change is waiting (that one draws it) and when the owner uploaded a
# favicon of their own in Admin.
class StoreFaviconJob
  include Sidekiq::Job
  sidekiq_options queue: 'default', retry: 3

  def perform(store_id, token = nil)
    store = Spree::Store.find_by(id: store_id)
    return unless store
    return if token && !StoreFavicon.latest_request?(store_id, token)
    return if StoreFavicon.owner_upload?(store)

    drawn = StoreFavicon.refresh!(store)
    Rails.logger.info("[StoreFavicon] #{store.code}: #{drawn['letter']} #{drawn['text']} on #{drawn['background']} (#{drawn['source']}, #{drawn['font']})")
  end
end
