# frozen_string_literal: true

require 'nokogiri'

# The owner's own design ("Upload my HTML files"): their designer's HTML, CSS, images, fonts
# and scripts, used exactly as they are for the store's home page.
#
#   CustomDesign.install!(store, theme, uploaded_file)  # ZIP or .html; raises CustomDesign::Invalid
#   CustomDesign.install_folder!(store, theme, folder, index: 'index.html')
#                                                       # a design copied from a live store (SiteMove)
#   CustomDesign.for(theme)                             # the installed design, or nil
#   CustomDesign.render(design, products)               # home page HTML with real products
#   CustomDesign.remove!(theme)                         # back to Tellora designs
#   CustomDesign.chrome(theme)                          # { head:, header:, footer: } for the other pages, or nil
#   CustomDesign.read_style(dir, 'index.html')          # colours and fonts of a design
#   CustomDesign.edit_text!(store, theme, 'replace Jerusalem with Hyderabad')
#                                                       # text change typed in the builder chat, or nil
#   CustomDesign.link_store_pages!(store, theme)       # a copied page's old links -> the store's pages
#
# Every page of the store looks like the uploaded design, not only the home page: at upload the
# design's header (with any bar above it) and footer are kept, with its fonts and its CSS put
# under .cd-chrome (so it styles only that header and footer), and its colours, fonts and corner
# shapes become Spree's own theme variables. The store's other pages (category, product, search,
# cart, sign-in, account, checkout) then show that header and footer and Spree's parts in the
# design's look (themes/gen_ai/spree/shared/_custom_head, page_sections/_header, _footer,
# _announcement_bar, _newsletter). Same for every owner and every design.
#
# The GenAI Theme API unpacks and checks the upload and marks the shop parts (product grid,
# cart / account / search / logo links). Here the files are stored, the page's file links are
# pointed at /tellora/design-files/<version>/..., and the product grid becomes a template.
# The design itself is never changed.
#
# Files: storage/designs/<tenant>/<version>/ (shared by the web and Sidekiq containers).
class CustomDesign
  ROOT = Rails.root.join('storage', 'designs')
  FILES_PATH = '/tellora/design-files'
  HOME_FILE = '__tellora_home.html'
  HEADER_FILE = '__tellora_header.html'  # the design's header, for the store's other pages
  FOOTER_FILE = '__tellora_footer.html'  # the design's footer, for the store's other pages
  HEAD_FILE = '__tellora_head.html'      # font links + the stylesheet below, for every page's <head>
  CHROME_CSS = '__tellora_chrome.css'    # the design's CSS under .cd-chrome + its colours as Spree variables
  CHROME_SCOPE = '.cd-chrome'
  VERSION_FORMAT = /\A\d{14}-\h{8}\z/
  MAX_UPLOAD = 60 * 1024 * 1024
  REQUEST_TIMEOUT = 5 * 60 # seconds

  # Scripts from these hosts are kept (common libraries); scripts from any other site are removed
  SCRIPT_HOSTS = %w[
    cdn.jsdelivr.net cdnjs.cloudflare.com unpkg.com code.jquery.com ajax.googleapis.com
    cdn.tailwindcss.com stackpath.bootstrapcdn.com maxcdn.bootstrapcdn.com use.fontawesome.com
    kit.fontawesome.com cdn.skypack.dev esm.sh ga.jspm.io
  ].freeze

  URL_ATTRIBUTES = %w[src href poster data-src data-background data-bg].freeze
  UNDO_DIR = '__tellora_undo'   # earlier versions of the page, for "undo" in the builder chat
  UNDO_KEEP = 20
  TEXT_ATTRIBUTES = %w[alt title aria-label placeholder value content data-title].freeze
  SRCSET_ATTRIBUTES = %w[srcset data-srcset].freeze

  class Invalid < StandardError; end

  class << self
    def install!(store, theme, upload)
      raise Invalid, 'Choose a .zip file of your site, or a single .html file' if upload.blank?
      raise Invalid, 'The file is larger than 60 MB' if upload.size > MAX_UPLOAD

      package = read_package(upload)
      version = new_version
      dir = ROOT.join(Apartment::Tenant.current, version)

      files = write_files(dir, package['files'])
      index = package['index'].to_s
      raise Invalid, 'The home page was not found in the upload' unless files.include?(index)

      page_map = package['map'].is_a?(Hash) ? package['map'] : {}
      finish_install(store, theme, version, index, page_map, keep_links: false)
    end

    # A design copied from the owner's live store ("Move my store"). Its links (/products/...,
    # /collections/..., /cart) already are store addresses, so they are kept as they are.
    def install_folder!(store, theme, folder, index: 'index.html')
      source = Pathname(folder.to_s)
      raise Invalid, 'The home page of the copied design was not found' unless source.join(index).file?

      version = new_version
      dir = ROOT.join(Apartment::Tenant.current, version)
      FileUtils.mkdir_p(dir)
      FileUtils.cp_r("#{source}/.", dir)
      FileUtils.rm_f(dir.join(HOME_FILE))
      finish_install(store, theme, version, index.to_s, {}, keep_links: true)
    end

    def for(theme)
      design = (theme&.preferences || {}).to_h['custom']
      return nil unless design.is_a?(Hash) && design['version'].to_s.match?(VERSION_FORMAT)
      return nil unless File.exist?(ROOT.join(Apartment::Tenant.current, design['version'], HOME_FILE))

      design
    end

    # What the store's other pages show of the uploaded design, or nil (no uploaded design, or a
    # design copied from a live store):
    #   head    font links and the design stylesheet (every page, checkout included)
    #   header  the design's header HTML (nil when the design has none)
    #   footer  the design's footer HTML (nil when the design has none)
    def chrome(theme)
      design = self.for(theme)
      parts = design && design['chrome']
      return nil unless parts.is_a?(Hash) && parts.values.any?

      dir = ROOT.join(Apartment::Tenant.current, design['version'])
      read = ->(name) { (path = dir.join(name)).file? ? File.read(path, encoding: 'UTF-8') : nil }
      {
        head: parts['css'] ? inline_head(read.call(HEAD_FILE), read.call(CHROME_CSS)) : nil,
        header: parts['header'] ? read.call(HEADER_FILE) : nil,
        footer: parts['footer'] ? read.call(FOOTER_FILE) : nil
      }
    end

    # The <head> part with the design stylesheet written into the page (a <style> block) instead
    # of linked, so it never depends on the file being served
    def inline_head(head, css)
      links = head.to_s.lines.reject { |line| line.include?(CHROME_CSS) }.join
      return links.presence if css.blank?

      "#{links}\n<style data-cd-chrome>#{css.gsub(%r{</(style)}i, '<\\/\\1')}</style>"
    end

    # products: [{ name:, price:, compare_price:, image:, url: }]
    def render(design, products)
      html = File.read(ROOT.join(Apartment::Tenant.current, design['version'], HOME_FILE), encoding: 'UTF-8')
      count = html[/data-tellora-products="(\d+)"/, 1].to_i
      sale_label = design['sale_label'].presence || 'Sale'
      html.sub(%r{<!--tellora-card-->(.*?)<!--/tellora-card-->}m) do
        card = Regexp.last_match(1)
        products.first([count, 1].max).map do |product|
          values = product.merge(sale_label: product[:compare_price].present? ? sale_label : '')
          card.gsub(/\{\{(name|price|compare_price|sale_label|image|url)\}\}/) do
            ERB::Util.html_escape(values[Regexp.last_match(1).to_sym].to_s)
          end
        end.join
      end
    end

    # The design's colours and fonts, read from its CSS (linked files of the design and
    # <style> blocks). Only what was found: {} when nothing was.
    #   page    page colour (body / html background)
    #   accent  button colour (most used on buttons)
    #   deep    footer colour, or else header colour
    #   fonts   the DesignEngine::Typography pairing closest to the heading and text fonts
    #   ink     text colour; body_font / heading_font  font names; button_radius / card_radius  CSS lengths
    def read_style(dir, index)
      root = Pathname(dir.to_s)
      file = root.join(index.to_s)
      return {} unless file.file?

      rules = css_rules(stylesheets(root, file))
      vars = css_variables(rules)
      body_font = font_of(rules, vars, %w[body html :root])
      found = {
        page: rule_colour(rules, vars, ->(sel) { %w[body html :root].include?(sel) }),
        ink: rule_text_colour(rules, vars, %w[body html :root]),
        body_font: body_font,
        heading_font: font_of(rules, vars, /(\A|[\s>])h1\z/) || font_of(rules, vars, /(\A|[\s>])h2\z/) || body_font,
        button_radius: button_radius(rules, vars),
        card_radius: card_radius(rules, vars),
        accent: accent_colour(rules, vars),
        deep: rule_colour(rules, vars, ->(sel) { sel.match?(/\A(footer|\.footer|\.site-footer|#footer)\z/i) }) ||
              rule_colour(rules, vars, ->(sel) { sel.match?(/\A(header|\.header|\.site-header|#header|\.navbar)\z/i) }),
        fonts: font_pairing(rules, vars)
      }
      found[:accent] = nil if found[:accent] && found[:accent] == found[:page]
      found.compact
    rescue StandardError => e
      Rails.logger.warn("[CustomDesign] style not read: #{e.class} - #{e.message}")
      {}
    end

    def remove!(theme)
      return unless theme && (theme.preferences || {}).to_h.key?('custom')

      prefs = (theme.preferences || {}).to_h.reject { |k, _| k.to_s == 'custom' }
      theme.update_column(:preferences, prefs)
      FileUtils.rm_rf(ROOT.join(Apartment::Tenant.current))
    end

    # The file behind /tellora/design-files/<version>/<path>, or nil
    def file_path(version, path)
      return nil unless version.to_s.match?(VERSION_FORMAT)

      root = ROOT.join(Apartment::Tenant.current, version).to_s
      full = File.expand_path(path.to_s, root)
      return nil unless full.start_with?("#{root}/") && File.file?(full) && File.basename(full) != HOME_FILE
      return nil if full.start_with?("#{root}/#{UNDO_DIR}/") # earlier versions of the page are not served

      full
    end

    # ---- text changes typed in the builder chat --------------------------------------
    #
    # For a store showing an uploaded or copied design. No AI: the words are found and changed
    # everywhere on the saved page (every screen size's version of a copied site), and in the
    # header and footer the other pages show. Each change can be taken back.
    #
    #   replace 02-538-0630 with +91 98480 12345      (also: change X to Y; quotes allowed)
    #   remove Kosher certificate                    (also: delete X)
    #   remove flags                                 (the language switch: its flags and languages)
    #   undo
    #
    # Returns { changed: true/false, reply: "..." }, or nil when the message is not one of these.
    def edit_text!(store, theme, message)
      design = self.for(theme)
      command = text_command(message.to_s)
      return nil unless design && command

      dir = ROOT.join(Apartment::Tenant.current, design['version'])
      return undo_text!(store, dir) if command[:kind] == :undo

      files = [HOME_FILE, HEADER_FILE, FOOTER_FILE].map { |name| dir.join(name) }.select(&:file?)
      results = files.to_h do |file|
        [file, change_text(File.read(file, encoding: 'UTF-8'), command, fragment: File.basename(file) != HOME_FILE)]
      end
      count = results.values.sum(&:last)
      if count.zero?
        return { changed: false, reply: 'I could not find a language switch or flags on your page.' } if command[:kind] == :languages

        return { changed: false, reply: "I could not find \"#{command[:from]}\" on your page. Type it exactly as it is shown." }
      end

      keep_for_undo(dir, files)
      results.each { |file, (html, found)| File.write(file, html) if found.positive? }
      store.touch
      what =
        case command[:kind]
        when :languages then 'Removed the language switch and its flags'
        when :remove then "Removed \"#{command[:from]}\""
        else "Changed \"#{command[:from]}\" to \"#{command[:to]}\""
        end
      { changed: true, reply: "#{what} (#{count} #{count == 1 ? 'place' : 'places'}). Type \"undo\" to take it back." }
    end

    # ---- links of a copied page ("Move my store") --------------------------------------
    #
    # A copied page still links to the old site's addresses (/gifts/chocolates, /pages/about,
    # /account/login), and the store has no page at most of them. Once the store's products and
    # categories are imported, each link is pointed at the store page it means:
    #   an imported category  ->  /t/<its permalink>      (/gifts/chocolates -> Chocolates)
    #   an imported product   ->  /products/<its slug>
    #   cart, account, sign-in, search, contact, policies  ->  the store's own page
    #   anything else          ->  /products  (all products, never a 404)
    #   a menu item with a sub-menu (copied by the copier)  ->  stays on the page: pointing at it,
    #                          clicking or tapping it shows its sub-menu
    # Links to other sites, to the home page and to the design's own files stay as they are.
    # The old address is kept in data-tl-href, so running it again (after more products are
    # imported) points the links again from the old addresses.
    #
    # Returns the number of links pointed at a store page, or nil when the store shows no
    # copied or uploaded design.
    def link_store_pages!(store, theme)
      design = self.for(theme)
      return nil unless design

      dir = ROOT.join(Apartment::Tenant.current, design['version'])
      pages = store_pages(store)
      found = {}
      count = 0
      [HOME_FILE, HEADER_FILE, FOOTER_FILE].each do |name|
        file = dir.join(name)
        next unless file.file?

        fragment = name != HOME_FILE
        html = File.read(file, encoding: 'UTF-8')
        doc = fragment ? Nokogiri::HTML5.fragment(html) : Nokogiri::HTML5(html)
        changed = 0
        menus = menu_triggers(doc)
        doc.css('a[href], area[href]').each do |link|
          old = link['data-tl-href'] || link['href']
          target = if menus.include?(link['data-tl-t'].to_s) then MENU_HREF
                   elsif found.key?(old) then found[old]
                   else found[old] = store_page(old, pages, design['version'])
                   end
          next if target.nil?

          link['data-tl-href'] ||= link['href']
          next if link['href'] == target

          link['href'] = target
          changed += 1
        end
        count += changed
        File.write(file, doc.to_html) if changed.positive?
      end
      if count.positive?
        forget_cached_page(store, design)
        store.touch
      end
      Rails.logger.info "[CustomDesign] #{count} links of the copied page pointed at store pages"
      count
    end

    def content_type(path)
      {
        '.woff2' => 'font/woff2', '.woff' => 'font/woff', '.ttf' => 'font/ttf', '.otf' => 'font/otf',
        '.js' => 'text/javascript', '.mjs' => 'text/javascript', '.svg' => 'image/svg+xml',
        '.webp' => 'image/webp', '.avif' => 'image/avif', '.map' => 'application/json'
      }[File.extname(path).downcase] || Rack::Mime.mime_type(File.extname(path), 'application/octet-stream')
    end

    private

    # ---- links of a copied page: which store page an old address means ----------------

    # A menu item with a sub-menu goes nowhere when clicked: its sub-menu shows instead
    MENU_HREF = 'javascript:void(0)'

    # The menu items the copier copied a sub-menu for (data-tl-t of the menu records in the page)
    def menu_triggers(doc)
      doc.css('script[data-tl-menus]').each_with_object(Set.new) do |script, ids|
        JSON.parse(script.text).each_key { |id| ids << id.to_s }
      rescue JSON::ParserError
        next
      end
    end

    # Old addresses with a fixed meaning (Shopify, WooCommerce, Wix, Squarespace, Next.js shops)
    ACCOUNT_PAGES = {
      'account/login' => '/user/sign_in', 'account/signin' => '/user/sign_in', 'account/sign-in' => '/user/sign_in',
      'login' => '/user/sign_in', 'signin' => '/user/sign_in', 'sign-in' => '/user/sign_in', 'log-in' => '/user/sign_in',
      'account/register' => '/user/sign_up', 'account/signup' => '/user/sign_up', 'register' => '/user/sign_up',
      'signup' => '/user/sign_up', 'sign-up' => '/user/sign_up', 'account/recover' => '/user/password/new',
      'my-account' => '/account', 'account' => '/account', 'profile' => '/account',
      'account/orders' => '/account/orders', 'orders' => '/account/orders', 'my-orders' => '/account/orders',
      'account/addresses' => '/account/addresses', 'wishlist' => '/account/wishlist', 'favorites' => '/account/wishlist',
      'favourites' => '/account/wishlist', 'cart' => '/cart', 'basket' => '/cart', 'bag' => '/cart',
      'checkout' => '/cart', 'search' => '/search', 'contact' => '/contact', 'contact-us' => '/contact',
      'pages/contact' => '/contact', 'pages/contact-us' => '/contact', 'track-order' => '/order_status',
      'order-tracking' => '/order_status', 'track' => '/order_status', 'blog' => '/posts', 'blogs' => '/posts',
      'products' => '/products', 'shop' => '/products', 'store' => '/products', 'shop-all' => '/products',
      'all-products' => '/products', 'collections' => '/products', 'collections/all' => '/products',
      'catalog' => '/products', 'categories' => '/products'
    }.freeze
    # Spree's policy pages: /policies/privacy_policy and the like
    POLICY_PAGES = {
      'privacy' => 'privacy_policy', 'terms' => 'terms_of_service', 'refund' => 'returns_policy',
      'return' => 'returns_policy', 'shipping' => 'shipping_policy', 'delivery' => 'shipping_policy'
    }.freeze
    # Addresses that already are store pages, as Spree serves them
    STORE_PATHS = %r{\A/(?:products|cart|search|contact|posts|order_status|account|user|checkout|orders|t|tx|
                         wishlists|policies|pages|addresses|password|tellora|admin|rails|sitemap|robots\.txt)(?:/|\z)}x
    # The first part of an address that says it is a category or a product
    CATEGORY_WORDS = %w[collections collection category categories product-category c t departments].freeze
    PRODUCT_WORDS = %w[products product p item items].freeze

    # What the store has, read once: product slugs, category permalinks by their last part and
    # by name, and the store's own pages
    def store_pages(store)
      products = store.products
      products = products.where(status: 'active') if Spree::Product.column_names.include?('status')
      taxons = {}
      store.taxons.where.not(parent_id: nil).order(:depth, :lft).to_a.each do |taxon|
        permalink = taxon.permalink.to_s
        next if permalink.blank?

        [permalink.split('/').last, taxon.name.to_s.parameterize].each do |key|
          taxons[key] ||= permalink if key.present?
        end
      end
      {
        products: products.pluck(:slug).compact.to_set,
        taxons: taxons,
        permalinks: taxons.values.to_set,
        pages: slugs(store, :pages),
        posts: slugs(store, :posts)
      }
    end

    # The store's own pages or blog posts by address name (none when this Spree has no such pages)
    def slugs(store, kind)
      store.respond_to?(kind) ? store.public_send(kind).pluck(:slug).compact.to_set : Set.new
    rescue StandardError
      Set.new
    end

    # The home page keeps the finished page in the cache (HomeController#custom_page, key
    # custom-home/<tenant>/<version>/<currency> for a page without a product grid): dropped, so
    # the changed links show at once
    def forget_cached_page(store, design)
      currencies = [store.default_currency, *store.supported_currencies.to_s.split(',')].map { |c| c.to_s.strip }
      currencies.reject(&:blank?).uniq.each do |currency|
        Rails.cache.delete(['custom-home', Apartment::Tenant.current, design['version'], currency].join('/'))
      end
    rescue StandardError => e
      Rails.logger.warn "[CustomDesign] cached home page not dropped: #{e.class} - #{e.message}"
    end

    # The store page an old address means, or nil to leave the link as it is
    def store_page(href, pages, version)
      href = href.to_s.strip
      return nil if href.empty? || href.start_with?('#', '?') || href.include?('{{')
      return nil if href.match?(%r{\A([a-z][a-z0-9+.\-]*:|//)}i) # another site, mail, phone
      return nil unless href.start_with?('/')

      path = href.split(/[?#]/, 2).first.to_s
      return nil if path == '/' || path.start_with?("#{FILES_PATH}/")
      return nil if file_path(version, path.delete_prefix('/'))

      parts = path.split('/').reject(&:empty?).map { |part| CGI.unescape(part).downcase }
      return nil if parts.empty?

      known = known_store_page(path, parts, pages)
      return (known == path ? nil : known) if known

      matched_page(parts, pages) || '/products'
    end

    # An address that is one of the store's own pages (kept), or has a fixed meaning
    def known_store_page(path, parts, pages)
      first = parts.first
      case first
      when 'products'
        return path if parts.size == 1
        return "/products/#{parts[1]}" if parts.size == 2 && pages[:products].include?(parts[1])
      when 't'
        return path if pages[:permalinks].include?(parts.drop(1).join('/'))
      when 'policies'
        word = POLICY_PAGES.keys.find { |key| parts[1].to_s.include?(key) }
        return "/policies/#{POLICY_PAGES[word]}" if word
      when 'pages'
        return path if parts.size == 2 && pages[:pages].include?(parts[1])
      when 'posts'
        return path if parts.size == 1 || (parts.size == 2 && pages[:posts].include?(parts[1]))
      end
      fixed = ACCOUNT_PAGES[parts.join('/')]
      return fixed if fixed
      return path if path.match?(STORE_PATHS) && !%w[products t policies pages posts].include?(first)

      nil
    end

    # An imported category or product named in the address, from its last part back
    # (/gifts/chocolates -> Chocolates; /products/dark-bar -> that product)
    def matched_page(parts, pages)
      hint = if PRODUCT_WORDS.include?(parts.first) then :product
             elsif CATEGORY_WORDS.include?(parts.first) then :category
             end
      words = parts.reject { |part| (PRODUCT_WORDS + CATEGORY_WORDS).include?(part) }
      candidates = [words.join('-')] + words.reverse
      candidates.uniq.each do |part|
        [part, part.singularize, part.pluralize].map(&:parameterize).uniq.each do |key|
          next if key.blank?

          product = pages[:products].include?(key) ? "/products/#{key}" : nil
          category = pages[:taxons][key] ? "/t/#{pages[:taxons][key]}" : nil
          found = hint == :product ? (product || category) : (category || product)
          return found if found
        end
      end
      nil
    end

    QUOTE = %q{["“”'‘’]}
    REPLACE_COMMAND = /\A\s*(?:please\s+)?(?:replace|change)\s+#{QUOTE}?(.+?)#{QUOTE}?\s+(?:with|to|by|into)\s+#{QUOTE}?(.*?)#{QUOTE}?\s*[.!]?\s*\z/im
    REMOVE_COMMAND = /\A\s*(?:please\s+)?(?:remove|delete)\s+(?:the\s+(?:text|words?)\s+)?#{QUOTE}?(.+?)#{QUOTE}?\s*[.!]?\s*\z/im

    LANGUAGES_COMMAND = /\A\s*(?:please\s+)?(?:remove|delete|hide)\s+(?:the\s+|all\s+)?(?:country\s+|language\s+)?
                          (?:flags?|language\s+(?:switch|switcher|menu|selector|picker|buttons?)|languages?)
                          (?:\s+(?:from|in|on)\s+(?:the\s+)?(?:header|top|page|menu))?\s*[.!]?\s*\z/ix
    # what a language switch is called in sites' code (Wix, WordPress WPML / Weglot / GTranslate, Shopify)
    LANGUAGE_NAME = /language|lang-?(?:menu|switch|select|picker)|locali[sz]ation|weglot|wpml|gtranslate|translat/i
    FLAG_NAME = %r{flag|/flags?/|countr(?:y|ies)}i

    def text_command(message)
      return { kind: :undo } if message.strip.match?(/\Aundo(\s+(it|that|the\s+last\s+change))?\s*[.!]?\z/i)
      return { kind: :languages } if message.match?(LANGUAGES_COMMAND)

      if (m = message.match(REPLACE_COMMAND))
        from, to = m[1].strip, m[2].strip
        return { kind: :replace, from: from, to: to } if from.length >= 2 && from != to
      elsif (m = message.match(REMOVE_COMMAND))
        from = m[1].strip
        return { kind: :remove, from: from } if from.length >= 2
      end
      nil
    end

    # The page with the words changed: in the text people read and in the text parts of tags
    # (alt, title, placeholder; and tel:/mailto: links, so a new phone number is also called).
    # A removed button or link (its whole text is the words) goes completely.
    # fragment: a part of a page (the saved header or footer), kept a part.
    # Returns [html, places changed]
    def change_text(html, command, fragment: false)
      doc = fragment ? Nokogiri::HTML5.fragment(html) : Nokogiri::HTML5(html)
      elements = -> { fragment ? doc.css('*') : doc.css('body *') }
      return remove_languages(doc, elements, html) if command[:kind] == :languages

      from = command[:from]
      to = command[:kind] == :remove ? '' : command[:to]
      pattern = Regexp.new(Regexp.escape(from), Regexp::IGNORECASE)
      count = 0

      if command[:kind] == :remove
        whole = elements.call.select do |el|
          el.text.squish.casecmp?(from) && !el.parent&.text.to_s.squish.casecmp?(from) && el.name != 'body'
        end
        whole.each(&:remove)
        count += whole.size
      end

      emptied = []
      doc.xpath(fragment ? './/text()' : '//body//text()').each do |node|
        next if %w[script style].include?(node.parent&.name)

        text = node.content
        found = text.scan(pattern).size
        next if found.zero?

        node.content = text.gsub(pattern, to)
        count += found
        emptied << node.parent if command[:kind] == :remove && node.parent
      end
      # "remove powered by": a small block left with no words at all (only its logo or icon) goes too
      emptied.uniq.each { |el| remove_empty_block(el) }
      elements.call.each do |el|
        TEXT_ATTRIBUTES.each do |attr|
          next unless el[attr]&.match?(pattern)

          el[attr] = el[attr].gsub(pattern, to)
          count += 1
        end
        if el['href'].to_s.match?(/\A(tel|mailto):/i) && el['href'].match?(link_pattern(from))
          el['href'] = el['href'].sub(link_pattern(from), link_value(to, el['href']))
        end
      end
      [count.positive? ? doc.to_html : html, count]
    end

    # The language switch: blocks named as one (outermost only, small ones), then any flag
    # picture left, with the small block around it when that block has no words left.
    # Returns [html, places changed]
    def remove_languages(doc, elements, html)
      named = elements.call.select do |el|
        "#{el['class']} #{el['id']} #{el['data-testid']} #{el['aria-label']} #{el['data-hook']}".match?(LANGUAGE_NAME) &&
          el.css('*').size <= 80
      end
      named = named.reject { |el| named.any? { |other| !other.equal?(el) && el.ancestors.include?(other) } }
      named.each(&:remove)
      flags = elements.call.select do |el|
        %w[img svg].include?(el.name) &&
          "#{el['src']} #{el['data-src']} #{el['alt']} #{el['class']} #{el['title']} #{el['aria-label']}".match?(FLAG_NAME)
      end
      flags.each do |flag|
        parent = flag.parent
        flag.remove
        remove_empty_block(parent) if parent
      end
      count = named.size + flags.size
      [count.positive? ? doc.to_html : html, count]
    end

    # The largest block around el that has no words left and is small (a credit line with a
    # logo, an icon with its label): removed. A big block or one with words stays.
    def remove_empty_block(el)
      target = nil
      node = el
      while node.respond_to?(:element?) && node.element? && !%w[body html].include?(node.name)
        break unless node.text.squish.empty? && node.css('*').size <= 12

        target = node
        node = node.parent
      end
      target&.remove
    end

    # A phone number in a tel: link is written without spaces or dashes
    def link_pattern(from)
      digits = from.gsub(/[^\d+@.\w]/, '')
      Regexp.new(Regexp.escape(digits.presence || from), Regexp::IGNORECASE)
    end

    def link_value(to, href)
      href.start_with?('tel:') ? to.gsub(/[^\d+]/, '') : to
    end

    def keep_for_undo(dir, files)
      stamp = dir.join(UNDO_DIR, Time.current.strftime('%Y%m%d%H%M%S%L'))
      FileUtils.mkdir_p(stamp)
      files.each { |file| FileUtils.cp(file, stamp.join(File.basename(file))) }
      old = Dir.glob(dir.join(UNDO_DIR, '*')).sort
      old.first([old.size - UNDO_KEEP, 0].max).each { |path| FileUtils.rm_rf(path) }
    end

    def undo_text!(store, dir)
      last = Dir.glob(dir.join(UNDO_DIR, '*')).max
      return { changed: false, reply: 'There is no text change to take back.' } unless last

      Dir.glob(File.join(last, '*')).each { |file| FileUtils.cp(file, dir.join(File.basename(file))) }
      FileUtils.rm_rf(last)
      store.touch
      { changed: true, reply: 'Done. The last text change is taken back.' }
    end

    # ---- the design's colours and fonts on the store's other pages ------------------

    STYLE_FILE_LIMIT = 2 * 1024 * 1024
    GENERIC_FONTS = %w[serif sans-serif monospace cursive fantasy system-ui ui-sans-serif ui-serif
                       -apple-system blinkmacsystemfont inherit initial unset].freeze
    BUTTON_SELECTOR = /btn|button|cta|add-?to-?cart|add-cart|shop-now|buy/i

    # <style> blocks of the page and its own linked stylesheets (other sites are skipped)
    def stylesheets(root, file)
      doc = Nokogiri::HTML5(File.read(file, encoding: 'UTF-8').scrub(''))
      base = file.dirname
      linked = doc.css('link[href]').select { |link| link['rel'].to_s.downcase.split.include?('stylesheet') }
      sheets = linked.filter_map do |link|
        href = link['href'].to_s.strip.split(/[?#]/, 2).first.to_s
        next if href.empty? || href.match?(%r{\A([a-z][a-z0-9+.\-]*:|//)}i)

        path = Pathname(File.expand_path(href.delete_prefix('/'), href.start_with?('/') ? root.to_s : base.to_s))
        next unless path.to_s.start_with?("#{root}/") && path.file? && path.size <= STYLE_FILE_LIMIT

        File.read(path, encoding: 'UTF-8').scrub('')
      end
      doc.css('style').map(&:content) + sheets
    end

    # [[selector, { 'property' => 'value' }], ...] in file order (rules inside @media too)
    def css_rules(sheets)
      css = sheets.join("\n").gsub(%r{/\*.*?\*/}m, '').gsub(/@(?:import|charset|namespace)\b#{CSS_STATEMENT}/io, '')
      css.scan(/([^{}]+)\{([^{}]*)\}/).flat_map do |selectors, body|
        selectors = selectors.split(';').last.to_s
        declarations = body.split(';').filter_map do |pair|
          name, value = pair.split(':', 2)
          [name.strip.downcase, value.strip.sub(/\s*!important\z/i, '')] if name && value && !name.strip.empty?
        end.to_h
        selectors.split(',').map { |sel| [sel.strip.gsub(/\s+/, ' '), declarations] }
      end
    end

    # --name values from :root / html / body (the first one wins)
    def css_variables(rules)
      rules.each_with_object({}) do |(sel, declarations), vars|
        next unless [':root', 'html', 'body'].include?(sel)

        declarations.each { |name, value| vars[name] ||= value if name.start_with?('--') }
      end
    end

    def resolve(value, vars)
      text = value.to_s
      5.times do
        break unless text.include?('var(')

        text = text.gsub(/var\(\s*(--[\w-]+)\s*(?:,\s*([^()]*))?\)/) { vars[Regexp.last_match(1)] || Regexp.last_match(2).to_s }
      end
      text
    end

    # The first solid colour in a CSS value, as #rrggbb (nil for gradients' see-through parts)
    def solid_colour(value)
      text = value.to_s.downcase
      if (hex = text[/#(\h{8}|\h{6}|\h{3,4})\b/, 1])
        hex = hex.chars.map { |c| c * 2 }.join if hex.length <= 4
        return nil if hex.length == 8 && hex[6, 2].to_i(16) < 230

        return "##{hex[0, 6]}"
      end
      if (rgb = text.match(/rgba?\(\s*(\d+)[\s,]+(\d+)[\s,]+(\d+)(?:[\s,\/]+([\d.]+%?))?\s*\)/))
        alpha = rgb[4].to_s
        alpha = alpha.end_with?('%') ? alpha.to_f / 100 : (alpha.empty? ? 1.0 : alpha.to_f)
        return nil if alpha < 0.9

        return format('#%02x%02x%02x', *rgb.captures.first(3).map { |n| n.to_i.clamp(0, 255) })
      end
      return '#ffffff' if text.match?(/(?<![\w-])white(?![\w-])/)

      text.match?(/(?<![\w-])black(?![\w-])/) ? '#000000' : nil
    end

    def background_colour(declarations, vars)
      %w[background-color background].each do |name|
        colour = solid_colour(resolve(declarations[name], vars)) if declarations[name]
        return colour if colour
      end
      nil
    end

    def rule_colour(rules, vars, wanted)
      rules.each do |sel, declarations|
        next unless wanted.call(sel)

        colour = background_colour(declarations, vars)
        return colour if colour
      end
      nil
    end

    # The colour used most on buttons (not hover states); a stronger colour wins a tie
    def accent_colour(rules, vars)
      counts = Hash.new(0)
      rules.each do |sel, declarations|
        next unless sel.match?(BUTTON_SELECTOR) && !sel.include?(':') # no hover / ::after states

        colour = background_colour(declarations, vars)
        counts[colour] += 1 if colour && !%w[#ffffff #000000].include?(colour)
      end
      counts.max_by { |colour, count| [count, saturation(colour)] }&.first
    end

    def saturation(hex)
      r, g, b = hex.delete('#').scan(/../).map { |c| c.to_i(16) }
      [r, g, b].max - [r, g, b].min
    end

    def first_font(value, vars)
      resolve(value, vars).split(',').map { |name| name.strip.delete(%q("')) }
                          .find { |name| !name.empty? && !GENERIC_FONTS.include?(name.downcase) }
    end

    # wanted: a selector, or a pattern for it ('body', /(\A|[\s>])h1\z/ matches '.hero h1')
    def font_of(rules, vars, wanted)
      rules.each do |sel, declarations|
        next unless wanted.is_a?(Regexp) ? sel.match?(wanted) : wanted.include?(sel)

        value = declarations['font-family'] || declarations['font'].to_s[/(?:\d\S*\s+)+(.+)\z/, 1]
        font = first_font(value, vars) if value
        return font if font
      end
      nil
    end

    # The tested pairing with the same heading and text fonts, or else the same heading
    # font, or else the same text font; nil when none uses them
    def font_pairing(rules, vars)
      body = font_of(rules, vars, %w[body html :root])
      heading = font_of(rules, vars, /(\A|[\s>])h1\z/) || font_of(rules, vars, /(\A|[\s>])h2\z/) || body
      return nil unless body || heading

      pairs = DesignEngine::Typography::PAIRINGS
      same = ->(a, b) { a.to_s.casecmp?(b.to_s) }
      key = pairs.find { |_, p| same.(p[:display], heading) && same.(p[:body], body) }&.first ||
            pairs.find { |_, p| same.(p[:display], heading) && same.(p[:body], heading) }&.first ||
            pairs.find { |_, p| same.(p[:display], heading) }&.first ||
            pairs.find { |_, p| same.(p[:body], body) }&.first
      key&.to_s
    end

    # ---- the design on the store's other pages (header, footer, look) -------------

    # the rest of an @import / @charset statement up to its ";" (quoted text and url(...) kept whole)
    CSS_STATEMENT = %q{(?:'[^']*'|"[^"]*"|url\((?:'[^']*'|"[^"]*"|[^)]*)\)|[^;{}'"])*;?}

    STATEMENT_AT = /\G\s*(@(?:import|charset|namespace)\b#{CSS_STATEMENT})/i

    FONT_HOSTS = %w[fonts.googleapis.com fonts.gstatic.com fonts.bunny.net use.typekit.net p.typekit.net
                    use.fontawesome.com].freeze
    STRONG_HEADER = /header|navbar|nav-bar|masthead/i
    WEAK_HEADER = /topbar|top-bar|menu-bar|site-nav|banner/i
    FOOTER_NAME = /footer|contentinfo/i

    # The page's header (with any bars above it), its footer, its font links and its CSS, taken
    # after the page's links were pointed at the store. Never raises: {} when anything fails.
    def chrome_parts(doc, version)
      body = doc.at_css('body')
      return {} unless body

      container = body
      3.times do # a page wrapped in one <div id="app"> keeps its header one level down
        kids = chrome_children(container)
        break unless kids.size == 1 && !chrome_header?(kids.first, strong: true) && !chrome_footer?(kids.first)

        container = kids.first
      end
      kids = chrome_children(container)
      first = kids.first(4)
      head_at = first.index { |n| chrome_header?(n, strong: true) } || first.index { |n| chrome_header?(n, strong: false) }
      foot_at = kids.rindex { |n| chrome_footer?(n) }
      foot_at = nil if foot_at && (foot_at < kids.size - 3 || (head_at && foot_at <= head_at))

      {
        header: head_at ? kids[0..head_at].map { |n| chrome_html(n, cart: true) }.join("\n") : nil,
        footer: foot_at ? chrome_html(kids[foot_at]) : nil,
        links: font_links(doc),
        css: design_css(doc, version)
      }
    rescue StandardError => e
      Rails.logger.warn("[CustomDesign] header and footer not kept: #{e.class} - #{e.message}")
      {}
    end

    def chrome_children(node)
      node.element_children.reject { |n| %w[script style noscript template link meta].include?(n.name) }
    end

    def chrome_name(node)
      "#{node['class']} #{node['id']} #{node['role']}"
    end

    def chrome_header?(node, strong:)
      return node.name == 'header' || chrome_name(node).match?(STRONG_HEADER) if strong

      node.name == 'nav' || chrome_name(node).match?(WEAK_HEADER)
    end

    def chrome_footer?(node)
      node.name == 'footer' || chrome_name(node).match?(FOOTER_NAME)
    end

    # A copy for the other pages: no scripts, "#section" links open that section on the home
    # page, and (header only) a number on the cart link becomes the live cart count (Spree's
    # .cart-counter)
    def chrome_html(node, cart: false)
      part = node.dup
      part.css('script, noscript').each(&:remove)
      part.css('a[href^="#"]').each { |a| a['href'] = "/#{a['href']}" if a['href'].length > 1 }
      return part.to_html unless cart

      carts = part.css('a[href="/cart"]').to_a
      carts << part if part.name == 'a' && part['href'] == '/cart'
      carts.each do |cart|
        badge = cart.css('*').find { |n| n.element_children.empty? && n.text.strip.match?(/\A\d{1,3}\z/) }
        if badge
          badge['class'] = [badge['class'], 'cart-counter'].compact.join(' ')
          badge.content = '{{cart_count}}'
        else # no count in the design: a small one of our own, hidden while the cart is empty
          cart.add_child('<span class="cart-counter cd-cart-count">{{cart_count}}</span>')
        end
      end
      part.to_html
    end

    # Stylesheets from font and icon services (other sites' CSS would restyle the whole page)
    def font_links(doc)
      doc.css('link[href]').filter_map do |link|
        rel = link['rel'].to_s.downcase.split
        href = link['href'].to_s.strip
        next unless href.match?(%r{\A(https?:)?//}i)

        host = URI.parse(href.start_with?('//') ? "https:#{href}" : href).host.to_s.downcase
        if rel.include?('preconnect') && FONT_HOSTS.include?(host)
          %(<link rel="preconnect" href="#{ERB::Util.html_escape(href)}"#{' crossorigin' if link.key?('crossorigin')}>)
        elsif rel.include?('stylesheet') && (FONT_HOSTS.include?(host) || href.match?(/font|icon/i))
          %(<link rel="stylesheet" href="#{ERB::Util.html_escape(href)}">)
        end
      rescue URI::InvalidURIError
        nil
      end.uniq
    end

    # The page's <style> blocks and its own stylesheets, file links pointed at the store
    def design_css(doc, version)
      prefix = "#{FILES_PATH}/#{version}/"
      linked = doc.css('link[href]').select { |l| l['rel'].to_s.downcase.split.include?('stylesheet') }
      sheets = linked.filter_map do |link|
        href = link['href'].to_s.split(/[?#]/, 2).first.to_s
        next unless href.start_with?(prefix)

        relative = href.delete_prefix(prefix)
        path = file_path(version, relative)
        next unless path && File.size(path) <= STYLE_FILE_LIMIT

        base = File.dirname(relative)
        css_urls(File.read(path, encoding: 'UTF-8').scrub(''), base == '.' ? '' : base, version)
      end
      (doc.css('style').map(&:content) + sheets).join("\n")
    end

    # Saves what the other pages use. Returns which parts there are: { 'header', 'footer', 'css' }
    def write_chrome(dir, version, index, parts)
      return {} if parts.blank?

      style = read_style(dir, index)
      # nothing of the design's own to show: the store keeps its look
      return {} if style.empty? && parts[:header].blank? && parts[:footer].blank?

      imports, scoped = scope_css(parts[:css].to_s)
      # @import must come first in a stylesheet, or browsers ignore it
      css = [*imports, theme_variables(style), scoped].join("\n")
      File.write(dir.join(CHROME_CSS), css)
      head = (Array(parts[:links]) + [%(<link rel="stylesheet" href="#{FILES_PATH}/#{version}/#{CHROME_CSS}">)]).join("\n")
      File.write(dir.join(HEAD_FILE), head)
      File.write(dir.join(HEADER_FILE), parts[:header]) if parts[:header].present?
      File.write(dir.join(FOOTER_FILE), parts[:footer]) if parts[:footer].present?
      { 'header' => parts[:header].present?, 'footer' => parts[:footer].present?, 'css' => true }
    rescue StandardError => e
      Rails.logger.warn("[CustomDesign] other pages not styled: #{e.class} - #{e.message}")
      {}
    end

    # The design's colours, fonts and corners as Spree's theme variables (doubled :root, so they
    # win over the theme's own), plus Spree's uppercase titles and buttons in the design's case
    def theme_variables(style)
      page = style[:page] || '#ffffff'
      ink = style[:ink] || '#111111'
      accent = style[:accent] || ink
      on_accent = luminance(accent) > 0.5 ? mix(ink, '#000000', 0.4) : '#ffffff'
      button_radius = style[:button_radius] || '999px'
      card_radius = style[:card_radius] || '14px'
      body_font = style[:body_font] && css_font(style[:body_font])
      heading_font = style[:heading_font] && css_font(style[:heading_font])
      r, g, b = rgb(accent)
      <<~CSS
        :root:root{
          --background:#{page};--text:#{ink};--primary:#{ink};
          --accent:#{mix(page, ink, 0.06)};--accent-100:#{mix(page, ink, 0.03)};--neutral:#{mix(page, ink, 0.45)};
          --border-default-color:#{mix(page, ink, 0.12)};--border-default-radius:#{card_radius};
          --button:#{accent};--button-rgb:#{r}, #{g}, #{b};--button-text:#{on_accent};--button-border-color:#{accent};
          --button-hover:#{accent};--button-hover-text:#{on_accent};--button-border-radius:#{button_radius};
          --secondary-button:#{page};--secondary-button-text:#{ink};--secondary-button-hover:#{ink};--secondary-button-hover-text:#{page};
          --input:#{mix(page, ink, 0.18)};--input-bg:#{page};--input-text:#{ink};--input-focus-bg:#{page};
          --input-border-radius:#{button_radius == '999px' ? '14px' : button_radius};
          --cd-radius:#{card_radius};#{"--font-body:#{body_font};" if body_font}
        }
        #{"body{font-family:#{body_font},sans-serif}" if body_font}
        #{"h1,h2,h3,h4,h5,h6{font-family:#{heading_font},sans-serif;letter-spacing:-0.02em}" if heading_font}
        .uppercase{text-transform:none!important;letter-spacing:normal!important}
        .btn-primary,.btn-secondary{text-transform:none;font-weight:700;letter-spacing:0}
        .btn-primary:hover:not(:disabled,.btn-disabled){color:var(--button-text);background-color:var(--button);filter:brightness(.95)}
        .btn-primary:hover:not(:disabled) svg path{stroke:var(--button-text)}
        .product-card-featured-image,.product-card-featured-image img,.media-gallery .aspect-1,.media-gallery img{border-radius:var(--cd-radius);overflow:hidden}
        #{CHROME_SCOPE}{display:block}
        #{CHROME_SCOPE} a[href="/cart"]{position:relative}
        #{CHROME_SCOPE} .cd-cart-count{position:absolute;top:-6px;right:-10px;min-width:16px;height:16px;padding:0 4px;border-radius:999px;background:var(--button);color:var(--button-text);font-size:10px;font-weight:800;line-height:16px;text-align:center}
        #{CHROME_SCOPE} .cd-cart-count:empty{display:none}
      CSS
    end

    def css_font(name)
      "'#{name.to_s.delete(%q("'\\;{}<>))}'"
    end

    def rgb(hex)
      hex.to_s.delete('#').scan(/../).first(3).map { |c| c.to_i(16) }
    end

    def mix(a, b, amount)
      format('#%02x%02x%02x', *rgb(a).zip(rgb(b)).map { |x, y| (x + (y - x) * amount).round.clamp(0, 255) })
    end

    def luminance(hex)
      r, g, b = rgb(hex).map do |c|
        v = c / 255.0
        v <= 0.03928 ? v / 12.92 : ((v + 0.055) / 1.055)**2.4
      end
      0.2126 * r + 0.7152 * g + 0.0722 * b
    end

    # Every rule of the design's CSS under .cd-chrome (body / html / :root become .cd-chrome
    # itself), so it styles only the design's header and footer on the other pages.
    # @font-face and @keyframes stay as they are; @media and @supports are scoped inside.
    # Returns [the @import lines, the scoped rules]
    def scope_css(css)
      imports = []
      out = scope_block(css.to_s.gsub(%r{/\*.*?\*/}m, ''), imports)
      [imports.uniq, out]
    end

    def scope_block(css, imports)
      out = +''
      i = 0
      while i < css.length
        # a whole @import / @charset statement (its address can hold ";")
        if (statement = css.match(STATEMENT_AT, i)) && statement.begin(0) == i
          imports << statement[1].strip if statement[1].downcase.start_with?('@import')
          i = statement.end(0)
          next
        end
        j = css.index(/[{;}]/, i)
        break unless j

        head = css[i...j].strip
        if css[j] == ';' || css[j] == '}'
          imports << "#{head};" if css[j] == ';' && head.start_with?('@import')
          i = j + 1
          next
        end
        close = closing_brace(css, j)
        inner = css[(j + 1)...close]
        if head.start_with?('@media', '@supports', '@container', '@layer')
          out << "#{head}{#{scope_block(inner, imports)}}\n"
        elsif head.start_with?('@')
          out << "#{head}{#{inner}}\n"
        else
          selectors = split_selectors(head).filter_map { |sel| scope_selector(sel) }
          out << "#{selectors.join(',')}{#{inner}}\n" if selectors.any?
        end
        i = close + 1
      end
      out
    end

    def closing_brace(css, open)
      depth = 0
      quote = nil
      (open...css.length).each do |k|
        ch = css[k]
        if quote
          quote = nil if ch == quote && css[k - 1] != '\\'
        elsif ch == '"' || ch == "'"
          quote = ch
        elsif ch == '{'
          depth += 1
        elsif ch == '}'
          depth -= 1
          return k if depth.zero?
        end
      end
      css.length
    end

    def split_selectors(head)
      parts = []
      depth = 0
      current = +''
      head.each_char do |ch|
        depth += 1 if ch == '(' || ch == '['
        depth -= 1 if ch == ')' || ch == ']'
        if ch == ',' && depth.zero?
          parts << current
          current = +''
        else
          current << ch
        end
      end
      parts << current
      parts.map(&:strip).reject(&:empty?)
    end

    def scope_selector(sel)
      rest = sel.dup
      root = false
      while (m = rest.match(/\A(?::root|html|body)(?![\w-])/i))
        rest = rest[m[0].length..].to_s
        root = true
        rest = rest.lstrip if rest.match?(/\A\s/) && rest.lstrip.match?(/\A(?::root|html|body)(?![\w-])/i)
      end
      return "#{CHROME_SCOPE}#{rest}" if root

      "#{CHROME_SCOPE} #{sel}"
    end

    def rule_text_colour(rules, vars, selectors)
      rules.each do |sel, declarations|
        next unless selectors.include?(sel) && declarations['color']

        colour = solid_colour(resolve(declarations['color'], vars))
        return colour if colour
      end
      nil
    end

    # The corner shape used most on buttons: '999px' for round ones
    def button_radius(rules, vars)
      radius_of(rules, vars) { |sel| sel.match?(BUTTON_SELECTOR) && !sel.include?(':') }
    end

    # The corner shape used most on cards and photos (between 4px and 40px)
    def card_radius(rules, vars)
      radius_of(rules, vars, card: true) { |sel| sel.match?(/card|image|img|photo|tile|item/i) && !sel.include?(':') }
    end

    def radius_of(rules, vars, card: false)
      counts = Hash.new(0)
      rules.each do |sel, declarations|
        next unless declarations['border-radius'] && yield(sel)

        value = resolve(declarations['border-radius'], vars).strip.split(/\s+/).first.to_s
        px = value.end_with?('%') ? 999 : (value.end_with?('rem', 'em') ? value.to_f * 16 : value.to_f)
        next if px <= 0

        px = 999 if px >= 99
        next if card && (px < 4 || px > 40)

        counts[px.round] += 1
      end
      best = counts.max_by { |px, count| [count, px] }&.first
      best && "#{best}px"
    end

    def new_version
      "#{Time.current.strftime('%Y%m%d%H%M%S')}-#{SecureRandom.hex(4)}"
    end

    def finish_install(store, theme, version, index, page_map, keep_links:)
      tenant = Apartment::Tenant.current
      dir = ROOT.join(tenant, version)
      html, details = prepare(File.read(dir.join(index), encoding: 'UTF-8').scrub(''), index, version, page_map,
                              keep_links: keep_links)
      File.write(dir.join(HOME_FILE), html)
      parts = details.delete(:chrome)
      chrome = parts ? write_chrome(dir, version, index, parts) : {}

      save_preferences(theme, 'version' => version, 'index' => index,
                              'sale_label' => details[:sale_label].to_s, 'products' => details[:products],
                              'chrome' => chrome)
      MirrorDesign.remove!(store, theme)
      # The design's own look replaces the platform style on the other pages too
      StyleFamily.remove!(store) if chrome.values.any? && defined?(StyleFamily) && StyleFamily.respond_to?(:remove!)
      remove_old_versions(tenant, keep: version)
      store.touch
      details
    end

    # Sends the upload to the GenAI Theme API (with its real file name, so .html vs .zip is known)
    def read_package(upload)
      name = File.basename(upload.original_filename.to_s).gsub(/[^\w.\-]/, '_').presence || 'site.zip'
      Dir.mktmpdir do |tmp|
        copy = File.join(tmp, name)
        FileUtils.cp(upload.respond_to?(:tempfile) ? upload.tempfile.path : upload.path, copy)
        File.open(copy, 'rb') do |file|
          response = HTTParty.post("#{ENV.fetch('GENAI_SERVICE_URL', 'http://localhost:8000')}/api/v1/design-package",
                                   body: { file: file }, multipart: true, timeout: REQUEST_TIMEOUT)
          body = response.parsed_response
          unless response.success? && body.is_a?(Hash) && body['files'].is_a?(Array)
            detail = body.is_a?(Hash) && body['detail'].is_a?(Hash) ? body['detail'].dig('error', 'message') : nil
            raise Invalid, detail.presence || "Your design could not be read (error #{response.code})"
          end
          body
        end
      end
    rescue Net::OpenTimeout, Net::ReadTimeout
      raise Invalid, 'Reading your design took too long. Please try again.'
    rescue Errno::ECONNREFUSED
      raise Invalid, 'The design service did not respond. Please try again.'
    end

    def write_files(dir, files)
      FileUtils.mkdir_p(dir)
      root = dir.to_s
      Array(files).filter_map do |file|
        path = file['path'].to_s
        full = File.expand_path(path, root)
        next unless full.start_with?("#{root}/") && File.basename(full) != HOME_FILE

        FileUtils.mkdir_p(File.dirname(full))
        File.binwrite(full, Base64.decode64(file['data'].to_s))
        path
      end
    end

    def remove_old_versions(tenant, keep:)
      Dir.glob(ROOT.join(tenant, '*')).each do |path|
        FileUtils.rm_rf(path) unless File.basename(path) == keep
      end
    end

    def save_preferences(theme, values)
      prefs = (theme.preferences || {}).to_h.reject { |k, _| k.to_s == 'custom' }
      plain = values.to_h { |k, v| [String.new(k), v.is_a?(String) ? String.new(v) : v] }
      theme.update_column(:preferences, prefs.merge('custom' => plain))
    end

    # ---- preparing the page ------------------------------------------------------

    def prepare(html, index, version, page_map, keep_links: false)
      doc = Nokogiri::HTML5(html)
      base = File.dirname(index)
      base = '' if base == '.'

      doc.css('base').each(&:remove)
      remove_foreign_scripts(doc)
      rewrite_urls(doc, base, version, keep_links: keep_links)
      link_home(doc, index, version)
      link_shop(doc, page_map)
      chrome = keep_links ? nil : chrome_parts(doc, version)
      details = template_products(doc, page_map)
      details[:chrome] = chrome if chrome

      head = doc.at_css('head') || doc.root
      head&.add_child('<style>[data-tellora-empty]:empty{display:none!important}</style>')
      [doc.to_html, details]
    end

    def remove_foreign_scripts(doc)
      doc.css('script[src]').each do |script|
        src = script['src'].to_s.strip
        next unless src.match?(%r{\A(https?:)?//}i)

        host = URI.parse(src.start_with?('//') ? "https:#{src}" : src).host.to_s.downcase
        script.remove unless SCRIPT_HOSTS.include?(host)
      rescue URI::InvalidURIError
        script.remove
      end
    end

    # keep_links: page links (<a>, <area>) stay as they are; only file links change
    def rewrite_urls(doc, base, version, keep_links: false)
      doc.css('*').each do |node|
        URL_ATTRIBUTES.each do |attr|
          next unless node[attr]
          next if attr == 'href' && !%w[a link area].include?(node.name)
          next if keep_links && attr == 'href' && %w[a area].include?(node.name)
          next if attr == 'href' && %w[a area].include?(node.name) && store_link?(node[attr], version)

          node[attr] = file_url(node[attr], base, version)
        end
        SRCSET_ATTRIBUTES.each do |attr|
          next unless node[attr]

          node[attr] = srcset_entries(node[attr]).map do |url, size|
            [file_url(url, base, version), size.presence].compact.join(' ')
          end.join(', ')
        end
        node['style'] = css_urls(node['style'], base, version) if node['style']
      end
      doc.css('style').each { |style| style.content = css_urls(style.content, base, version) }
    end

    # A link to a store page ("/products", "/cart", "/t/nfc-cards") rather than to one of the
    # design's own files: stays as it is
    def store_link?(url, version)
      path = url.to_s.strip.split(/(?=[?#])/, 2).first.to_s
      return false unless path.start_with?('/') && !path.start_with?('//')
      return true if path == '/'

      file_path(version, path.delete_prefix('/')).nil?
    end

    # srcset "address size, address size" -> [[address, size], ...]. An address can hold commas
    # itself (Wix: .../v1/fill/w_294,h_294,al_c/file.jpg), so it is read up to the next space, as
    # browsers do; the size runs to the next comma.
    def srcset_entries(value)
      text = value.to_s
      entries = []
      i = 0
      while i < text.length
        i += 1 while i < text.length && text[i].match?(/[\s,]/)
        break if i >= text.length

        j = i
        j += 1 while j < text.length && !text[j].match?(/\s/)
        url = text[i...j]
        size = ''
        if url.end_with?(',')
          url = url.sub(/,+\z/, '')
        else
          k = j
          k += 1 while k < text.length && text[k] != ','
          size = text[j...k].strip
          j = k + 1
        end
        i = j
        entries << [url, size]
      end
      entries
    end

    # Links to the design's own home page (or to "/") open the store's home page
    def link_home(doc, index, version)
      home = ["#{FILES_PATH}/#{version}/", "#{FILES_PATH}/#{version}/#{index}"]
      doc.css('a[href]').each do |link|
        path = link['href'].to_s.split(/(?=[?#])/, 2).first.to_s
        link['href'] = '/' if home.include?(path)
      end
    end

    # A link from the page to one of its own files -> its URL in the store
    def file_url(url, base, version)
      value = url.to_s.strip
      return value if value.empty? || value.start_with?('#')
      return '#' if value.match?(/\Ajavascript:/i)
      return value if value.match?(%r{\A([a-z][a-z0-9+.\-]*:|//)}i) # http:, https:, data:, mailto:, tel:, //host

      path, rest = value.split(/(?=[?#])/, 2)
      joined = path.start_with?('/') ? path.delete_prefix('/') : [base, path].reject(&:empty?).join('/')
      parts = []
      joined.split('/').each do |part|
        next if part.empty? || part == '.'

        part == '..' ? parts.pop : parts << part
      end
      "#{FILES_PATH}/#{version}/#{parts.join('/')}#{rest}"
    end

    def css_urls(css, base, version)
      css.to_s.gsub(/url\(\s*(['"]?)([^'")]+)\1\s*\)/i) do
        "url(#{Regexp.last_match(1)}#{file_url(Regexp.last_match(2), base, version)}#{Regexp.last_match(1)})"
      end
    end

    def find(scope, selector)
      return nil if scope.nil? || selector.blank?

      scope.at_css(selector.to_s.sub(/\A:scope\s*>?\s*/, ''))
    rescue Nokogiri::CSS::SyntaxError, Nokogiri::XML::XPath::SyntaxError
      nil
    end

    def link_to_path(node, path)
      return unless node

      link = node.name == 'a' ? node : node.ancestors('a').first
      link ||= node.at_css('a')
      if link
        link['href'] = path
      else
        node.wrap(%(<a href="#{path}" style="color:inherit;text-decoration:none"></a>))
      end
    end

    def link_shop(doc, page_map)
      { 'cart_link' => '/cart', 'account_link' => '/account', 'search_link' => '/products', 'logo_link' => '/' }.each do |key, path|
        link_to_path(find(doc, page_map[key]), path)
      end
    end

    # Keeps ONE product card as a template between <!--tellora-card--> markers.
    # Returns { products: number of cards (0 when no grid was found), sale_label: badge text }
    def template_products(doc, page_map)
      grid = find(doc, page_map['product_grid'])
      return { products: 0, sale_label: '' } unless grid

      selector = page_map['product_card'].to_s.sub(/\A:scope\s*>?\s*/, '')
      cards = begin
        selector.present? ? grid.css(selector).to_a : []
      rescue Nokogiri::CSS::SyntaxError, Nokogiri::XML::XPath::SyntaxError
        []
      end
      cards = cards.select { |card| card.parent == grid }.presence || cards.presence || grid.element_children.to_a
      card = cards.first
      return { products: 0, sale_label: '' } unless card

      name = find(card, page_map['card_name'])
      price = find(card, page_map['card_price'])
      return { products: 0, sale_label: '' } unless name && price

      name.content = '{{name}}'
      price.content = '{{price}}'
      if (compare = find(card, page_map['card_compare_price']))
        compare.content = '{{compare_price}}'
        compare['data-tellora-empty'] = ''
      end
      sale_label = ''
      if (badge = find(card, page_map['card_sale_label']))
        sale_label = badge.text.strip
        badge.content = '{{sale_label}}'
        badge['data-tellora-empty'] = ''
      end
      if (image = find(card, page_map['card_image']) || card.at_css('img'))
        image['src'] = '{{image}}'
        image['alt'] = '{{name}}'
        %w[srcset sizes data-src data-srcset].each { |attr| image.remove_attribute(attr) }
      end
      card.css('a').each { |a| a['href'] = '{{url}}' }
      card['href'] = '{{url}}' if card.name == 'a'
      if (button = find(card, page_map['card_button'])) && button.name != 'a' && button.ancestors('a').empty?
        button.wrap('<a href="{{url}}" style="color:inherit;text-decoration:none"></a>')
      end

      count = cards.size
      cards.each(&:remove)
      grid['data-tellora-products'] = count.to_s
      grid.add_child(Nokogiri::XML::Comment.new(doc, 'tellora-card'))
      grid.add_child(card)
      grid.add_child(Nokogiri::XML::Comment.new(doc, '/tellora-card'))
      { products: count, sale_label: sale_label }
    end
  end
end