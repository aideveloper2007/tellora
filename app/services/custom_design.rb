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
#   CustomDesign.read_style(dir, 'index.html')          # { page:, deep:, accent:, fonts: } of a design
#
# After an upload, the design's own colours and fonts (page colour, button colour, header /
# footer colour, heading and text fonts) are put on the store's other pages (category,
# product, cart, checkout, sign-in, account) with DesignEngine::StoreDesign.restyle!, the same
# change the builder chat makes, so "undo the colours" in the chat takes it back.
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
      details = finish_install(store, theme, version, index, page_map, keep_links: false)
      details.merge(style: apply_style(store, theme, dir, index))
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
    def read_style(dir, index)
      root = Pathname(dir.to_s)
      file = root.join(index.to_s)
      return {} unless file.file?

      rules = css_rules(stylesheets(root, file))
      vars = css_variables(rules)
      found = {
        page: rule_colour(rules, vars, ->(sel) { %w[body html :root].include?(sel) }),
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
      full.start_with?("#{root}/") && File.file?(full) && File.basename(full) != HOME_FILE ? full : nil
    end

    def content_type(path)
      {
        '.woff2' => 'font/woff2', '.woff' => 'font/woff', '.ttf' => 'font/ttf', '.otf' => 'font/otf',
        '.js' => 'text/javascript', '.mjs' => 'text/javascript', '.svg' => 'image/svg+xml',
        '.webp' => 'image/webp', '.avif' => 'image/avif', '.map' => 'application/json'
      }[File.extname(path).downcase] || Rack::Mime.mime_type(File.extname(path), 'application/octet-stream')
    end

    private

    # ---- the design's colours and fonts on the store's other pages ------------------

    STYLE_FILE_LIMIT = 2 * 1024 * 1024
    GENERIC_FONTS = %w[serif sans-serif monospace cursive fantasy system-ui ui-sans-serif ui-serif
                       -apple-system blinkmacsystemfont inherit initial unset].freeze
    BUTTON_SELECTOR = /btn|button|cta|add-?to-?cart|add-cart|shop-now|buy/i

    # Never stops an upload: {} when nothing could be applied
    def apply_style(store, theme, dir, index)
      style = read_style(dir, index)
      return {} if style.empty?

      DesignEngine::StoreDesign.restyle!(store: store, theme: theme, page: style[:page], deep: style[:deep],
                                         accent: style[:accent], fonts: style[:fonts])
    rescue StandardError => e
      Rails.logger.warn("[CustomDesign] colours and fonts not applied: #{e.class} - #{e.message}")
      {}
    end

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
      sheets.join("\n").gsub(%r{/\*.*?\*/}m, '').scan(/([^{}]+)\{([^{}]*)\}/).flat_map do |selectors, body|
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

    def new_version
      "#{Time.current.strftime('%Y%m%d%H%M%S')}-#{SecureRandom.hex(4)}"
    end

    def finish_install(store, theme, version, index, page_map, keep_links:)
      tenant = Apartment::Tenant.current
      dir = ROOT.join(tenant, version)
      html, details = prepare(File.read(dir.join(index), encoding: 'UTF-8').scrub(''), index, version, page_map,
                              keep_links: keep_links)
      File.write(dir.join(HOME_FILE), html)

      save_preferences(theme, 'version' => version, 'index' => index,
                              'sale_label' => details[:sale_label].to_s, 'products' => details[:products])
      MirrorDesign.remove!(store, theme)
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
      details = template_products(doc, page_map)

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

          node[attr] = file_url(node[attr], base, version)
        end
        SRCSET_ATTRIBUTES.each do |attr|
          next unless node[attr]

          node[attr] = node[attr].split(',').map do |part|
            url, size = part.strip.split(/\s+/, 2)
            [file_url(url.to_s, base, version), size].compact.join(' ')
          end.join(', ')
        end
        node['style'] = css_urls(node['style'], base, version) if node['style']
      end
      doc.css('style').each { |style| style.content = css_urls(style.content, base, version) }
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