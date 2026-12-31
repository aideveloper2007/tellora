# frozen_string_literal: true

require 'base64'

# A store's favicon (the icon in the browser tab): the store's first letter in its own button
# colours and heading font, on a rounded square. Drawn by the GenAI service from the store as
# visitors see it (POST /api/v1/store-favicon), so it always matches the store, whatever its
# design: its own design, an older AI design, an uploaded or copied design, or a colour the
# owner asked for. Saved as the store's favicon image, which Spree shows in every tab of the
# store and in Admin.
#
#   StoreFavicon.later(store)              # after the store is made or its design / colours change
#   StoreFavicon.refresh!(store)           # now (the background job, the builder chat)
#   StoreFavicon.command(store, text)      # builder chat: { changed:, reply: } or nil
#
# Builder chat:
#   "favicon letter T"            the letter T instead of the store's first letter
#   "favicon colour black"        that colour instead of the button colour (or "#c6ff00")
#   "favicon from my colours"     back to the store's own letter and colours
#   "undo favicon"                the favicon before the last change
#   "update my favicon"           drawn again from the store as it is now
#
# A favicon the owner uploaded in Admin is never replaced automatically, only when the owner
# asks for a favicon change in the chat.
class StoreFavicon
  class Failed < StandardError; end

  SETTING = 'favicon'      # store private_metadata: { 'letter', 'colour', 'made', 'previous' }
  TIMEOUT = 90             # seconds
  WAIT = 5                 # seconds before the job runs (several changes in a row draw once)

  MENTION = /\b(fav\s?icon|tab icon|site icon|browser icon)\b/i
  UNDO = /\bundo\b|\bgo back\b|\bprevious\b/i
  RESET = /\b(reset|automatic|auto|default|original|template|my colou?rs|store colou?rs|button colou?rs|first letter)\b/i
  LETTER = /\b(?:letter|letters|initial|initials|character)\s*[:=]?\s*["“'‘]?([\p{L}\p{N}]{1,2})(?![\p{L}\p{N}])/i
  COLOUR = /\b(?:colou?rs?|background)\b\s*(?:to|as|=|:|in)?\s*(#\h{6}\b|#\h{3}\b|[a-z]+(?:\s(?:blue|green|red|grey|gray|brown|pink))?)/i
  HEX = /#\h{6}\b|#\h{3}\b/
  COLOURS = {
    'black' => '#111111', 'white' => '#ffffff', 'grey' => '#6b7280', 'gray' => '#6b7280', 'silver' => '#c0c0c0',
    'red' => '#dc2626', 'maroon' => '#7f1d1d', 'crimson' => '#be123c', 'pink' => '#ec4899', 'rose' => '#f43f5e',
    'orange' => '#f97316', 'peach' => '#fdba74', 'yellow' => '#facc15', 'gold' => '#c9a227', 'mustard' => '#d4a017',
    'lime' => '#c6ff00', 'green' => '#16a34a', 'olive' => '#6b7d2a', 'mint' => '#98e2c6', 'teal' => '#0d9488',
    'turquoise' => '#14b8a6', 'cyan' => '#06b6d4', 'blue' => '#2563eb', 'navy' => '#1e3a8a', 'sky blue' => '#38bdf8',
    'dark blue' => '#1e3a8a', 'light blue' => '#7dd3fc', 'dark green' => '#14532d', 'light green' => '#86efac',
    'dark red' => '#7f1d1d', 'purple' => '#7c3aed', 'violet' => '#8b5cf6', 'lavender' => '#c4b5fd',
    'magenta' => '#c026d3', 'brown' => '#6b3e26', 'chocolate' => '#5c3317', 'coffee' => '#4b3621',
    'cream' => '#fff3e0', 'beige' => '#e8dcc4', 'ivory' => '#fffff0', 'tan' => '#d2b48c', 'charcoal' => '#36454f',
    'dark grey' => '#374151', 'dark gray' => '#374151', 'light grey' => '#d1d5db', 'light gray' => '#d1d5db'
  }.freeze

  class << self
    # Draws the favicon from the store as it is now and saves it. Returns what was drawn
    # ({ 'background', 'text', 'font', 'letter', 'source' }); raises Failed.
    def refresh!(store)
      settings = settings_of(store)
      letter = settings['letter'].presence || initial(store.name)
      data = draw(store_url(store), letter, settings['colour'].presence)
      key = attach!(store, data['png'])
      save_settings!(store, settings.merge('made' => key))
      data.except('png')
    end

    # The favicon drawn again in the background, unless the owner uploaded their own in Admin.
    # Several changes in a row (colours, then fonts) draw it once, after the last.
    def later(store, wait: WAIT)
      return unless store

      token = SecureRandom.hex(6)
      Rails.cache.write(request_key(store.id), token, expires_in: 1.hour)
      StoreFaviconJob.perform_in(wait, store.id, token)
    rescue StandardError => e
      Rails.logger.warn("[StoreFavicon] not queued for #{store&.code}: #{e.class} - #{e.message}")
    end

    # For the job: false when a newer request is waiting (that one draws it)
    def latest_request?(store_id, token)
      saved = Rails.cache.read(request_key(store_id))
      saved.nil? || saved == token
    end

    # The store shows a favicon the owner uploaded in Admin (not one drawn here)
    def owner_upload?(store)
      Apartment::Tenant.switch(store.code) do
        image = Spree::Store.find(store.id).favicon_image
        image.attached? && image.blob&.key != settings_of(store)['made']
      end
    rescue StandardError
      false
    end

    # A favicon change typed in the builder chat: { changed: true/false, reply: '...' }, or nil
    # when the text is not about the favicon
    def command(store, text)
      text = text.to_s
      return nil unless text.match?(MENTION)

      settings = settings_of(store)
      choice = settings.slice('letter', 'colour')
      wanted =
        if text.match?(UNDO)
          previous = settings['previous']
          return { changed: false, reply: 'There is no earlier favicon to go back to.' } unless previous.is_a?(Hash)

          previous.slice('letter', 'colour')
        elsif text.match?(RESET) && !text.match?(LETTER) && !colour_in(text)
          {}
        else
          letter = text[LETTER, 1]
          colour = colour_in(text)
          if colour == :unknown
            return { changed: false, reply: "I don't know that colour. Use a name like black or navy, or a colour code like #c6ff00." }
          end

          choice.merge({ 'letter' => letter&.upcase, 'colour' => colour }.compact)
        end

      save_settings!(store, settings.merge('letter' => wanted['letter'], 'colour' => wanted['colour'], 'previous' => choice))
      drawn = begin
        refresh!(store)
      rescue Failed => e
        save_settings!(store, settings) # as it was
        return { changed: false, reply: e.message }
      end
      { changed: true, reply: reply_for(drawn, wanted) }
    end

    private

    def reply_for(drawn, wanted)
      colours = wanted['colour'] ? 'your colour' : "your store's button colours"
      "Done. Your favicon is the letter #{drawn['letter']} in #{colours}. It shows in your store's browser tab " \
        '(open the store in a new tab to see it). Type "undo favicon" to go back.'
    end

    # A colour named in the text: '#rrggbb', nil (none named) or :unknown
    def colour_in(text)
      hex = text[HEX]
      return normalize_hex(hex) if hex

      word = text[COLOUR, 1]&.downcase&.strip
      return nil if word.blank? || word.match?(/\A(of|for|the|my|a|an|it|from|back|again)\b/) || word.match?(RESET)

      COLOURS[word] || COLOURS[word.split.last] || :unknown
    end

    def normalize_hex(hex)
      hex = hex.downcase
      hex.length == 4 ? "##{hex[1] * 2}#{hex[2] * 2}#{hex[3] * 2}" : hex
    end

    # The store's first letter or digit ("ReviewTap" -> "R", "חנות" -> "ח")
    def initial(name)
      name.to_s.strip[/[\p{L}\p{N}]/]&.upcase || 'S'
    end

    def store_url(store)
      StoreBuild.for_tenant(store.code)&.store_url.presence || "https://#{store.url}"
    end

    def draw(url, letter, colour)
      response = HTTParty.post("#{ENV.fetch('GENAI_SERVICE_URL', 'http://localhost:8000')}/api/v1/store-favicon",
                               body: { store_url: url, letter: letter, colour: colour }.to_json,
                               headers: { 'Content-Type' => 'application/json' }, timeout: TIMEOUT)
      data = response.parsed_response
      unless response.success? && data.is_a?(Hash) && data['png'].present?
        Rails.logger.warn("[StoreFavicon] #{url}: the design service answered #{response.code}")
        raise Failed, 'The favicon could not be made right now. Please try again in a minute.'
      end
      data
    rescue Net::OpenTimeout, Net::ReadTimeout, Errno::ECONNREFUSED, SocketError => e
      Rails.logger.warn("[StoreFavicon] #{url}: #{e.class} - #{e.message}")
      raise Failed, 'The favicon could not be made right now. Please try again in a minute.'
    end

    # Saved as the store's favicon image (Spree::Store#favicon_image); returns its file key
    def attach!(store, png)
      Apartment::Tenant.switch(store.code) do
        record = Spree::Store.find(store.id)
        record.favicon_image.attach(io: StringIO.new(Base64.decode64(png)), filename: 'favicon.png', content_type: 'image/png')
        record.touch
        record.favicon_image.blob.key
      end
    end

    def settings_of(store)
      value = (store.reload.private_metadata || {})[SETTING]
      value.is_a?(Hash) ? value.stringify_keys : {}
    end

    def save_settings!(store, settings)
      metadata = (store.private_metadata || {}).merge(SETTING => settings.compact)
      store.update_column(:private_metadata, metadata)
    end

    def request_key(store_id)
      "store-favicon-request/#{store_id}"
    end
  end
end
