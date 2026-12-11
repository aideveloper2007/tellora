# frozen_string_literal: true

# Changes to the home page asked for in the builder chat: add, remove, move or change
# sections, and the words of the existing sections ("add a categories section",
# "show 16 products", "change the headline to ..."), plus the header menu and the top bar
# ("add Dresses to the menu", "remove Blog", "change the top bar to ...", "hide the top bar"),
# where the logo sits in the header ("put the logo on the left"), and, for stores with a
# design of their own (DesignEngine), colours and fonts ("make it brown and cream", "more
# elegant fonts", "undo the colours"), changed in a second with DesignEngine::StoreDesign.
#
# The GenAI Theme API (POST /api/v1/page-edit) reads the request and the current page
# and answers with one of:
#   kind 'layout'      the new section list (and any new words, menu or top bar): applied here, in seconds
#   kind 'design'      colours, fonts, mood of a store WITHOUT a design of its own (copied or
#                      uploaded designs): handled by the design AI as before
#   kind 'both'        layout applied here, plus design_request for the design AI
#   kind 'unsupported' something the page cannot do: reply says so
# Everything the AI sends is checked by PageLayout and PagePlan before it is saved.
#
#   result = PageEditor.new(store:, theme:, build:).call(feedback)
#   result -> nil (no answer: use the design AI) or
#             { kind:, reply:, design_request:, changed: true/false, design: summary or nil }
#             (design: the Design panel's new state when colours or fonts changed)
class PageEditor
  REQUEST_TIMEOUT = 50 # seconds (below the 60 s proxy limit; the builder waits for it)
  TEXT_SECTIONS = %w[hero products story steps banner].freeze

  def initialize(store:, theme:, build:)
    @store = store
    @theme = theme
    @build = build
  end

  def call(feedback)
    sections = PageLayout.read(@theme)
    plan = PagePlan.read(@theme)
    answer = ask(feedback, sections, plan)
    return nil unless answer

    kind = answer['kind'].to_s
    return nil unless %w[layout design both unsupported].include?(kind)

    reply = answer['reply'].to_s.squish.truncate(400)
    return { kind: 'design', design_request: feedback, reply: '', changed: false } if kind == 'design'
    return { kind: 'unsupported', reply: reply.presence || 'That is not something the page can do yet.', changed: false } if kind == 'unsupported'

    styled, style_error = apply_style(answer['style'])
    changed = apply_layout(answer['sections'], feedback, sections) | apply_texts(answer['texts'], plan) |
              apply_menu(answer['menu']) | apply_announcement(answer['announcement']) |
              apply_header_layout(answer['header_layout'])
    @store.touch if changed && !styled # a style change already refreshed the store
    reply = style_error if style_error && !changed
    {
      kind: kind,
      reply: reply.presence || 'Done. Your home page is updated.',
      design_request: kind == 'both' && !own_design? ? answer['design_request'].to_s.squish.truncate(500).presence : nil,
      changed: changed || styled,
      design: styled ? DesignEngine::StoreDesign.summary(@theme) : nil
    }
  rescue StandardError => e
    Rails.logger.warn("[PageEditor] #{e.class}: #{e.message}")
    nil
  end

  private

  def ask(feedback, sections, plan)
    response = HTTParty.post(
      "#{ENV.fetch('GENAI_SERVICE_URL', 'http://localhost:8000')}/api/v1/page-edit",
      body: {
        request: feedback.to_s,
        store_name: @build.store_name.to_s,
        description: @build.prompt.to_s.truncate(600),
        sections: sections,
        texts: plan.slice(*TEXT_SECTIONS),
        categories: PageLayout.categories(@store).map { |t| { name: t.name.to_s, permalink: t.permalink.to_s } },
        product_count: product_count,
        menu: StoreNavigation.menu(@theme),
        menu_editable: !StoreNavigation.blocks_menu?(@theme),
        announcement: StoreNavigation.announcement(@theme),
        header_layout: StoreNavigation.header_layout(@theme),
        design: design_now
      }.to_json,
      headers: { 'Content-Type' => 'application/json' },
      timeout: REQUEST_TIMEOUT
    )
    return nil unless response.success? && response.parsed_response.is_a?(Hash)

    response.parsed_response
  end

  def apply_layout(raw, feedback, current)
    return false unless raw.is_a?(Array)

    list = PageLayout.normalize(raw, owner_text: feedback, previous: current)
    return false if list.empty? || list == current

    PageLayout.save!(@theme, list)
    true
  end

  # New words for the existing sections, merged into the plan and checked by PagePlan
  def apply_texts(texts, plan)
    return false unless texts.is_a?(Hash)

    updated = plan.deep_dup
    texts.slice(*TEXT_SECTIONS).each do |key, values|
      next unless values.is_a?(Hash) && updated[key].is_a?(Hash)

      values.each do |field, value|
        next unless updated[key].key?(field.to_s)

        updated[key][field.to_s] = value
      end
    end
    clean = PagePlan.normalize(updated, store_name: @store.name)
    return false if clean == plan

    PagePlan.replace_plan!(@theme, clean)
    true
  end

  # The full new header menu, or nil when the menu is not changed
  def apply_menu(items)
    return false unless items.is_a?(Array)

    StoreNavigation.replace_menu!(store: @store, theme: @theme, items: items)
  end

  # New top bar words ('' hides the bar), or nil when it is not changed
  def apply_announcement(text)
    return false if text.nil?

    StoreNavigation.set_announcement!(@theme, text.to_s)
  end

  # Where the logo / store name sits in the header (StoreNavigation::HEADER_LAYOUTS), or nil
  def apply_header_layout(layout)
    return false if layout.blank?

    StoreNavigation.set_header_layout!(@theme, layout)
  end

  # Colours / fonts from the chat (own designs only). Returns [changed, message to show
  # instead of the reply when it could not be done]
  def apply_style(style)
    return [false, nil] unless style.is_a?(Hash) && own_design?

    if ActiveModel::Type::Boolean.new.cast(style['undo'])
      DesignEngine::StoreDesign.undo_style!(store: @store, theme: @theme)
      return [true, nil]
    end

    values = style.slice('page', 'deep', 'accent', 'fonts').transform_values { |v| v.to_s.strip.presence }.compact
    return [false, nil] if values.empty?

    changed = DesignEngine::StoreDesign.restyle!(store: @store, theme: @theme, page: values['page'], deep: values['deep'],
                                                 accent: values['accent'], fonts: values['fonts'])
    [changed.present?, nil]
  rescue DesignEngine::StoreDesign::Refused => e
    [false, e.message]
  end

  def own_design?
    return @own_design if defined?(@own_design)

    @own_design = DesignEngine::Spec.for(@theme).present?
  rescue StandardError
    @own_design = false
  end

  # The store's colours and fonts now, and the font pairings the chat may choose from
  def design_now
    return { editable: false } unless own_design?

    spec = DesignEngine::Spec.for(@theme)
    palette = spec.dig('tokens', 'palette') || {}
    {
      editable: true,
      page: palette['background'], deep: palette['brand'], accent: palette['accent'],
      fonts: spec.dig('tokens', 'fonts'),
      can_undo: DesignEngine::StoreDesign.read_pref(@theme, DesignEngine::StoreDesign::PREVIOUS_KEY).is_a?(Hash),
      font_choices: DesignEngine::Typography::PAIRINGS.map do |key, pair|
        { key: key, name: pair[:display] == pair[:body] ? pair[:display] : "#{pair[:display]} & #{pair[:body]}", tags: pair[:tags] }
      end
    }
  rescue StandardError
    { editable: false }
  end

  def product_count
    @store.products.active.count
  rescue StandardError
    0
  end
end