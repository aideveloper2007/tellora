# frozen_string_literal: true

# The store's header menu and the top bar (Spree's announcement bar), set by Tellora
# instead of Spree's defaults ("Shop All · Blog", "Welcome to my Store!"), and changed from
# the builder chat ("add Dresses to the menu", "change the top bar to ...", "hide the top bar").
#
# Both live in Spree's own records, so the admin page builder keeps working:
#   menu     the links of the theme's Header section (Spree::PageLink)
#   top bar  the text of the theme's AnnouncementBar section (empty text = bar hidden)
#
# Every design change makes a new theme, which starts with Spree's defaults: .copy! carries
# the owner's menu and top bar over to it.
#
#   StoreNavigation.set_up!(store:, theme:)            # after the products step of a new store
#   StoreNavigation.set_up_footer!(store:, theme:)     # footer "Company" links and newsletter words
#   StoreNavigation.set_announcement!(theme, text)     # new store: from its page plan
#   StoreNavigation.copy!(previous_theme, theme)       # a new design keeps menu and top bar
#   StoreNavigation.menu(theme)                        # [{ 'label', 'kind', 'target' }] for the AI
#   StoreNavigation.replace_menu!(store:, theme:, items:)
class StoreNavigation
  MAX_ITEMS = 7
  MAX_CATEGORIES = 5
  LABEL_MAX = 40
  TEXT_MAX = 140
  KINDS = %w[shop_all blog category url].freeze
  PAGE_TYPES = { 'shop_all' => 'Spree::Pages::ShopAll', 'blog' => 'Spree::Pages::PostList' }.freeze
  SPREE_DEFAULT_TEXT = 'Welcome to my Store!'

  class << self
    def header(theme)
      theme&.layout_sections&.find_by(type: 'Spree::PageSections::Header')
    end

    # Spree's own header layouts:
    #   logo-centered  store name / logo on top in the middle, menu below
    #   nav-centered   logo on the left, menu in the middle, icons on the right (one row)
    #   left           logo on the left, menu right after it
    HEADER_LAYOUTS = %w[logo-centered nav-centered left].freeze

    def header_layout(theme)
      header(theme)&.preferred_layout.to_s.presence || 'logo-centered'
    end

    # Returns true when the layout changed
    def set_header_layout!(theme, layout)
      layout = layout.to_s
      section = header(theme)
      return false unless section && HEADER_LAYOUTS.include?(layout) && section.preferred_layout.to_s != layout

      section.update!(preferred_layout: layout)
      true
    end

    def announcement_section(theme)
      theme&.layout_sections&.find_by(type: 'Spree::PageSections::AnnouncementBar')
    end

    # ---- reading (for the builder chat) ------------------------------------------------

    def menu(theme)
      section = header(theme)
      return [] unless section

      section.links.map do |link|
        target = link.linkable
        kind = PAGE_TYPES.key(target.class.name) ||
               (target.is_a?(Spree::Taxon) ? 'category' : 'url')
        { 'label' => link.label.to_s, 'kind' => kind,
          'target' => kind == 'category' ? target.permalink.to_s : (kind == 'url' ? link.url.to_s : '') }
      end
    rescue StandardError
      []
    end

    def announcement(theme)
      announcement_section(theme)&.text&.to_plain_text.to_s.squish
    rescue StandardError
      ''
    end

    # True when the header has mega-menu blocks (made in the admin page builder): then the
    # menu comes from those blocks and is left alone
    def blocks_menu?(theme)
      header(theme)&.blocks&.any? || false
    end

    # ---- changing ------------------------------------------------------------------------

    # A new store's menu: Shop All, its main categories (those with products first), and the
    # blog only when the store has posts. Kept as it is once the owner has changed it.
    def set_up!(store:, theme:)
      set_up_footer!(store: store, theme: theme)
      return false if blocks_menu?(theme) || customised?(theme)

      items = [{ 'kind' => 'shop_all' }]
      PageLayout.categories(store, limit: MAX_CATEGORIES).each do |taxon|
        items << { 'kind' => 'category', 'target' => taxon.permalink.to_s, 'label' => taxon.name.to_s }
      end
      items << { 'kind' => 'blog' } if store_has_posts?
      replace_menu!(store: store, theme: theme, items: items, by_owner: false)
    rescue StandardError => e
      Rails.logger.warn("[StoreNavigation] menu not set up: #{e.class} - #{e.message}")
      false
    end

    # items: [{ 'kind' => 'shop_all|blog|category|url', 'target' => permalink or /path, 'label' => '' }]
    # Only categories of this store and paths on this store (or https addresses) are accepted.
    def replace_menu!(store:, theme:, items:, by_owner: true)
      section = header(theme)
      return false unless section && items.is_a?(Array) && !blocks_menu?(theme)

      links = clean_items(store, theme, items)
      return false if links.empty? || links == current_links(section)

      Spree::PageSection.transaction do
        section.links.destroy_all
        links.each_with_index do |link, index|
          Spree::PageLink.create!(link.merge(parent: section, position: index + 1))
        end
      end
      mark_customised!(theme) if by_owner
      true
    end

    # Empty text hides the bar
    def set_announcement!(theme, text)
      section = announcement_section(theme)
      return false unless section

      clean = plain_text(text).truncate(TEXT_MAX, separator: ' ')
      return false if clean == announcement(theme)

      section.text = ERB::Util.html_escape(clean)
      section.save!
      true
    end

    # ---- footer and newsletter -------------------------------------------------------------

    def footer(theme)
      theme&.layout_sections&.find_by(type: 'Spree::PageSections::Footer')
    end

    def newsletter(theme)
      theme&.layout_sections&.find_by(type: 'Spree::PageSections::Newsletter')
    end

    # Spree leaves the footer's "Company" column empty and the newsletter with its demo words
    # ("Thank you for choosing us as your trusted online shopping destination."). Fills only
    # what is still Spree's default, so the owner's own changes in the page builder stay.
    def set_up_footer!(store:, theme:)
      fill_company_links!(store, theme)
      fill_newsletter!(store, theme)
    rescue StandardError => e
      Rails.logger.warn("[StoreNavigation] footer not set up: #{e.class} - #{e.message}")
      false
    end

    # Words for a new store's top bar, from its page plan (no extra AI call):
    # its three promises, e.g. "Cooked to order · Delivered to your door · Made in one kitchen"
    def plan_announcement(plan)
      titles = Array(plan.is_a?(Hash) ? plan['promises'] : nil).filter_map { |p| p.is_a?(Hash) ? p['title'].to_s.squish.presence : nil }
      titles.first(3).join(' · ').truncate(TEXT_MAX, separator: ' ')
    end

    # A new design (new theme) keeps the menu and top bar of the one it replaces
    def copy!(from_theme, to_theme)
      return unless from_theme && to_theme && from_theme.id != to_theme.id

      from = header(from_theme)
      to = header(to_theme)
      if from && to && from.blocks.none? && to.blocks.none? && from.links.any?
        Spree::PageSection.transaction do
          to.links.destroy_all
          from.links.each_with_index do |link, index|
            target = link.linkable
            target = to_theme.pages.find_by(type: target.type) if target.is_a?(Spree::Page)
            next if link.linkable && target.nil?

            Spree::PageLink.create!(parent: to, linkable: target, url: link.url, label: link.label,
                                    open_in_new_tab: link.open_in_new_tab, position: index + 1)
          end
        end
      end
      text = announcement(from_theme)
      set_announcement!(to_theme, text) if announcement_section(from_theme)
      set_up_footer!(store: to_theme.store, theme: to_theme) if to_theme.respond_to?(:store) && to_theme.store
      set_header_layout!(to_theme, header_layout(from_theme))
      mark_customised!(to_theme) if customised?(from_theme)
    rescue StandardError => e
      Rails.logger.warn("[StoreNavigation] menu not copied: #{e.class} - #{e.message}")
    end

    # Menu labels saved before plain_text existed show "Cakes &amp; Cupcakes": put the
    # "&" (and other characters) back. Returns the number of labels fixed.
    def fix_escaped_labels!(theme)
      section = header(theme)
      return 0 unless section

      section.links.to_a.count do |link|
        fixed = plain_text(link.label)
        next false if fixed == link.label.to_s

        link.update!(label: fixed)
      end
    end

    private

    # Text without HTML tags, with "&", "<", quotes as real characters (strip_tags gives
    # "&amp;", which the page would show as "&amp;" after escaping it again)
    def plain_text(value)
      CGI.unescapeHTML(ActionController::Base.helpers.strip_tags(value.to_s)).squish
    end

    NEWSLETTER_DEFAULT_HEADING = 'Subscribe to our newsletter'
    NEWSLETTER_DEFAULT_TEXT = 'Thank you for choosing us as your trusted online shopping destination.'
    NEWSLETTER_DEFAULT_BUTTON = 'Submit'

    # Company: Contact us (Spree's contact form, which needs the store's support email), and
    # the shipping and returns policies once the owner has written them
    def fill_company_links!(store, theme)
      section = footer(theme)
      block = section&.blocks&.detect { |b| b.respond_to?(:preferred_label) && b.preferred_label.to_s.casecmp('company').zero? }
      return false unless block && block.links.none?

      if store.customer_support_email.blank? && store.mail_from_address.present?
        store.update_column(:customer_support_email, store.mail_from_address)
      end

      links = []
      if store.customer_support_email.present? && store.formatted_url.present?
        links << { label: 'Contact us', url: "#{store.formatted_url.chomp('/')}/contact" }
      end
      { 'Shipping' => :customer_shipping_policy, 'Returns' => :customer_returns_policy }.each do |label, name|
        policy = store.public_send(name)
        links << { label: label, linkable: policy } if policy&.persisted? && policy.body.present?
      end
      return false if links.empty?

      links.each_with_index do |link, index|
        Spree::PageLink.create!(link.merge(parent: block, position: index + 1))
      end
      true
    end

    def fill_newsletter!(store, theme)
      section = newsletter(theme)
      return false unless section

      changed = false
      section.blocks.each do |block|
        case block.type
        when 'Spree::PageBlocks::Heading'
          changed |= replace_default_text(block, NEWSLETTER_DEFAULT_HEADING, 'Join our newsletter')
        when 'Spree::PageBlocks::Text'
          changed |= replace_default_text(block, NEWSLETTER_DEFAULT_TEXT,
                                          "New arrivals and offers from #{store.name}, once a month.")
        when 'Spree::PageBlocks::NewsletterForm'
          if block.preferred_button_text.to_s.strip == NEWSLETTER_DEFAULT_BUTTON
            block.update!(preferred_button_text: 'Subscribe')
            changed = true
          end
        end
      end
      changed
    end

    def replace_default_text(block, default, text)
      return false unless block.text.to_plain_text.to_s.squish == default

      block.text = ERB::Util.html_escape(text)
      block.save!
      true
    end

    def clean_items(store, theme, items)
      items.first(MAX_ITEMS * 2).filter_map do |item|
        item = item.to_unsafe_h if item.respond_to?(:to_unsafe_h)
        next unless item.is_a?(Hash)

        item = item.stringify_keys
        kind = item['kind'].to_s
        next unless KINDS.include?(kind)

        label = plain_text(item['label']).truncate(LABEL_MAX)
        case kind
        when 'shop_all', 'blog'
          page = theme.pages.find_by(type: PAGE_TYPES[kind])
          next unless page

          { linkable: page, url: nil, label: label.presence || (kind == 'shop_all' ? 'Shop All' : 'Blog') }
        when 'category'
          taxon = PageLayout.find_category(store, item['target']) || PageLayout.find_category(store, label)
          next unless taxon

          { linkable: taxon, url: nil, label: label.presence || taxon.name.to_s }
        when 'url'
          url = item['target'].to_s.strip
          next unless url.match?(%r{\A/[^/\s][^\s]*\z|\A/\z|\Ahttps://[^\s]+\z}) && label.present?

          { linkable: nil, url: url, label: label }
        end
      end.uniq { |link| [link[:linkable]&.class&.name, link[:linkable]&.id, link[:url]] }.first(MAX_ITEMS)
    end

    def current_links(section)
      section.links.map { |link| { linkable: link.linkable, url: link.url.presence, label: link.label.to_s } }
    end

    def store_has_posts?
      defined?(Spree::Post) && Spree::Post.exists?
    rescue StandardError
      false
    end

    # The owner changed the menu themselves: the automatic menu never replaces it again
    def customised?(theme)
      (theme&.preferences || {}).to_h['menu_customised'] == true
    end

    def mark_customised!(theme)
      prefs = (theme.preferences || {}).to_h
      theme.update_column(:preferences, prefs.merge('menu_customised' => true)) unless prefs['menu_customised'] == true
    end
  end
end