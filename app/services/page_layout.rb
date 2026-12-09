# frozen_string_literal: true

# The home page of a store with a style family, as an ordered list of sections the
# owner can change from the builder chat ("add a categories section", "show 16
# products", "remove the story", "put the FAQ after the products").
#
# Stored in the theme's preferences as 'page_layout':
#   [{ 'type' => 'hero' }, { 'type' => 'products', 'count' => 12, 'title' => '' }, ...]
#
# Section types (every style family styles all of them):
#   hero, promises, story, steps, banner  words from the page plan (PagePlan), once each
#   products     newest products               title, subtitle, count
#   collection   products of one category      category (permalink), title, subtitle, count
#   categories   the store's categories        title, subtitle, count
#   faq          questions and answers         title, items [{ question, answer }]
#   text         a block of text               title, text
#   reviews      the owner's real reviews      title, items [{ quote, name }]
#   slider       big slides at the top         slides [{ title, text, cta, link }] (photos: PagePlan
#                                              slots slide_1..slide_5); none = the hero + top categories
#   video        a video (YouTube, Vimeo, mp4) url, title, text  (+ provider and id / src, worked out here)
#   look         "shop the look": one photo    title, text, count (2-4), category; photo slot 'look'
#                with products beside it
#   brands       brand logos or names          title, items [{ name, link }] (logos: slots brand_1..brand_12)
#   countdown    an offer with a live timer    title, text, ends_at (YYYY-MM-DD or YYYY-MM-DDTHH:MM), cta, link;
#                                              not shown once it has ended
#
# Stores without a saved list get DEFAULT, which is exactly the page they had before.
class PageLayout
  PLAN_TYPES = %w[hero promises story steps banner].freeze
  OWN_TYPES = %w[slider video look brands countdown].freeze
  TYPES = (PLAN_TYPES + %w[products collection categories faq text reviews] + OWN_TYPES).freeze
  ONCE_TYPES = (PLAN_TYPES + OWN_TYPES).freeze # each at most once on the page
  MAX_SECTIONS = 16
  MAX_SLIDES = 5
  MAX_BRANDS = 12

  DEFAULT = [
    { 'type' => 'hero' },
    { 'type' => 'promises' },
    { 'type' => 'products', 'count' => 8 },
    { 'type' => 'story' },
    { 'type' => 'steps' },
    { 'type' => 'banner' }
  ].freeze

  COUNTS = {
    'products' => [4, 24, 8],
    'collection' => [4, 24, 8],
    'categories' => [2, 12, 6],
    'look' => [2, 4, 3]
  }.freeze

  LIMITS = { title: 90, subtitle: 200, text: 1500, question: 160, answer: 600, quote: 400, name: 60,
             short: 60, slide_text: 220, url: 500 }.freeze

  YOUTUBE = %r{\Ahttps?://(?:www\.|m\.)?(?:youtube\.com/(?:watch\?(?:.*&)?v=|shorts/|embed/|live/)|youtu\.be/)([A-Za-z0-9_-]{11})}
  VIMEO = %r{\Ahttps?://(?:www\.|player\.)?vimeo\.com/(?:video/)?(\d{6,12})}
  MP4 = %r{\Ahttps://[^\s"'<>]+\.(?:mp4|webm)(?:\?[^\s"'<>]*)?\z}i

  class << self
    # The page's sections, always valid (DEFAULT when nothing was saved)
    def read(theme)
      prefs = theme&.preferences || {}
      raw = prefs['page_layout'] || prefs[:page_layout]
      list = normalize(raw, keep_reviews: true)
      list.presence || DEFAULT.map(&:dup)
    end

    def saved?(theme)
      prefs = theme&.preferences || {}
      (prefs['page_layout'] || prefs[:page_layout]).is_a?(Array)
    end

    def save!(theme, list)
      prefs = (theme.preferences || {}).to_h.reject { |k, _| k.to_s == 'page_layout' }
      theme.update_column(:preferences, prefs.merge('page_layout' => plain(list)))
    end

    # Copies the list to a new theme (a refined design keeps the owner's page)
    def copy!(from_theme, to_theme)
      return unless saved?(from_theme)

      save!(to_theme, read(from_theme))
    end

    # Checks every section the AI (or anyone) sends.
    #   owner_text:   what the owner wrote; reviews are only kept when their quote is in it
    #   previous:     the current list; reviews already on the page are kept
    #   keep_reviews: true when reading what was saved before
    def normalize(raw, owner_text: '', previous: [], keep_reviews: false)
      return [] unless raw.is_a?(Array)

      known_quotes = Array(previous).select { |s| s.is_a?(Hash) && s['type'] == 'reviews' }
                                    .flat_map { |s| Array(s['items']).map { |i| squash(i['quote']) } }
      owner = squash(owner_text)
      seen = []

      raw.first(MAX_SECTIONS * 2).filter_map do |item|
        item = item.to_unsafe_h if item.respond_to?(:to_unsafe_h)
        next unless item.is_a?(Hash)

        item = item.stringify_keys
        type = item['type'].to_s
        next unless TYPES.include?(type)
        next if ONCE_TYPES.include?(type) && seen.include?(type)

        section = clean(type, item, owner: owner, known_quotes: known_quotes, keep_reviews: keep_reviews)
        seen << type if section
        section
      end.first(MAX_SECTIONS)
    end

    # Short description of the page for the AI and for logs
    def describe(list)
      list.each_with_index.map do |section, index|
        details = section.except('type').map do |key, value|
          value.is_a?(Array) ? "#{key}: #{value.size} items" : "#{key}: #{value}"
        end
        "#{index + 1}. #{section['type']}#{" (#{details.join(', ')})" if details.any?}"
      end.join("\n")
    end

    # A video address the page can show: { 'provider' => 'youtube'|'vimeo'|'file', 'id' / 'src' }, or nil
    def video_source(url)
      url = url.to_s.strip
      if (m = url.match(YOUTUBE)) then { 'provider' => 'youtube', 'id' => m[1] }
      elsif (m = url.match(VIMEO)) then { 'provider' => 'vimeo', 'id' => m[1] }
      elsif url.match?(MP4) then { 'provider' => 'file', 'src' => url }
      end
    end

    # A countdown's end as a Time (store time zone), or nil
    def countdown_end(section)
      Time.zone.parse(section['ends_at'].to_s)
    rescue ArgumentError, TypeError
      nil
    end

    # A link a section button may use: a path on the store ("/products", "/t/categories/x")
    # or an https:// address. Anything else (javascript:, data:, //evil) becomes ''.
    def safe_link(value)
      link = value.to_s.strip
      return '' if link.empty? || link.length > LIMITS[:url]
      return link if link.match?(%r{\A/(?!/)[^\s"'<>]*\z})
      return link if link.match?(%r{\Ahttps://[^\s"'<>]+\z})

      ''
    end

    # ---- categories ----------------------------------------------------------------

    # The store's categories (taxons below the root of the "Categories" taxonomy, or of any
    # taxonomy when there is none), those with products first.
    def categories(store, limit: 40)
      taxonomy_ids = store.taxonomies.pluck(:id, :name)
      preferred = taxonomy_ids.select { |_, name| name.to_s.casecmp('categories').zero? }.map(&:first)
      ids = preferred.presence || taxonomy_ids.map(&:first)
      return [] if ids.empty?

      taxons = Spree::Taxon.where(taxonomy_id: ids).where.not(parent_id: nil).order(:depth, :lft).limit(200).to_a
      with_products = Spree::Classification.where(taxon_id: taxons.map(&:id)).distinct.pluck(:taxon_id)
      taxons.sort_by { |t| [with_products.include?(t.id) ? 0 : 1, t.depth.to_i, t.lft.to_i] }.first(limit)
    rescue StandardError => e
      Rails.logger.warn("[PageLayout] categories failed: #{e.class} - #{e.message}")
      []
    end

    # One category by permalink (or by name)
    def find_category(store, value)
      key = value.to_s.strip.downcase
      return nil if key.empty?

      categories(store, limit: 200).find do |taxon|
        taxon.permalink.to_s.downcase == key || taxon.name.to_s.downcase == key ||
          taxon.permalink.to_s.downcase.split('/').last == key
      end
    end

    private

    def clean(type, item, owner:, known_quotes:, keep_reviews:)
      section = { 'type' => type }
      case type
      when 'products', 'collection', 'categories'
        min, max, default = COUNTS[type]
        count = item['count'].to_i
        section['count'] = count.positive? ? count.clamp(min, max) : default
        section['title'] = text(item['title'], :title)
        section['subtitle'] = text(item['subtitle'], :subtitle)
        section['category'] = item['category'].to_s.strip.downcase.first(150) if type == 'collection'
      when 'faq'
        section['title'] = text(item['title'], :title)
        section['items'] = Array(item['items']).filter_map do |entry|
          next unless entry.is_a?(Hash)

          question = text(entry['question'], :question)
          answer = text(entry['answer'], :answer)
          { 'question' => question, 'answer' => answer } if question.present? && answer.present?
        end.first(8)
      when 'text'
        section['title'] = text(item['title'], :title)
        section['text'] = text(item['text'], :text, keep_lines: true)
      when 'reviews'
        section['title'] = text(item['title'], :title)
        section['items'] = Array(item['items']).filter_map do |entry|
          next unless entry.is_a?(Hash)

          quote = text(entry['quote'], :quote)
          next if quote.blank?
          # Never invented: the quote must be on the page already or in the owner's own words
          next unless keep_reviews || known_quotes.include?(squash(quote)) || (owner.present? && owner.include?(squash(quote)))

          { 'quote' => quote, 'name' => text(entry['name'], :name) }
        end.first(6)
      when 'slider'
        section['slides'] = Array(item['slides']).filter_map do |entry|
          next unless entry.is_a?(Hash)

          slide = { 'title' => text(entry['title'], :title), 'text' => text(entry['text'], :slide_text),
                    'cta' => text(entry['cta'], :short), 'link' => safe_link(entry['link']) }
          slide if slide['title'].present?
        end.first(MAX_SLIDES)
      when 'video'
        section['url'] = text(item['url'], :url)
        source = video_source(section['url'])
        return nil unless source # a section without a video it can play is dropped

        section.merge!(source)
        section['title'] = text(item['title'], :title)
        section['text'] = text(item['text'], :subtitle)
      when 'look'
        min, max, default = COUNTS[type]
        count = item['count'].to_i
        section['count'] = count.positive? ? count.clamp(min, max) : default
        section['title'] = text(item['title'], :title)
        section['text'] = text(item['text'], :subtitle)
        section['category'] = item['category'].to_s.strip.downcase.first(150)
      when 'brands'
        section['title'] = text(item['title'], :title)
        section['items'] = Array(item['items']).filter_map do |entry|
          entry = { 'name' => entry } if entry.is_a?(String)
          next unless entry.is_a?(Hash)

          name = text(entry['name'], :name)
          { 'name' => name, 'link' => safe_link(entry['link']) } if name.present?
        end.first(MAX_BRANDS)
        return nil if section['items'].empty?
      when 'countdown'
        section['title'] = text(item['title'], :title)
        section['text'] = text(item['text'], :subtitle)
        section['cta'] = text(item['cta'], :short)
        section['link'] = safe_link(item['link'])
        ends = item['ends_at'].to_s.strip
        return nil unless ends.match?(/\A\d{4}-\d{2}-\d{2}(T\d{2}:\d{2})?\z/) && countdown_end('ends_at' => ends)

        section['ends_at'] = ends
        return nil if section['title'].blank?
      end
      section
    end

    def text(value, limit, keep_lines: false)
      clean = ActionController::Base.helpers.strip_tags(value.to_s)
      clean = keep_lines ? clean.gsub(/[ \t]+/, ' ').gsub(/\n{3,}/, "\n\n").strip : clean.squish
      String.new(clean.truncate(LIMITS.fetch(limit), separator: ' ', omission: '…'))
    end

    def squash(value)
      value.to_s.downcase.gsub(/[^\p{L}\p{N}]+/, ' ').squish
    end

    def plain(value)
      case value
      when Hash then value.each_with_object({}) { |(k, v), out| out[String.new(k.to_s)] = plain(v) }
      when Array then value.map { |v| plain(v) }
      when String then String.new(value.to_str)
      when Numeric, true, false, nil then value
      else String.new(value.to_s)
      end
    end
  end
end